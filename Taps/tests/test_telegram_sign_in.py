"""Signing in against a scripted TDLib: where the code went, asking for it again, a mistyped code."""

from __future__ import annotations

import asyncio
from pathlib import Path
from typing import Any

from taps.telegram import td as td_module
from taps.telegram.td import Parameters, Td, TdError, describe_code, sign_in

TELEGRAM = {"@type": "authenticationCodeTypeTelegramMessage", "length": 5}
SMS = {"@type": "authenticationCodeTypeSms", "length": 5}


def state(kind: str, **fields: Any) -> dict[str, Any]:
    return {"@type": "updateAuthorizationState", "authorization_state": {"@type": kind, **fields}}


def waiting_for_code(sent: dict[str, Any], following: dict[str, Any] | None) -> dict[str, Any]:
    return state("authorizationStateWaitCode", code_info={
        "phone_number": "+15550000000", "type": sent, "next_type": following, "timeout": 0 if following is None else 30,
    })


class FakeTd:
    """Answers the sign-in requests the way TDLib does: a new state follows each accepted one."""

    def __init__(self) -> None:
        self.updates: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
        self.calls: list[str] = []

    async def call(self, query: dict[str, Any]) -> dict[str, Any]:
        kind = query["@type"]
        self.calls.append(kind)
        if kind == "setTdlibParameters":
            self.updates.put_nowait(state("authorizationStateWaitPhoneNumber"))
        elif kind == "setAuthenticationPhoneNumber":
            self.updates.put_nowait(waiting_for_code(TELEGRAM, SMS))
        elif kind == "resendAuthenticationCode":
            self.updates.put_nowait(waiting_for_code(SMS, None))
        elif kind == "checkAuthenticationCode":
            if query["code"] != "12345":
                raise TdError(400, "PHONE_CODE_INVALID")
            self.updates.put_nowait(state("authorizationStateWaitPassword", password_hint="cat"))
        elif kind == "checkAuthenticationPassword":
            self.updates.put_nowait(state("authorizationStateReady"))
        return {"@type": "ok"}


def test_where_the_code_went_is_told():
    assert describe_code(waiting_for_code(TELEGRAM, SMS)["authorization_state"]["code_info"]) == (
        "Telegram sent the code to +15550000000 as a message from «Telegram» in the Telegram app where this "
        "account is signed in. It can be sent again by SMS, after 30 s."
    )
    assert describe_code({"type": {"@type": "authenticationCodeTypeNew"}}) == "Telegram sent the code to ? (authenticationCodeTypeNew)."


async def test_a_code_asked_for_again_and_a_mistyped_one(capsys):
    td = FakeTd()
    # A stale state still queued is skipped for the newest one.
    td.updates.put_nowait(state("authorizationStateWaitTdlibParameters"))
    answers = iter(["+15550000000", "", "00000", "12345", "secret"])
    asked: list[tuple[str, bool]] = []

    async def ask(prompt: str, secret: bool) -> str:
        asked.append((prompt, secret))
        return next(answers)

    await sign_in(td, Parameters(1, "h", Path("/tmp/x"), b"k" * 32), ask)  # type: ignore[arg-type]
    assert td.calls == ["setTdlibParameters", "setAuthenticationPhoneNumber", "resendAuthenticationCode",
                        "checkAuthenticationCode", "checkAuthenticationCode", "checkAuthenticationPassword"]
    assert asked[-1] == ("Telegram password (hint: cat)", True)
    out = capsys.readouterr().out
    assert "in the Telegram app" in out and "Telegram sent the code to +15550000000 by SMS." in out
    assert "Telegram: PHONE_CODE_INVALID" in out


def test_tdlib_keeps_messages_out_of_the_journal(monkeypatch: Any) -> None:
    """From verbosity 1 up it writes whole messages it could not process to stderr, in the clear."""
    asked: list[bytes] = []
    monkeypatch.setattr(td_module.tdjson, "td_execute", asked.append)
    monkeypatch.setattr(td_module.tdjson, "td_create_client_id", lambda: 1)
    Td()
    assert asked == [b'{"@type": "setLogVerbosityLevel", "new_verbosity_level": 0}']
