from __future__ import annotations

import asyncio
import json
import unittest
from collections.abc import AsyncIterator
from typing import Any

from tao_bot import Bot, Chat, StreamingReply
from tao_bot.app import (
    TaoBotApp,
    TaoBotMessage,
    edit_plaintext,
    message_plaintext,
    reaction_plaintext,
    read_plaintext,
    stream_delta_plaintext,
    stream_done_plaintext,
)
from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import MessageEnvelope


class FakeClient(TaoBotClient):
    def __init__(self, keys: AccountKeys, device_id: str) -> None:
        super().__init__("http://127.0.0.1:1033", keys, device_id)
        self.sent: list[MessageEnvelope] = []

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        self.sent.append(envelope)
        return {"message_id": envelope.message_id, "delivered_device_ids": []}


def build_app(bot_keys: AccountKeys, client: FakeClient) -> TaoBotApp:
    return TaoBotApp(
        client=client,
        keys=bot_keys,
        label="Streaming Bot",
        avatar_file=None,
        sent_profile_account_ids=set(),
        write_profile_state=lambda _updated: None,
    )


def decode_sent(
    recipient_keys: AccountKeys, client: FakeClient
) -> list[dict[str, Any]]:
    payloads = []
    for envelope in client.sent:
        plaintext = recipient_keys.decrypt_from_payload(
            envelope
        )
        payloads.append(json.loads(plaintext))
    return payloads


class StreamingPayloadTests(unittest.TestCase):
    def test_stream_and_control_payload_shapes(self) -> None:
        delta = json.loads(
            stream_delta_plaintext("cid-1", "hello", thread_root_id="root")
        )
        self.assertEqual(delta["kind"], "tao-silence-stream")
        self.assertEqual(delta["state"], "append")
        self.assertEqual(delta["target_client_message_id"], "cid-1")
        self.assertEqual(delta["delta"], "hello")
        self.assertEqual(delta["thread_root_id"], "root")
        self.assertNotIn("seq", delta)
        numbered = json.loads(stream_delta_plaintext("cid-1", "hello", seq=3))
        self.assertEqual(numbered["seq"], 3)

        done = json.loads(stream_done_plaintext("cid-1", "hello world"))
        self.assertEqual(done["state"], "done")
        self.assertEqual(done["text"], "hello world")

        reaction = json.loads(reaction_plaintext("cid-1", "👍"))
        self.assertEqual(reaction["kind"], "tao-silence-reaction")
        self.assertEqual(reaction["emoji"], "👍")
        self.assertEqual(reaction["action"], "add")

        removal = json.loads(reaction_plaintext("cid-1", "👍", action="remove"))
        self.assertEqual(removal["action"], "remove")

        edit = json.loads(edit_plaintext("cid-1", "fixed text"))
        self.assertEqual(edit["kind"], "tao-silence-edit")
        self.assertEqual(edit["text"], "fixed text")
        self.assertIn("edited_at", edit)

        receipt = json.loads(read_plaintext(["cid-1", "cid-2"]))
        self.assertEqual(receipt["kind"], "tao-silence-read")
        self.assertEqual(receipt["client_message_ids"], ["cid-1", "cid-2"])

    def test_streaming_message_carries_client_id_and_flag(self) -> None:
        payload = json.loads(
            message_plaintext("", client_message_id="cid-1", streaming=True)
        )
        self.assertEqual(payload["client_message_id"], "cid-1")
        self.assertTrue(payload["streaming"])

        plain = json.loads(message_plaintext("hi"))
        self.assertNotIn("client_message_id", plain)
        self.assertNotIn("streaming", plain)

    def test_default_envelope_omits_push_behavior(self) -> None:
        envelope = MessageEnvelope(
            message_id="message-1",
            sender_account_id="alice",
            sender_device_id="alice-device",
            recipient_account_id="bob",
            sent_at=1,
            nonce="nonce",
            ciphertext="ciphertext",
            envelope_signature="signature",
        )

        payload = json.loads(envelope.as_json())

        self.assertNotIn("push_behavior", payload)
        self.assertNotIn("push_preview", payload)


class StreamingHandlerTests(unittest.TestCase):
    def test_async_generator_handler_becomes_streaming_reply(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            async def stream(chat: Chat) -> AsyncIterator[str]:
                for piece in ["a", "b", "c"]:
                    await asyncio.sleep(0)
                    yield piece

            reply = await bot._handle_message(_message_with_text("go"))
            self.assertIsInstance(reply, StreamingReply)
            if not isinstance(reply, StreamingReply):
                raise AssertionError(
                    f"expected streaming reply, got {type(reply).__name__}"
                )
            collected = [chunk async for chunk in reply.chunks]
            self.assertEqual(collected, ["a", "b", "c"])

        asyncio.run(run())

    def test_chat_stream_wraps_iterator(self) -> None:
        async def run() -> None:
            bot = Bot()

            async def tokens() -> AsyncIterator[str]:
                yield "x"
                yield "y"

            @bot.message
            def stream(chat: Chat) -> StreamingReply:
                return chat.stream(tokens())

            reply = await bot._handle_message(
                _message_with_text("go", thread_root_id="root-1")
            )
            self.assertIsInstance(reply, StreamingReply)
            if not isinstance(reply, StreamingReply):
                raise AssertionError(
                    f"expected streaming reply, got {type(reply).__name__}"
                )
            self.assertEqual(reply.thread_root_id, "root-1")

        asyncio.run(run())

    def test_stream_reply_emits_anchor_deltas_and_done(self) -> None:
        async def run() -> None:
            bot_keys = AccountKeys.generate()
            recipient_keys = AccountKeys.generate()
            client = FakeClient(bot_keys, "bot-device")
            app = build_app(bot_keys, client)

            async def tokens() -> AsyncIterator[str]:
                for piece in ["Hello", ", ", "world", "!"]:
                    yield piece

            await app.stream_reply(
                recipient_account_id="recipient",
                recipient_encryption_public_key=recipient_keys.encryption_public_key,
                reply=StreamingReply(chunks=tokens()),
            )

            payloads = decode_sent(recipient_keys, client)
            self.assertGreaterEqual(len(payloads), 3)

            anchor = payloads[0]
            self.assertEqual(anchor["kind"], "tao-silence-message")
            self.assertEqual(anchor["text"], "")
            self.assertTrue(anchor["streaming"])
            client_message_id = anchor["client_message_id"]
            self.assertEqual(client.sent[0].push_behavior, "suppress")

            done = payloads[-1]
            self.assertEqual(done["kind"], "tao-silence-stream")
            self.assertEqual(done["state"], "done")
            self.assertEqual(done["target_client_message_id"], client_message_id)
            self.assertEqual(done["text"], "Hello, world!")
            self.assertEqual(client.sent[-1].push_behavior, "notify")
            # docs/protocol.md "Messages": push_preview is retired; no text goes with a push.
            self.assertIsNone(client.sent[-1].push_preview)

            deltas = payloads[1:-1]
            self.assertTrue(deltas)
            for envelope, delta in zip(client.sent[1:-1], deltas):
                self.assertEqual(envelope.push_behavior, "suppress")
                self.assertEqual(delta["kind"], "tao-silence-stream")
                self.assertEqual(delta["state"], "append")
                self.assertEqual(delta["target_client_message_id"], client_message_id)
            self.assertEqual(
                "".join(delta["delta"] for delta in deltas), "Hello, world!"
            )
            # docs/protocol.md "Reactions, Edits, Read Receipts, and Streaming": the deltas are
            # numbered from 1, so a receiver drops a replayed one and waits for a missing one.
            self.assertEqual([delta["seq"] for delta in deltas], list(range(1, len(deltas) + 1)))
            self.assertNotIn("seq", done)

        asyncio.run(run())

    def test_stream_reply_uses_the_chosen_client_id(self) -> None:
        async def run() -> None:
            bot_keys = AccountKeys.generate()
            recipient_keys = AccountKeys.generate()
            client = FakeClient(bot_keys, "bot-device")
            app = build_app(bot_keys, client)

            async def tokens() -> AsyncIterator[str]:
                yield "Hi"

            await app.stream_reply(
                recipient_account_id="recipient",
                recipient_encryption_public_key=recipient_keys.encryption_public_key,
                reply=StreamingReply(chunks=tokens(), client_message_id="cid-chosen"),
            )

            payloads = decode_sent(recipient_keys, client)
            self.assertEqual(payloads[0]["client_message_id"], "cid-chosen")
            for payload in payloads[1:]:
                self.assertEqual(payload["target_client_message_id"], "cid-chosen")

        asyncio.run(run())


def _message_with_text(text: str, *, thread_root_id: str | None = None) -> TaoBotMessage:
    return TaoBotMessage(
        envelope=MessageEnvelope(
            message_id="message-1",
            sender_account_id="alice",
            sender_device_id="alice-device",
            recipient_account_id="bot",
            sent_at=1,
            nonce="nonce",
            ciphertext="ciphertext",
            envelope_signature="signature",
        ),
        plaintext=message_plaintext(text, thread_root_id=thread_root_id),
        sender_encryption_public_key="sender-key",
    )


if __name__ == "__main__":
    unittest.main()
