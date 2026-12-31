"""TDLib over its JSON interface (the ``tdjson`` package): requests, updates, and signing in.

``td_receive`` blocks, so it runs in a worker thread; a response is matched to its request by
``@extra``, everything else is an update and goes to ``updates``. Signing in asks for the phone, the code
and the password through a callback (the page answers it) and says what Telegram did through another.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import tdjson

log = logging.getLogger(__name__)


class TdError(Exception):
    def __init__(self, code: int, message: str) -> None:
        super().__init__(f"{code}: {message}")
        self.code = code
        self.message = message


class NotSignedIn(Exception):
    """The account has to be signed in again, on the page."""


# TDLib logs to stderr, which is the service's journal, in the clear. From level 1 up that includes whole messages
# it could not process, so only fatal errors may go there.
LOG_VERBOSITY = 0


class Td:
    def __init__(self) -> None:
        tdjson.td_execute(json.dumps({"@type": "setLogVerbosityLevel", "new_verbosity_level": LOG_VERBOSITY}).encode())
        self.client_id = tdjson.td_create_client_id()
        self.updates: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
        self._pending: dict[str, asyncio.Future[dict[str, Any]]] = {}
        self._seq = 0
        self._reader: asyncio.Task[None] | None = None
        self._stopping = False

    def start(self) -> None:
        self._reader = asyncio.create_task(self._read())
        # A client starts working on its first request.
        self._send({"@type": "getOption", "name": "version"})

    async def stop(self) -> None:
        self._stopping = True
        if self._reader is not None:
            await self._reader

    async def _read(self) -> None:
        while not self._stopping:
            raw = await asyncio.to_thread(tdjson.td_receive, 0.5)
            if not raw:
                continue
            event = json.loads(raw)
            if event.get("@client_id", self.client_id) != self.client_id:
                continue
            future = self._pending.pop(str(event.get("@extra", "")), None)
            if future is not None:
                if not future.done():
                    future.set_result(event)
            else:
                self.updates.put_nowait(event)

    def _send(self, query: dict[str, Any]) -> None:
        tdjson.td_send(self.client_id, json.dumps(query).encode())

    async def call(self, query: dict[str, Any]) -> dict[str, Any]:
        self._seq += 1
        extra = str(self._seq)
        future: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[extra] = future
        self._send({**query, "@extra": extra})
        result = await future
        if result.get("@type") == "error":
            raise TdError(int(result.get("code", 0)), str(result.get("message", "")))
        return result

    async def close(self, timeout: float = 15.0) -> None:
        """Let TDLib flush its database and stop; then stop reading."""
        self._send({"@type": "close"})
        try:
            await asyncio.wait_for(self._wait_state("authorizationStateClosed"), timeout)
        except TimeoutError:
            log.warning("TDLib did not close in %.0f s", timeout)
        await self.stop()

    async def _wait_state(self, wanted: str) -> None:
        while True:
            event = await self.updates.get()
            if event.get("@type") == "updateAuthorizationState" and event["authorization_state"]["@type"] == wanted:
                return


@dataclass(frozen=True)
class Parameters:
    api_id: int
    api_hash: str
    data_dir: Path
    key: bytes

    def as_query(self) -> dict[str, Any]:
        return {
            "@type": "setTdlibParameters",
            "use_test_dc": False,
            "database_directory": str(self.data_dir / "tdlib"),
            "files_directory": str(self.data_dir / "files"),
            "database_encryption_key": base64.b64encode(self.key).decode(),
            "use_file_database": False,
            "use_chat_info_database": True,
            "use_message_database": True,
            "use_secret_chats": False,
            "api_id": self.api_id,
            "api_hash": self.api_hash,
            "system_language_code": "en",
            "device_model": "TaoS Taps",
            "system_version": "",
            "application_version": "0.1",
        }


Ask = Callable[[str, bool], Awaitable[str]]
Inform = Callable[[str], None]

# Where Telegram says it sent the login code (authenticationCodeInfo.type).
CODE_PLACES = {
    "authenticationCodeTypeTelegramMessage": "as a message from «Telegram» in the Telegram app where this account is signed in",
    "authenticationCodeTypeSms": "by SMS",
    "authenticationCodeTypeSmsWord": "by SMS (a word)",
    "authenticationCodeTypeSmsPhrase": "by SMS (a phrase)",
    "authenticationCodeTypeCall": "by a phone call",
    "authenticationCodeTypeFlashCall": "as a missed call: the code is the calling number",
    "authenticationCodeTypeMissedCall": "as a missed call: the code is the last digits of the calling number",
    "authenticationCodeTypeFragment": "on fragment.com",
    "authenticationCodeTypeFirebaseAndroid": "by SMS",
    "authenticationCodeTypeFirebaseIos": "by SMS",
}


def describe_code(info: dict[str, Any]) -> str:
    sent = str((info.get("type") or {}).get("@type", ""))
    line = f"Telegram sent the code to {info.get('phone_number', '?')} {CODE_PLACES.get(sent, f'({sent})')}."
    following = str((info.get("next_type") or {}).get("@type", ""))
    if following:
        wait = int(info.get("timeout") or 0)
        line += (f" It can be sent again {CODE_PLACES.get(following, f'({following})')}"
                 + (f", after {wait} s." if wait else "."))
    return line


async def _until_accepted(td: Td, ask: Ask, inform: Inform, prompt: str, secret: bool,
                          query: Callable[[str], dict[str, Any]]) -> None:
    """Ask until TDLib takes the answer: a mistyped code or password is asked for again."""
    while True:
        answer = await ask(prompt, secret)
        try:
            await td.call(query(answer))
            return
        except TdError as exc:
            inform(f"Telegram: {exc.message}")


async def _code(td: Td, ask: Ask, inform: Inform, info: dict[str, Any]) -> None:
    """The login code; an empty answer asks Telegram to send it again, the next way it offers."""
    inform(describe_code(info))
    while True:
        code = await ask("Code", False)
        try:
            if code:
                await td.call({"@type": "checkAuthenticationCode", "code": code})
                return
            if info.get("next_type"):
                await td.call({"@type": "resendAuthenticationCode"})
                return  # TDLib reports the new state, with where the code went this time
            inform("Telegram offers no other way to send it; wait for this one.")
        except TdError as exc:
            inform(f"Telegram: {exc.message}")


async def _newest_state(td: Td) -> dict[str, Any]:
    """The current authorization state: the newest one reported, skipping any that are already stale."""
    state: dict[str, Any] | None = None
    while state is None or not td.updates.empty():
        event = await td.updates.get()
        if event.get("@type") == "updateAuthorizationState":
            state = event["authorization_state"]
    return state


async def sign_in(td: Td, parameters: Parameters, ask: Ask | None, inform: Inform = print) -> None:
    """Drive TDLib to a signed-in account. Without ``ask`` nothing is asked but the key: an account that is
    not signed in raises NotSignedIn. A wrong key raises TdError 401."""
    while True:
        state = await _newest_state(td)
        kind = state["@type"]
        if kind == "authorizationStateReady":
            return
        if kind == "authorizationStateWaitTdlibParameters":
            await td.call(parameters.as_query())
        elif kind in ("authorizationStateClosed", "authorizationStateClosing", "authorizationStateLoggingOut"):
            raise NotSignedIn("the Telegram session is closed")
        elif ask is None:
            raise NotSignedIn(f"the account is not signed in ({kind})")
        elif kind == "authorizationStateWaitPhoneNumber":
            await _until_accepted(td, ask, inform, "Phone number (+…)", False,
                                  lambda phone: {"@type": "setAuthenticationPhoneNumber", "phone_number": phone})
        elif kind == "authorizationStateWaitEmailAddress":
            await _until_accepted(td, ask, inform, "Login email", False,
                                  lambda email: {"@type": "setAuthenticationEmailAddress", "email_address": email})
        elif kind == "authorizationStateWaitEmailCode":
            await _until_accepted(td, ask, inform, "Code from the email", False, lambda code: {
                "@type": "checkAuthenticationEmailCode",
                "code": {"@type": "emailAddressAuthenticationCode", "code": code},
            })
        elif kind == "authorizationStateWaitCode":
            await _code(td, ask, inform, state.get("code_info") or {})
        elif kind == "authorizationStateWaitPassword":
            hint = state.get("password_hint") or ""
            prompt = f"Telegram password{f' (hint: {hint})' if hint else ''}"
            await _until_accepted(td, ask, inform, prompt, True,
                                  lambda password: {"@type": "checkAuthenticationPassword", "password": password})
        else:
            raise NotSignedIn(f"cannot sign in from {kind}; sign in with an existing account")
