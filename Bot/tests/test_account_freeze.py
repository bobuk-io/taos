"""Frozen accounts in the bot library (docs/protocol.md "Frozen accounts",
docs/python-bot-library.md "A frozen account"): ``403 account_frozen`` naming the bot's own account
stops the bot as a wipe does; naming the account a send reaches, it is final for that send."""

from __future__ import annotations

import asyncio
import io
import json
import urllib.error
from typing import Any
from unittest import mock

import pytest

import tao_bot.app as app_module
from tao_bot import (
    AccountFrozen,
    Blocked,
    Bot,
    Chat,
    DeviceWiped,
    LockedOut,
    RecipientFrozen,
    TaoBotClient,
    TaoBotRequestError,
)
from tao_bot.app import TaoBotApp, TaoBotTokenApp, message_plaintext
from tao_bot.client import _blocking_request_bytes
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import b64encode
from tao_bot.testing import BotTester

from test_hardening import FakeClient, account_record, e2e_app

OWN = "BotOwnAccount000000000000000000000000000000"
OTHER = "SomeoneElse0000000000000000000000000000000"


def _http_error(body: dict[str, Any]) -> urllib.error.HTTPError:
    raw = json.dumps(body).encode()
    return urllib.error.HTTPError("http://broker/v1/messages", 403, "refused", {}, io.BytesIO(raw))


def _refusal(body: dict[str, Any], headers: dict[str, str]) -> TaoBotRequestError:
    with mock.patch("urllib.request.urlopen", side_effect=_http_error(body)), mock.patch(
        "urllib.request.OpenerDirector.open", side_effect=_http_error(body)
    ):
        with pytest.raises(TaoBotRequestError) as raised:
            _blocking_request_bytes("http://broker/v1/messages", "POST", b"{}", headers)
    return raised.value


def test_account_frozen_is_the_bots_own_when_it_names_the_signer() -> None:
    signed = {"x-tao-account-id": OWN, "x-tao-device-id": "bot"}
    own = _refusal({"error": "account_frozen", "account_id": OWN}, signed)
    assert isinstance(own, AccountFrozen) and isinstance(own, LockedOut)
    assert not isinstance(own, Blocked) and not isinstance(own, DeviceWiped)
    assert own.account_id == OWN
    assert "switched off" in str(own) and "account_frozen" in str(own)
    # A signed request refused without a name is about the signer.
    assert isinstance(_refusal({"error": "account_frozen"}, signed), AccountFrozen)


def test_account_frozen_naming_another_account_is_final_like_blocked() -> None:
    signed = {"X-Tao-Account-Id": OWN}
    other = _refusal({"error": "account_frozen", "account_id": OTHER}, signed)
    assert isinstance(other, RecipientFrozen) and isinstance(other, Blocked)
    assert not isinstance(other, LockedOut)
    assert other.account_id == OTHER
    # A token bot's request has no signer: the broker never freezes a server-trusted bot.
    token = _refusal({"error": "account_frozen", "account_id": OTHER}, {"authorization": "Bearer t"})
    assert isinstance(token, RecipientFrozen)


class FrameSocket:
    def __init__(self, frames: list[str]) -> None:
        self.frames = frames

    async def __aenter__(self) -> "FrameSocket":
        return self

    async def __aexit__(self, *_: Any) -> None:
        return None

    def __aiter__(self) -> Any:
        async def frames() -> Any:
            for frame in self.frames:
                yield frame

        return frames()


def test_the_freeze_frame_ends_the_live_socket_with_account_frozen() -> None:
    keys = AccountKeys.generate()
    client = TaoBotClient("https://tao.example", keys, "bot-device")

    def connect(url: str, **_: Any) -> FrameSocket:
        return FrameSocket([json.dumps({"type": "account_frozen"}), "never read"])

    async def collect() -> list[Any]:
        return [item async for item in client.live_deliveries()]

    with mock.patch("tao_bot.client.websockets.connect", connect):
        with pytest.raises(AccountFrozen) as raised:
            asyncio.run(collect())
    assert raised.value.account_id == keys.account_id


class FrozenClient(FakeClient):
    """A broker on which the admin froze the bot's own account while its socket was open."""

    def __init__(self, *args: Any) -> None:
        super().__init__(*args)
        self.connections = 0

    async def pending_subscriptions(self) -> dict[str, Any]:
        return {"requests": []}

    async def inbox(self) -> dict[str, Any]:
        return {"messages": []}

    async def live_deliveries(self, *, calls: bool = False, connected: Any = None) -> Any:
        self.connections += 1
        if connected is not None:
            await connected()
        raise AccountFrozen(403, {"error": "account_frozen", "account_id": self.keys.account_id})
        yield  # pragma: no cover - an async generator


def test_the_bot_stops_on_its_own_freeze_without_reconnecting_or_acknowledging() -> None:
    bot_keys = AccountKeys.generate()
    client = FrozenClient(bot_keys, {})
    app = TaoBotApp(
        client=client,
        keys=bot_keys,
        label="Bot",
        avatar_file=None,
        sent_profile_account_ids=set(),
        write_profile_state=lambda _updated: pytest.fail("the state file is not touched"),
    )

    async def handler(message: Any) -> bytes:
        raise AssertionError("nothing is handled")

    with mock.patch.object(app_module, "RECONNECT_INITIAL_DELAY", 0.01), mock.patch("sys.stdout"):
        with pytest.raises(AccountFrozen):
            asyncio.run(app.run(handler, poll_interval=60))
    assert client.connections == 1, "no reconnect after a freeze"
    assert client.acked == []


class FrozenReaderClient(FakeClient):
    """A broker on which the admin froze the bot's reader: every send is refused for good."""

    async def send_message(self, envelope: Any) -> dict[str, Any]:
        self.sent.append(envelope)
        raise RecipientFrozen(
            403, {"error": "account_frozen", "account_id": envelope.recipient_account_id}
        )


def test_a_reply_to_a_frozen_reader_is_not_retried_and_the_message_is_acknowledged(
    caplog: pytest.LogCaptureFixture,
) -> None:
    peer = AccountKeys.generate()
    app, _, bot_keys = e2e_app({peer.account_id: account_record(peer)})
    client = FrozenReaderClient(bot_keys, {peer.account_id: account_record(peer)})
    app.client = client
    bot = Bot(max_attempts=3, retry_delay=0)

    @bot.message
    def handle(chat: Chat) -> str:
        return "an answer that reaches nobody"

    incoming = peer.message_envelope(
        sender_device_id="peer-device",
        recipient_account_id=bot_keys.account_id,
        recipient_encryption_public_key=bot_keys.encryption_public_key,
        plaintext=message_plaintext("hello"),
    )
    with caplog.at_level("INFO", logger="tao_bot"):
        asyncio.run(app.process_envelope(incoming, bot._handle_message))
    assert len(client.sent) == 1, "tried once, never again"
    assert client.acked == [[incoming.message_id]]
    assert "switched their account off" in caplog.text
    assert "Traceback" not in caplog.text, "not reported as an error of the bot"
    assert all(record.levelname == "INFO" for record in caplog.records)


class FrozenReaderTokenClient:
    def __init__(self) -> None:
        self.polls = 0
        self.sends = 0
        self.acked: list[list[str]] = []

    async def poll(self, *, cursor: str | None, wait: float) -> dict[str, Any]:
        self.polls += 1
        if self.polls > 1:
            raise asyncio.CancelledError
        return {"updates": [{
            "message_id": "u1", "sender_account_id": "person", "sender_device_id": "phone",
            "sent_at": 1_700_000_000_000, "plaintext_b64": b64encode(message_plaintext("hi")),
        }], "cursor": "c1"}

    async def send(self, recipient: str, plaintext: bytes, **_: Any) -> dict[str, Any]:
        self.sends += 1
        raise RecipientFrozen(403, {"error": "account_frozen", "account_id": recipient})

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {}


def test_a_token_bot_with_a_frozen_reader_acknowledges_and_goes_on(
    caplog: pytest.LogCaptureFixture,
) -> None:
    client = FrozenReaderTokenClient()
    app = TaoBotTokenApp(client=client, account_id="bot", write_cursor=lambda _c: None)  # type: ignore[arg-type]
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> str:
        return "ok"

    with caplog.at_level("INFO", logger="tao_bot"), pytest.raises(asyncio.CancelledError):
        asyncio.run(app.poll_updates_forever(bot._handle_message, wait=0))
    assert client.sends == 1
    assert client.acked == [["u1"]]
    assert "failed after" not in caplog.text
    assert "switched their account off" in caplog.text


def test_the_testing_kit_freezes_a_person() -> None:
    bot = Bot()

    @bot.message
    def echo(chat: Chat) -> str:
        return f"echo: {chat.text}"

    async def scenario() -> None:
        async with BotTester(bot) as tester:
            alice = tester.person("Alice")
            assert (await alice.say("one")).texts == ["echo: one"]
            alice.freeze()
            assert (await alice.say("two")).texts == []
            assert tester.failures == []
            alice.unfreeze()
            assert (await alice.say("three")).texts == ["echo: three"]

    asyncio.run(scenario())
