"""The Telegram tap inside the service: set up, signed in and run from the page.

The application's ``api_id`` and ``api_hash`` (my.telegram.org) are set on the page. The session TDLib keeps
on disk is encrypted with a key made (scrypt) from the service's passphrase and this tap's own salt, so the
tap runs only while the service is unlocked (taps/service.py); the key lives in memory until it is locked.
Signing in asks, on the page, for whatever Telegram wants — the phone number, the code, the account's
password — and hands each answer straight to TDLib; nothing of them is stored.

States: ``unconfigured``, ``locked`` (the service is), ``signed_out`` (no session yet), ``stopped`` (a
session, not running: see ``error``), ``starting``, ``asking`` (Telegram wants an answer: ``prompt``),
``running``.
"""

from __future__ import annotations

import asyncio
import hashlib
import logging
import os
import shutil
from collections.abc import Callable
from pathlib import Path
from typing import Any

from taps.router import Router
from taps.settings import Settings
from taps.telegram.relay import Relay, State, TdTelegram
from taps.telegram.td import NotSignedIn, Parameters, Td, TdError, sign_in

log = logging.getLogger(__name__)


def derive_key(passphrase: str, salt: bytes) -> bytes:
    return hashlib.scrypt(passphrase.encode(), salt=salt, n=2**15, r=8, p=1, maxmem=64 * 1024 * 1024, dklen=32)


class TelegramTap:
    def __init__(self, data_dir: Path, settings: Settings, router: Router, make_td: Callable[[], Td] = Td) -> None:
        self.dir = data_dir
        self.settings = settings
        self.router = router
        self._make_td = make_td
        self.error = ""
        self.account = ""
        self.prompt: dict[str, Any] | None = None
        self._key: bytes | None = None
        self._running = False
        self._notes: list[str] = []
        self._answer: asyncio.Future[str] | None = None
        self._td: Td | None = None
        self._session: asyncio.Task[None] | None = None

    # ── what it is ───────────────────────────────────────────────────────────

    @property
    def configured(self) -> bool:
        app = self.settings.get("telegram")
        return bool(app.get("api_id") and app.get("api_hash"))

    @property
    def has_session(self) -> bool:
        return (self.dir / "tdlib").exists()

    @property
    def state(self) -> str:
        if not self.configured:
            return "unconfigured"
        if self._session is not None and not self._session.done():
            return "asking" if self.prompt is not None else ("running" if self._running else "starting")
        if self._key is None:
            return "locked"
        return "stopped" if self.has_session else "signed_out"

    def status(self) -> dict[str, Any]:
        app = self.settings.get("telegram")
        return {"state": self.state, "error": self.error, "account": self.account, "prompt": self.prompt,
                "api_id": app.get("api_id") or None}

    def salt(self) -> bytes:
        """This tap's salt for its key, made once and kept when the session is signed out."""
        path = self.dir / "salt"
        if not path.exists():
            self.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
            path.write_bytes(os.urandom(16))
            path.chmod(0o600)
        return path.read_bytes()

    # ── what the service and the page ask for ────────────────────────────────

    async def unlocked(self, key: bytes) -> None:
        """The service was unlocked: with a session, start it."""
        self._key = key
        if self.configured and self.has_session:
            self._start()

    async def locked(self) -> None:
        await self._stop()
        self._key, self.prompt, self.account = None, None, ""

    async def configure(self, api_id: Any, api_hash: Any) -> None:
        try:
            number = int(str(api_id).strip())
        except ValueError:
            raise ValueError("api_id is a number (my.telegram.org → API development tools)") from None
        secret = str(api_hash or "").strip().lower()
        if len(secret) != 32 or not all(c in "0123456789abcdef" for c in secret):
            raise ValueError("api_hash is 32 hexadecimal characters (my.telegram.org → API development tools)")
        await self._stop()
        self.settings.put("telegram", {"api_id": number, "api_hash": secret})
        self.error = ""
        if self._key is not None and self.has_session:
            self._start()

    async def sign_in(self) -> None:
        if not self.configured:
            raise ValueError("set the application's api_id and api_hash first")
        if self._key is None:
            raise ValueError("unlock the service first")
        if self.state in ("starting", "asking", "running"):
            raise ValueError(f"already {self.state}")
        self._start()

    def answer(self, value: str) -> None:
        if self.prompt is None or self._answer is None or self._answer.done():
            raise ValueError("Telegram is not asking for anything")
        self._answer.set_result(value.strip())

    async def logout(self) -> None:
        """End the session on Telegram's side and delete it here (the salt stays: the key is still right)."""
        td = self._td
        if self.state != "running" or td is None:
            raise ValueError("only a running session can be ended")
        await self._stop(close=False)
        try:
            await td.call({"@type": "logOut"})
        finally:
            await td.close()
            self._td = None
            self._forget_session()
            self.account, self.error = "", ""

    async def remove(self) -> None:
        """Forget Telegram here altogether: the application's settings and the local session."""
        await self._stop()
        self._forget_session()
        self.settings.put("telegram", None)
        self.account, self.error = "", ""

    def _forget_session(self) -> None:
        for name in ("tdlib", "files"):
            shutil.rmtree(self.dir / name, ignore_errors=True)
        (self.dir / "state.json").unlink(missing_ok=True)

    async def chats(self) -> list[dict[str, Any]]:
        td = self._td
        if self.state != "running" or td is None:
            raise ValueError("Telegram is not running")
        listed = await td.call({"@type": "getChats", "chat_list": {"@type": "chatListMain"}, "limit": 100})
        found = []
        for chat_id in listed.get("chat_ids") or []:
            chat = await td.call({"@type": "getChat", "chat_id": chat_id})
            username = ""
            if chat["type"]["@type"] == "chatTypePrivate":
                user = await td.call({"@type": "getUser", "user_id": chat["type"]["user_id"]})
                active = (user.get("usernames") or {}).get("active_usernames") or []
                username = f"@{active[0]}" if active else ""
            found.append({"id": chat_id, "title": chat.get("title", ""), "username": username})
        return found

    # ── the session ──────────────────────────────────────────────────────────

    def _start(self) -> None:
        self.error, self._notes, self._running = "", [], False
        self._session = asyncio.create_task(self._run())

    async def _ask(self, prompt: str, secret: bool) -> str:
        self._answer = asyncio.get_running_loop().create_future()
        self.prompt = {"text": prompt, "secret": secret, "notes": list(self._notes),
                       "resend": prompt == "Code" and any("sent again" in note for note in self._notes)}
        try:
            return await self._answer
        finally:
            self.prompt, self._answer, self._notes = None, None, []

    def _inform(self, note: str) -> None:
        self._notes.append(note)
        if self.prompt is not None:
            self.prompt["notes"] = list(self._notes)

    async def _run(self) -> None:
        assert self._key is not None
        app = self.settings.get("telegram")
        td = self._make_td()
        td.start()
        self._td = td
        try:
            await sign_in(td, Parameters(int(app["api_id"]), str(app["api_hash"]), self.dir, self._key), self._ask, self._inform)
            # Stay offline, so the phone keeps its notifications; and never open a chat, so nothing is read.
            await td.call({"@type": "setOption", "name": "online", "value": {"@type": "optionValueBoolean", "value": False}})
            me = await td.call({"@type": "getMe"})
            self.account = f"{me.get('first_name', '')} {me.get('last_name', '')}".strip() + f" (id {me['id']})"
            self._running = True
            log.info("telegram: signed in as %s", me["id"])
            relay = Relay(TdTelegram(td), self.router.telegram(), State(self.dir / "state.json"))
            jobs = [asyncio.create_task(relay.poll_forever()), asyncio.create_task(relay.watch_updates(td))]
            try:
                done, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_EXCEPTION)
                for job in done:
                    job.result()
            finally:
                for task in [*jobs, *relay._tasks]:
                    task.cancel()
        except asyncio.CancelledError:
            raise
        except TdError as exc:
            self.error = ("The session was made with another passphrase: sign out of Telegram here and sign in again."
                          if exc.code == 401 else f"Telegram: {exc.message}")
            await td.stop()
            self._td = None
        except NotSignedIn as exc:
            # Telegram ended the session (from another device, say): signing in again asks for the code.
            self.error = f"{exc}; sign in again."
            await td.stop()
            self._td = None
            self._forget_session()
        except Exception as exc:  # noqa: BLE001 — shown on the page; signing in or unlocking starts afresh
            log.exception("telegram tap failed")
            self.error = f"Stopped: {exc}"
            await td.close()
            self._td = None
        finally:
            self._running = False

    async def _stop(self, close: bool = True) -> None:
        if self._session is not None and not self._session.done():
            self._session.cancel()
            await asyncio.gather(self._session, return_exceptions=True)
        self._session = None
        if close and self._td is not None:
            await self._td.close()
            self._td = None
