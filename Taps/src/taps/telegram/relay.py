"""The Telegram tap's work: take the rules, find their senders' chats, and hand over every new
message a rule matches.

Every chat a rule watches is read the same way, whether a message has just come or the tap has just
started: back through the history to where each of its rules stopped (``state.json`` keeps the last
message every rule has seen; a rule seen for the first time starts at the moment it was made), then
forward through what is new. So a message that came while the tap was down, or in the half a minute
before it learnt of a new rule, is forwarded all the same — at most ``CATCHUP`` late, beyond which it
is let go. Nothing of a message is written down here; a message that could not be taken yet is offered
again, in order, until it does.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from collections.abc import AsyncIterator, Callable
from pathlib import Path
from typing import Any, Protocol

import httpx

from taps.common import OutOfDate, Outcome, save_json, until_taken
from taps.telegram.rules import Message, Rule
from taps.telegram.td import NotSignedIn, Td, TdError

log = logging.getLogger(__name__)

CATCHUP = 3 * 24 * 3600
RESYNC_SECONDS = 600  # every watched chat is read through again this often, in case an update was missed
RESOLVE_AGAIN_SECONDS = 600  # a sender that was not found is looked up again after this


class Telegram(Protocol):
    async def resolve(self, sender: str) -> tuple[int, str]: ...
    def history(self, chat_id: int) -> AsyncIterator[Message]: ...


class Backend(Protocol):
    """Where the rules come from and what they match goes: the rules and webhooks of taps/router.py."""

    async def rules(self) -> tuple[list[Rule], int]: ...
    async def report(self, senders: dict[str, dict[str, Any]]) -> None: ...
    async def forward(self, rule: Rule, title: str, message: Message) -> Outcome: ...


class TdTelegram:
    """The account, through TDLib."""

    def __init__(self, td: Td) -> None:
        self.td = td

    async def resolve(self, sender: str) -> tuple[int, str]:
        """``(chat_id, title)``; LookupError with Telegram's reason when there is no such chat."""
        try:
            if sender.startswith("@"):
                chat = await self.td.call({"@type": "searchPublicChat", "username": sender[1:]})
            else:
                try:
                    chat = await self.td.call({"@type": "getChat", "chat_id": int(sender)})
                except TdError:
                    if int(sender) <= 0:
                        raise
                    chat = await self.td.call({"@type": "createPrivateChat", "user_id": int(sender), "force": False})
        except TdError as exc:
            raise LookupError(exc.message) from exc
        return int(chat["id"]), str(chat.get("title", ""))

    async def history(self, chat_id: int) -> AsyncIterator[Message]:
        """The chat's messages, newest first, as far back as the caller reads."""
        from_id = 0
        while True:
            page = await self.td.call({
                "@type": "getChatHistory", "chat_id": chat_id, "from_message_id": from_id,
                "offset": 0, "limit": 50, "only_local": False,
            })
            messages = [m for m in page.get("messages") or [] if m and m["id"] != from_id]
            if not messages:
                return
            for raw in messages:
                yield Message.from_td(raw)
            from_id = messages[-1]["id"]


class State:
    """``state.json``: the last message each rule has seen, and where each sender turned out to be."""

    def __init__(self, path: Path) -> None:
        self.path = path
        try:
            raw = json.loads(path.read_text())
        except FileNotFoundError:
            raw = {}
        self.seen: dict[str, int] = {str(k): int(v) for k, v in (raw.get("seen") or {}).items()}
        self.chats: dict[str, dict[str, Any]] = dict(raw.get("chats") or {})

    def save(self) -> None:
        save_json(self.path, {"seen": self.seen, "chats": self.chats})


class Relay:
    def __init__(self, telegram: Telegram, backend: Backend, state: State, clock: Callable[[], float] = time.time) -> None:
        self.telegram = telegram
        self.backend = backend
        self.state = state
        self.clock = clock
        self.rules: list[Rule] = []
        self.poll_seconds = 30
        self._failed: dict[str, tuple[str, float]] = {}  # sender → (why, when)
        self._reported: dict[str, dict[str, Any]] | None = None
        self._locks: dict[int, asyncio.Lock] = {}
        self._dirty: set[int] = set()
        self._failed_chats: set[int] = set()
        self._tasks: set[asyncio.Task[None]] = set()

    # ── the rules and their senders ──────────────────────────────────────────

    def chat_of(self, rule: Rule) -> int | None:
        found = self.state.chats.get(rule.sender)
        return int(found["chat_id"]) if found else None

    def watched(self) -> set[int]:
        return {chat for rule in self.rules if (chat := self.chat_of(rule)) is not None}

    async def refresh(self) -> set[int]:
        """Take the rules, find any new sender, say what was found. Returns the
        chats whose rules changed."""
        before = {rule.id for rule in self.rules}
        self.rules, self.poll_seconds = await self.backend.rules()
        now = self.clock()
        for sender in {rule.sender for rule in self.rules}:
            if sender in self.state.chats:
                continue
            failed = self._failed.get(sender)
            if failed and now - failed[1] < RESOLVE_AGAIN_SECONDS:
                continue
            try:
                chat_id, title = await self.telegram.resolve(sender)
            except LookupError as exc:
                log.warning("sender %s not found: %s", sender, exc)
                self._failed[sender] = (str(exc) or "not found", now)
                continue
            self._failed.pop(sender, None)
            self.state.chats[sender] = {"chat_id": chat_id, "title": title}
            log.info("sender %s is chat %s", sender, chat_id)
        ids = {rule.id for rule in self.rules}
        self.state.seen = {rule_id: seen for rule_id, seen in self.state.seen.items() if rule_id in ids}
        self.state.save()
        await self._report()
        return {chat for rule in self.rules if rule.id not in before and (chat := self.chat_of(rule)) is not None}

    async def _report(self) -> None:
        senders: dict[str, dict[str, Any]] = {}
        for rule in self.rules:
            if (found := self.state.chats.get(rule.sender)) is not None:
                senders[rule.id] = {"chat_id": found["chat_id"], "title": found["title"]}
            elif rule.sender in self._failed:
                senders[rule.id] = {"error": self._failed[rule.sender][0]}
        if senders != self._reported:
            await self.backend.report(senders)
            self._reported = senders

    # ── reading a chat ───────────────────────────────────────────────────────

    def _floor(self, rule: Rule, now: float) -> int:
        return int(max(rule.created, now - CATCHUP))

    def spawn(self, chat_id: int) -> None:
        task = asyncio.create_task(self._sync_logged(chat_id))
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    async def _sync_logged(self, chat_id: int) -> None:
        try:
            await self.sync(chat_id)
        except Exception:  # noqa: BLE001 — read again on the next poll
            log.exception("reading chat %s failed", chat_id)
            self._failed_chats.add(chat_id)

    async def sync(self, chat_id: int) -> None:
        """Forward what is new in one chat; one reading of a chat at a time, and a message that comes
        during a reading gets another one after it."""
        lock = self._locks.setdefault(chat_id, asyncio.Lock())
        if lock.locked():
            self._dirty.add(chat_id)
            return
        async with lock:
            while True:
                self._dirty.discard(chat_id)
                await self._read(chat_id)
                if chat_id not in self._dirty:
                    return

    async def _read(self, chat_id: int) -> None:
        here = [rule for rule in self.rules if self.chat_of(rule) == chat_id]
        if not here:
            return
        now = self.clock()
        seen = self.state.seen

        def behind(rule: Rule, message: Message) -> bool:
            return message.id <= seen.get(rule.id, 0) or message.date < self._floor(rule, now)

        new: list[Message] = []
        async for message in self.telegram.history(chat_id):
            if all(behind(rule, message) for rule in here):
                break
            new.append(message)
        title = str(self.state.chats.get(here[0].sender, {}).get("title", ""))
        for message in reversed(new):
            if not message.outgoing:
                for rule in here:
                    if not behind(rule, message) and rule.matches(message.text):
                        await self._forward(rule, title, message)
            for rule in here:
                seen[rule.id] = max(seen.get(rule.id, 0), message.id)
            self.state.save()

    async def _forward(self, rule: Rule, title: str, message: Message) -> None:
        outcome = await until_taken(lambda: self.backend.forward(rule, title, message))
        log.info("rule %s: message %s:%s %s", rule.id, message.chat_id, message.id,
                 "forwarded" if outcome == "done" else "dropped")

    # ── running ──────────────────────────────────────────────────────────────

    async def poll_forever(self) -> None:
        last_full = 0.0
        while True:
            try:
                changed = await self.refresh()
            except OutOfDate as exc:
                log.error("this tap is out of date, forwarding nothing until it is updated: %s", exc)
                self.rules = []
                changed = set()
            except (httpx.HTTPError, ValueError, KeyError) as exc:
                log.warning("could not get the rules: %s", exc)
                changed = set()
            changed |= self._failed_chats
            self._failed_chats.clear()
            if self.clock() - last_full >= RESYNC_SECONDS:
                changed |= self.watched()
                last_full = self.clock()
            for chat_id in changed:
                self.spawn(chat_id)
            await asyncio.sleep(self.poll_seconds)

    async def watch_updates(self, td: Td) -> None:
        while True:
            event = await td.updates.get()
            kind = event.get("@type")
            if kind == "updateNewMessage":
                chat_id = int(event["message"]["chat_id"])
                if chat_id in self.watched():
                    self.spawn(chat_id)
            elif kind == "updateAuthorizationState":
                state = event["authorization_state"]["@type"]
                if state != "authorizationStateReady":
                    raise NotSignedIn(f"the Telegram session ended ({state})")
