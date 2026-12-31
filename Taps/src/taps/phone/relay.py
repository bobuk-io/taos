"""The phone tap's work: take the rules, and hand over every SMS and call a rule matches.

The inbox is read through whenever the phone says a message came, whenever the connection to its messages
is made again, and every few minutes in case the phone forgot to say. Each reading lists the newest
messages and weighs each one against every rule that has not weighed it yet (``state.json`` keeps which
rules have), so a message that came while the tap was down, or in the half a minute before it learnt of
a new rule, is forwarded all the same — at most ``CATCHUP`` late, and never older than the rule. Only a
message whose sender some rule wants is fetched whole. A call is forwarded as it rings; one that rang
while the daemon was down is not.

Nothing of a message is written down here, and what could not be taken yet is offered again, in
order, until it does.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any, Protocol

import httpx

from taps.common import OutOfDate, Outcome, save_json, until_taken
from taps.phone.rules import Call, Listed, Rule, Sms

log = logging.getLogger(__name__)

CATCHUP = 3 * 24 * 3600
SYNC_SECONDS = 300  # the inbox is read through this often even when the phone says nothing


class Phone(Protocol):
    name: str
    calls_connected: bool
    messages_connected: bool

    async def inbox(self) -> list[Listed]: ...
    async def message(self, listed: Listed) -> Sms: ...


class Backend(Protocol):
    """Where the rules come from and what they match goes: the rules and webhooks of taps/router.py."""

    async def rules(self, phone: Phone) -> tuple[list[Rule], int]: ...
    async def forward(self, rule: Rule, event: Sms | Call) -> Outcome: ...


class State:
    """``state.json``: for each recent message, its date, the rules that have weighed it and whether it is
    in the log; and since when messages are logged (the inbox before that is not)."""

    def __init__(self, path: Path, now: float | None = None) -> None:
        self.path = path
        try:
            raw = json.loads(path.read_text())
        except FileNotFoundError:
            raw = {}
        self.weighed: dict[str, dict[str, Any]] = {
            str(k): {"date": int(v["date"]), "rules": [str(r) for r in v.get("rules") or []], "logged": bool(v.get("logged"))}
            for k, v in (raw.get("weighed") or {}).items()
        }
        self.logged_since = int(raw.get("logged_since") or (now if now is not None else time.time()))

    def save(self) -> None:
        save_json(self.path, {"weighed": self.weighed, "logged_since": self.logged_since})


class Journal(Protocol):
    def add(self, entry: dict[str, Any], now: float | None = None) -> bool: ...


class Relay:
    def __init__(self, phone: Phone, backend: Backend, state: State, clock: Callable[[], float] = time.time,
                 journal: Journal | None = None) -> None:
        self.phone = phone
        self.backend = backend
        self.state = state
        self.clock = clock
        self.journal = journal
        self.rules: list[Rule] = []
        self.poll_seconds = 30
        self._sync_lock = asyncio.Lock()
        self._dirty = False
        self._tasks: set[asyncio.Task[None]] = set()

    def of(self, source: str) -> list[Rule]:
        return [rule for rule in self.rules if rule.source == source]

    def _floor(self, rule: Rule, now: float) -> int:
        return int(max(rule.created, now - CATCHUP))

    async def refresh(self) -> bool:
        """Take the rules. True when there is an SMS rule that was not there before."""
        before = {rule.id for rule in self.rules}
        self.rules, self.poll_seconds = await self.backend.rules(self.phone)
        return any(rule.id not in before for rule in self.of("sms"))

    # ── the inbox ────────────────────────────────────────────────────────────

    def spawn_sync(self) -> None:
        task = asyncio.create_task(self._sync_logged())
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    async def _sync_logged(self) -> None:
        try:
            await self.sync()
        except Exception as exc:  # noqa: BLE001 — read again next time
            log.warning("reading the inbox failed: %s", exc)

    async def sync(self) -> None:
        """Read the inbox through; one reading at a time, and a message that comes during a reading gets
        another one after it."""
        if self._sync_lock.locked():
            self._dirty = True
            return
        async with self._sync_lock:
            while True:
                self._dirty = False
                await self._read()
                if not self._dirty:
                    return

    async def _read(self) -> None:
        rules = self.of("sms")
        if (not rules and self.journal is None) or not self.phone.messages_connected:
            return
        now = self.clock()
        weighed = self.state.weighed
        for listed in sorted(await self.phone.inbox(), key=lambda m: m.date):
            entry = weighed.get(listed.id, {})
            done = entry.get("rules", [])
            due = [rule for rule in rules if rule.id not in done and listed.date >= self._floor(rule, now)]
            to_log = (self.journal is not None and not entry.get("logged")
                      and listed.date >= max(self.state.logged_since, now - CATCHUP))
            wanted = [rule for rule in due if rule.wants_sender(listed.sender, listed.name)]
            if not due and not to_log:
                continue
            forwarded = []
            if wanted or to_log:
                sms = await self.phone.message(listed)
                for rule in wanted:
                    if rule.matches(sms.text):
                        await self._forward(rule, sms)
                        forwarded.append(rule.id)
                if to_log and self.journal is not None:
                    self.journal.add({"kind": "sms", "id": sms.id, "date": sms.date, "sender": sms.sender,
                                      "name": sms.name, "text": sms.text, "forwarded": forwarded})
            weighed[listed.id] = {"date": listed.date, "rules": [*done, *(rule.id for rule in due)],
                                  "logged": bool(entry.get("logged") or to_log)}
            self.state.save()
        for key in [key for key, entry in weighed.items() if entry["date"] < now - 2 * CATCHUP]:
            del weighed[key]
        self.state.save()

    # ── calls ────────────────────────────────────────────────────────────────

    async def ring(self, call: Call) -> None:
        forwarded = []
        for rule in self.of("call"):
            if call.date >= rule.created and rule.wants_sender(call.number, call.name):
                await self._forward(rule, call)
                forwarded.append(rule.id)
        if self.journal is not None:
            self.journal.add({"kind": "call", "id": call.id, "date": call.date, "number": call.number,
                              "name": call.name, "forwarded": forwarded})

    async def _forward(self, rule: Rule, event: Sms | Call) -> None:
        outcome = await until_taken(lambda: self.backend.forward(rule, event))
        log.info("rule %s: %s %s", rule.id, event.id, "forwarded" if outcome == "done" else "dropped")

    # ── running ──────────────────────────────────────────────────────────────

    async def poll_forever(self) -> None:
        last_sync = 0.0
        while True:
            try:
                new_sms_rule = await self.refresh()
            except OutOfDate as exc:
                log.error("this tap is out of date, forwarding nothing until it is updated: %s", exc)
                self.rules = []
                new_sms_rule = False
            except (httpx.HTTPError, ValueError, KeyError) as exc:
                log.warning("could not get the rules: %s", exc)
                new_sms_rule = False
            if new_sms_rule or self.clock() - last_sync >= SYNC_SECONDS:
                last_sync = self.clock()
                self.spawn_sync()
            await asyncio.sleep(self.poll_seconds)
