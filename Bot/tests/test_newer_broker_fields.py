"""What a broker with muted chats, video calls and push tags adds to its answers and frames
(docs/protocol.md "Muted chats", "Video", "Push tags") passes a bot by: it mutes nothing, has no
camera and registers for no pushes."""

from __future__ import annotations

import asyncio
import json
import logging
from typing import Any
from unittest.mock import patch

import pytest

from tao_bot import Bot, Chat
from tao_bot.calls import (
    CallInfo,
    LiveKitJoin,
    SignedCallTransport,
    TokenCallTransport,
    call_infos,
    new_call_key,
)
from tao_bot.client import TaoBotClient, message_envelope_from_payload
from tao_bot.crypto import AccountKeys
from tao_bot.group_chats import GroupsRevision
from tao_bot.protocol import MessageEnvelope
from tao_bot.testing import BotTester
from tao_bot.token_client import TaoBotTokenClient

LIVEKIT = {
    "url": "wss://media.example",
    "room": "call-call-1",
    "identity": "bot:device",
    "token": "jwt",
    "expires_at": 1,
}
MUTES_FRAMES = [
    {"type": "mutes", "revision": 7},
    # Nothing in the frame is looked at, whatever a later broker puts there.
    {"type": "mutes", "revision": "7", "mutes": [{"chat_id": None}]},
    {"type": "mutes"},
]


def call_object(**changes: Any) -> dict[str, Any]:
    return {
        "call_id": "call-1",
        "media": "audio",
        "state": "ringing",
        "caller_account_id": "person",
        "caller_device_id": "phone",
        "callee_account_id": "bot",
        "created_at_ms": 1,
        "revision": 3,
        **changes,
    }


def envelope() -> MessageEnvelope:
    keys = AccountKeys.generate()
    return keys.message_envelope(
        sender_device_id="phone",
        recipient_account_id="bot",
        recipient_encryption_public_key=keys.encryption_public_key,
        plaintext=b"hello",
    )


class FakeSocket:
    def __init__(self, frames: list[str]) -> None:
        self.frames = frames

    async def __aenter__(self) -> FakeSocket:
        return self

    async def __aexit__(self, *_: Any) -> None:
        return None

    async def __aiter__(self) -> Any:
        for frame in self.frames:
            yield frame


def read_live(frames: list[Any]) -> tuple[list[Any], list[str]]:
    client = TaoBotClient("https://tao.example", AccountKeys.generate(), "bot-device")
    urls: list[str] = []

    def connect(url: str, **_: Any) -> FakeSocket:
        urls.append(url)
        return FakeSocket([json.dumps(frame) for frame in frames])

    async def collect() -> list[Any]:
        return [item async for item in client.live_deliveries(calls=True, groups=True)]

    with patch("tao_bot.client.websockets.connect", connect):
        return asyncio.run(collect()), urls


def test_a_mutes_frame_is_skipped_and_never_asked_for() -> None:
    message = json.loads(envelope().as_json())
    items, urls = read_live([*MUTES_FRAMES, message, *MUTES_FRAMES, {"type": "groups", "revision": 2}])
    assert [type(item) for item in items] == [MessageEnvelope, GroupsRevision]
    assert urls == ["wss://tao.example/v1/live/bot-device?calls=1&groups=1"]


def test_the_video_flags_of_a_call_change_nothing() -> None:
    plain = CallInfo.from_payload(call_object())
    assert plain is not None
    flagged = call_object(caller_video=True, callee_video=True)
    assert CallInfo.from_payload(flagged) == plain
    assert CallInfo.from_payload(call_object(caller_video="yes", callee_video=None)) == plain
    assert call_infos({"calls": [flagged]}) == [plain]
    items, _ = read_live([{"type": "call", "call": flagged}])
    assert items == [plain]


class Answers:
    """The broker's side of a call route: records the bodies, answers with the video fields."""

    def __init__(self) -> None:
        self.bodies: list[Any] = []

    async def __call__(self, *args: Any, body: bytes = b"", **_: Any) -> dict[str, Any]:
        self.bodies.append(json.loads(body) if body else {})
        return {
            "call": call_object(caller_video=True, callee_video=True),
            "livekit": dict(LIVEKIT),
            "camera_granted": False,
            "key": new_call_key(),
            "encryption_public_key": AccountKeys.generate().encryption_public_key,
        }


@pytest.mark.parametrize("mode", ["signed", "token"])
def test_a_bot_places_and_answers_calls_without_offering_a_camera(mode: str) -> None:
    answers = Answers()
    transport: SignedCallTransport | TokenCallTransport
    if mode == "signed":
        keys = AccountKeys.generate()
        client = TaoBotClient("https://tao.example", keys, "bot-device")
        transport = SignedCallTransport(client, keys)
    else:
        client = TaoBotTokenClient("https://tao.example", "secret")  # type: ignore[assignment]
        transport = TokenCallTransport(client, "bot", "bot-device")  # type: ignore[arg-type]
    client._request = answers  # type: ignore[method-assign]

    async def exercise() -> None:
        for info, join, _ in (await transport.start("person"), await transport.answer("call-1")):
            assert info == CallInfo.from_payload(call_object())
            assert join == LiveKitJoin.from_payload(LIVEKIT)

    asyncio.run(exercise())
    sent = [body for body in answers.bodies if body]
    assert [body["media"] for body in sent] == ["audio"]
    assert all("video" not in body for body in answers.bodies)


def test_a_push_tag_beside_an_envelope_is_ignored() -> None:
    sealed = envelope()
    payload = {**json.loads(sealed.as_json()), "push_tag": "Zk3v0bqYp1w"}
    assert message_envelope_from_payload(payload) == sealed


def test_an_inbox_with_a_mutes_revision_is_read_as_before(caplog: pytest.LogCaptureFixture) -> None:
    bot = Bot(label="Echo")

    @bot.message
    def echo(chat: Chat) -> str:
        return chat.text

    async def exercise() -> None:
        async with BotTester(bot) as tester:
            read = tester.app.client.inbox

            async def inbox() -> dict[str, Any]:
                return {**await read(), "mutes_revision": 7, "push_tag": "Zk3v0bqYp1w"}

            with patch.object(tester.app.client, "inbox", inbox):
                with caplog.at_level(logging.INFO, logger="tao_bot"):
                    assert await tester.app.inbox_envelopes() == []
            assert (await tester.person("Alice").say("hello")).texts == ["hello"]

    asyncio.run(exercise())
    assert "mutes" not in caplog.text
