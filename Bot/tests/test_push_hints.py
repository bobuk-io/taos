"""Push hints (docs/python-bot-library.md "Pushes"): ``bot.send`` / ``chat.send`` take
``push_behavior``, and what is not a message — a reaction, an edit, a read receipt, a deletion —
goes unannounced unless the sender says otherwise (docs/protocol.md "Messages", ``push_behavior``)."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from typing import Any

import pytest

from tao_bot import (
    Bot,
    Chat,
    default_push_behavior,
    delete_plaintext,
    edit_plaintext,
    reaction_plaintext,
    read_plaintext,
)
from tao_bot.app import (
    TaoBotTokenApp,
    message_plaintext,
    profile_plaintext,
    stream_delta_plaintext,
    stream_done_plaintext,
)
from tao_bot.protocol import b64encode
from tao_bot.testing import BotTester


def run(coroutine: Any) -> Any:
    return asyncio.run(coroutine)


async def words(*pieces: str) -> AsyncIterator[str]:
    for piece in pieces:
        yield piece


# ---- the default, by kind ----


def test_only_a_message_notifies_by_default() -> None:
    silent = [
        reaction_plaintext("m-1", "👍"),
        edit_plaintext("m-1", "fixed"),
        read_plaintext(["m-1"]),
        delete_plaintext(["m-1"]),
        profile_plaintext("Bot", None),
        json.dumps({"kind": "tao-silence-file-grant", "file_id": "f"}).encode(),
        stream_delta_plaintext("m-1", "more"),
        message_plaintext("", client_message_id="m-1", streaming=True),
        message_plaintext("seen elsewhere", quiet=True),
    ]
    for plaintext in silent:
        assert default_push_behavior(plaintext) == "suppress", plaintext
    loud = [
        message_plaintext("hello"),
        stream_done_plaintext("m-1", "the whole answer"),
        b"plain text, not JSON",
        json.dumps({"version": "v1", "kind": "tao-silence-secret-request", "prompt": "?"}).encode(),
        json.dumps({"version": "v1", "kind": "tao-silence-from-the-future"}).encode(),
    ]
    for plaintext in loud:
        assert default_push_behavior(plaintext) is None, plaintext


def test_a_reaction_or_read_receipt_returned_by_a_handler_is_not_announced() -> None:
    bot = Bot()

    @bot.message
    async def handle(chat: Chat) -> bytes:
        await chat.send(chat.mark_read())
        await chat.send(edit_plaintext("bot-1", "fixed"))
        return chat.react("👍")

    async def scenario() -> None:
        with BotTester(bot) as tester:
            replies = await tester.person().say("hi")
            assert [(item.kind, item.push_behavior) for item in replies] == [
                ("tao-silence-read", "suppress"),
                ("tao-silence-edit", "suppress"),
                ("tao-silence-reaction", "suppress"),
            ]

    run(scenario())


def test_bot_send_of_a_tombstone_or_reaction_is_not_announced_but_a_message_is() -> None:
    bot = Bot()

    async def scenario() -> None:
        with BotTester(bot) as tester:
            bob = tester.person("Bob")
            await bot.send(bob.account_id, "a message")
            await bot.send(bob.account_id, reaction_plaintext("m-1", "🎉"))
            await bot.send(bob.account_id, delete_plaintext(["m-1"]))
            sent = [item for item in bob.inbox if item.kind != "tao-silence-iam"]
            assert [(item.kind, item.push_behavior) for item in sent] == [
                ("tao-silence-message", None),
                ("tao-silence-reaction", "suppress"),
                ("tao-silence-delete", "suppress"),
            ]
            # The profile that follows the first message is not announced either.
            (profile,) = [item for item in bob.inbox if item.kind == "tao-silence-iam"]
            assert profile.push_behavior == "suppress"

    run(scenario())


# ---- the hint given ----


def test_bot_send_and_chat_send_take_a_push_hint() -> None:
    bot = Bot()

    @bot.message
    async def handle(chat: Chat) -> str:
        await chat.send("still working", push_behavior="suppress")
        await chat.send("loud on purpose", push_behavior="notify")
        return "done"

    async def scenario() -> None:
        with BotTester(bot) as tester:
            alice = tester.person("Alice")
            replies = await alice.say("go")
            assert [(item.text, item.push_behavior) for item in replies.messages] == [
                ("still working", "suppress"),
                ("loud on purpose", "notify"),
                ("done", None),
            ]
            sent = await bot.send(alice.account_id, "a quiet reminder", push_behavior="suppress")
            assert sent is not None and sent.client_message_id
            assert alice.inbox[-1].text == "a quiet reminder"
            assert alice.inbox[-1].push_behavior == "suppress"
            # "notify" on a kind that is silent by default is the sender's call.
            await bot.send(alice.account_id, reaction_plaintext("m-1", "👀"), push_behavior="notify")
            assert alice.inbox[-1].push_behavior == "notify"

    run(scenario())


def test_a_suppressed_stream_does_not_announce_its_end() -> None:
    bot = Bot()

    async def scenario() -> None:
        with BotTester(bot) as tester:
            bob = tester.person("Bob")
            await bot.send(bob.account_id, words("a ", "quiet ", "stream"), push_behavior="suppress")
            stream = [item for item in bob.inbox if item.kind != "tao-silence-iam"]
            assert {item.push_behavior for item in stream} == {"suppress"}
            assert stream[-1].is_message and stream[-1].text == "a quiet stream"
            # Not a quiet message: only unannounced.
            assert "quiet" not in (stream[0].payload or {})
            await bot.send(bob.account_id, words("a ", "loud ", "one"))
            assert bob.inbox[-1].push_behavior == "notify"

    run(scenario())


def test_an_unknown_push_hint_is_refused_before_anything_is_sent() -> None:
    bot = Bot()

    async def scenario() -> None:
        with BotTester(bot) as tester:
            bob = tester.person("Bob")
            with pytest.raises(ValueError, match="push_behavior"):
                await bot.send(bob.account_id, "hi", push_behavior="silent")
            assert bob.inbox == []

    run(scenario())


# ---- token mode ----


class FakeTokenClient:
    def __init__(self) -> None:
        self.sent: list[tuple[str, str | None]] = []

    async def send(self, recipient_account_id: str, plaintext: bytes, **fields: Any) -> dict[str, Any]:
        self.sent.append((json.loads(plaintext)["kind"], fields.get("push_behavior")))
        return {"message_id": f"m-{len(self.sent)}"}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        return {}


def test_a_token_bot_sends_reactions_silently_and_takes_a_push_hint() -> None:
    bot = Bot()

    @bot.message
    async def handle(chat: Chat) -> bytes:
        await chat.send(chat.mark_read())
        await chat.send("working on it", push_behavior="suppress")
        return chat.react("👍")

    client = FakeTokenClient()
    app = TaoBotTokenApp(client=client, account_id="bot", write_cursor=lambda _c: None)  # type: ignore[arg-type]
    update = {
        "message_id": "u-1",
        "sender_account_id": "alice",
        "plaintext_b64": b64encode(message_plaintext("hello")),
    }

    async def scenario() -> None:
        await app.process_update(update, bot._handle_message)
        await app.send_to("alice", "a reminder")
        await app.send_to("alice", "a quiet one", push_behavior="suppress")

    run(scenario())
    assert client.sent == [
        ("tao-silence-read", "suppress"),
        ("tao-silence-message", "suppress"),
        ("tao-silence-reaction", "suppress"),
        ("tao-silence-message", None),
        ("tao-silence-message", "suppress"),
    ]
