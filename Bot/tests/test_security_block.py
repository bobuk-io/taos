"""The bot library's part of the security block (docs/python-bot-library.md, docs/protocol.md
"Orphan files", "Blocking", "Remote wipe", "What a push carries")."""

from __future__ import annotations

import asyncio
import io
import json
import urllib.error
from typing import Any
from unittest import mock

import pytest

import tao_bot.app as app_module
from tao_bot import Blocked, Bot, Chat, DeviceWiped, TaoBotClient, TaoBotRequestError
from tao_bot.app import TaoBotApp, TaoBotTokenApp, message_plaintext
from tao_bot.client import _blocking_request_bytes
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import attachment_file_ids, b64encode, canonical_message

from test_hardening import FakeClient, account_record, e2e_app

FILE_A = "0123456789abcdef0123456789abcdef"
FILE_B = "fedcba9876543210fedcba9876543210"


def _message(attachments: list[dict]) -> bytes:
    return json.dumps(
        {"version": "v1", "kind": "tao-silence-message", "text": "files", "attachments": attachments}
    ).encode()


def test_envelopes_name_the_files_their_attachments_point_at() -> None:
    sender, recipient = AccountKeys.generate(), AccountKeys.generate()
    plaintext = _message(
        [
            {"kind": "image", "filename": "a.jpg", "mime_type": "image/jpeg", "data": "", "blob": {"file_id": FILE_A}},
            {"kind": "file", "filename": "b.pdf", "mime_type": "application/pdf", "data": "", "blob": {"file_id": FILE_B}},
            {"kind": "file", "filename": "again.pdf", "mime_type": "application/pdf", "data": "", "blob": {"file_id": FILE_A}},
            {"kind": "image", "filename": "inline.png", "mime_type": "image/png", "data": "AAAA"},
        ]
    )
    envelope = sender.message_envelope(
        sender_device_id="bot",
        recipient_account_id=recipient.account_id,
        recipient_encryption_public_key=recipient.encryption_public_key,
        plaintext=plaintext,
    )
    assert envelope.file_ids == (FILE_A, FILE_B)
    body = json.loads(envelope.as_json())
    assert body["file_ids"] == [FILE_A, FILE_B]
    # The hint is unsigned: the signature covers the same canon as without it.
    assert sender.verify_own_signature(
        canonical_message(envelope).encode(), envelope.envelope_signature
    )


def test_envelopes_without_encrypted_files_carry_no_hint() -> None:
    sender, recipient = AccountKeys.generate(), AccountKeys.generate()
    for plaintext in (
        _message([{"kind": "image", "filename": "x.png", "mime_type": "image/png", "data": "AAAA"}]),
        b"legacy text",
        json.dumps({"version": "v1", "kind": "tao-silence-reaction", "emoji": "x"}).encode(),
        _message([{"kind": "file", "blob": {"file_id": "NOT-A-FILE-ID"}}]),
    ):
        envelope = sender.message_envelope(
            sender_device_id="bot",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=plaintext,
        )
        assert envelope.file_ids is None
        assert "file_ids" not in json.loads(envelope.as_json())


def test_at_most_32_file_ids() -> None:
    attachments = [{"kind": "file", "blob": {"file_id": f"{n:032x}"}} for n in range(40)]
    ids = attachment_file_ids(_message(attachments))
    assert ids is not None and len(ids) == 32


# ---- 403 blocked is final (docs/protocol.md "Blocking") ----



def _http_error(status: int, body: bytes) -> urllib.error.HTTPError:
    return urllib.error.HTTPError("http://broker/v1/messages", status, "refused", {}, io.BytesIO(body))


def test_403_blocked_raises_blocked_and_other_403s_do_not() -> None:
    with mock.patch("urllib.request.urlopen", side_effect=_http_error(403, b'{"error":"blocked"}')):
        with pytest.raises(Blocked) as raised:
            _blocking_request_bytes("http://broker/v1/messages", "POST", b"{}", {})
    assert raised.value.status == 403 and isinstance(raised.value, TaoBotRequestError)
    with mock.patch(
        "urllib.request.urlopen",
        side_effect=_http_error(403, b'{"error":"accepted subscription required"}'),
    ):
        with pytest.raises(TaoBotRequestError) as raised:
            _blocking_request_bytes("http://broker/v1/messages", "POST", b"{}", {})
    assert not isinstance(raised.value, Blocked)


class BlockingClient(FakeClient):
    """A broker on which the peer blocks the bot: every send is refused with 403 blocked."""

    async def send_message(self, envelope: Any) -> dict[str, Any]:
        self.sent.append(envelope)
        raise Blocked(403, {"error": "blocked"})


def test_a_blocked_reply_is_not_retried_and_the_message_is_acknowledged(
    caplog: pytest.LogCaptureFixture,
) -> None:
    peer = AccountKeys.generate()
    app, _, bot_keys = e2e_app({peer.account_id: account_record(peer)})
    client = BlockingClient(bot_keys, {peer.account_id: account_record(peer)})
    app.client = client
    bot = Bot()

    @bot.message
    def handle(chat: Chat) -> str:
        return "an answer they will never get"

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
    assert "block this bot" in caplog.text
    assert "Traceback" not in caplog.text, "not reported as an error of the bot"
    assert all(record.levelname == "INFO" for record in caplog.records)


class BlockedTokenClient:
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
        raise Blocked(403, {"error": "blocked"})

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {}


def test_a_token_bot_blocked_by_its_reader_acknowledges_and_goes_on(
    caplog: pytest.LogCaptureFixture,
) -> None:
    client = BlockedTokenClient()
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
    assert "block this bot" in caplog.text


# ---- device_wiped stops the bot (docs/protocol.md "Remote wipe") ----



def test_403_device_wiped_raises_device_wiped_naming_who_ordered_it() -> None:
    body = b'{"error":"device_wiped","by":"admin"}'
    with mock.patch("urllib.request.urlopen", side_effect=_http_error(403, body)):
        with pytest.raises(DeviceWiped) as raised:
            _blocking_request_bytes("http://broker/v1/inbox/bot", "GET", b"", {})
    assert raised.value.by == "admin"
    assert "wiped" in str(raised.value) and "admin" in str(raised.value)


class WipeFrameSocket:
    def __init__(self, frames: list[str]) -> None:
        self.frames = frames

    async def __aenter__(self) -> "WipeFrameSocket":
        return self

    async def __aexit__(self, *_: Any) -> None:
        return None

    def __aiter__(self) -> Any:
        async def frames() -> Any:
            for frame in self.frames:
                yield frame

        return frames()


def test_the_wipe_frame_ends_the_live_socket_with_device_wiped() -> None:
    client = TaoBotClient("https://tao.example", AccountKeys.generate(), "bot-device")

    def connect(url: str, **_: Any) -> WipeFrameSocket:
        return WipeFrameSocket([json.dumps({"type": "wipe", "by": "account"}), "never read"])

    async def collect() -> list[Any]:
        return [item async for item in client.live_deliveries()]

    with mock.patch("tao_bot.client.websockets.connect", connect):
        with pytest.raises(DeviceWiped) as raised:
            asyncio.run(collect())
    assert raised.value.by == "account"


class WipedClient(FakeClient):
    """A broker that wiped this bot's device while the socket was open."""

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
        raise DeviceWiped(403, {"error": "device_wiped", "by": "admin"})
        yield  # pragma: no cover - an async generator


def test_a_refused_handshake_asks_the_broker_why() -> None:
    from websockets.datastructures import Headers
    from websockets.exceptions import InvalidStatus
    from websockets.http11 import Response

    client = TaoBotClient("https://tao.example", AccountKeys.generate(), "bot-device")

    def connect(url: str, **_: Any) -> Any:
        raise InvalidStatus(Response(403, "Forbidden", Headers()))

    async def devices() -> dict[str, Any]:
        raise DeviceWiped(403, {"error": "device_wiped", "by": "admin"})

    async def collect() -> list[Any]:
        return [item async for item in client.live_deliveries()]

    with mock.patch("tao_bot.client.websockets.connect", connect), mock.patch.object(client, "devices", devices):
        with pytest.raises(DeviceWiped):
            asyncio.run(collect())


def test_the_bot_stops_on_device_wiped_without_reconnecting_or_acknowledging() -> None:
    bot_keys = AccountKeys.generate()
    client = WipedClient(bot_keys, {})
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
        with pytest.raises(DeviceWiped):
            asyncio.run(app.run(handler, poll_interval=60))
    assert client.connections == 1, "no reconnect after a wipe"
    assert client.acked == []


# ---- push_preview is retired (docs/protocol.md "Messages", "What a push carries") ----


def test_no_envelope_and_no_token_send_carries_a_preview() -> None:
    sender, recipient = AccountKeys.generate(), AccountKeys.generate()
    envelope = sender.message_envelope(
        sender_device_id="bot",
        recipient_account_id=recipient.account_id,
        recipient_encryption_public_key=recipient.encryption_public_key,
        plaintext=message_plaintext("the card is 4111 1111 1111 1111"),
        push_preview="the card is 4111 1111 1111 1111",
    )
    assert envelope.push_preview is None
    assert "push_preview" not in json.loads(envelope.as_json())

    from tao_bot.token_client import TaoBotTokenClient

    client = TaoBotTokenClient("https://tao.example", "token")
    bodies: list[dict[str, Any]] = []

    async def request(method: str, path: str, *, body: bytes = b"", **_: Any) -> dict[str, Any]:
        bodies.append(json.loads(body))
        return {}

    with mock.patch.object(client, "_request", request):
        asyncio.run(client.send("person", b"hi", push_preview="hi"))
        asyncio.run(client.broadcast(b"hi", push_preview="hi"))
    assert all("push_preview" not in body for body in bodies)
