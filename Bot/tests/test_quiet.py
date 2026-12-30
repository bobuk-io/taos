from __future__ import annotations

import asyncio
import json
import unittest
from collections.abc import AsyncIterator
from typing import Any

from tao_bot import Attachment, Bot, Chat, StreamingReply, drive_stream
from tao_bot.app import (
    TaoBotApp,
    TaoBotTokenApp,
    message_plaintext,
    message_plaintext_with_attachments,
)
from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import MessageEnvelope, b64encode
from tao_bot.token_client import TaoBotTokenClient

ORIGIN = {"surface": "browser", "label": "Chrome · macOS"}


async def tokens(*pieces: str) -> AsyncIterator[str]:
    for piece in pieces:
        yield piece


async def record_stream(**kwargs: Any) -> list[tuple[dict[str, Any], str, str | None, str | None]]:
    sent: list[tuple[dict[str, Any], str, str | None, str | None]] = []

    async def send(
        plaintext: bytes,
        push_behavior: str,
        push_preview: str | None,
        push_image_url: str | None,
    ) -> None:
        sent.append((json.loads(plaintext), push_behavior, push_preview, push_image_url))

    await drive_stream(send, StreamingReply(chunks=tokens("Hello", ", ", "world")), **kwargs)
    return sent


class QuietPayloadTests(unittest.TestCase):
    def test_default_payload_is_byte_identical(self) -> None:
        self.assertEqual(
            message_plaintext("hi"),
            b'{"attachments":[],"kind":"tao-silence-message","text":"hi",'
            b'"thread_root_id":null,"version":"v1"}',
        )

    def test_quiet_and_origin_are_added_when_given(self) -> None:
        payload = json.loads(message_plaintext("hi", quiet=True, origin=ORIGIN))
        self.assertIs(payload["quiet"], True)
        self.assertEqual(payload["origin"], ORIGIN)

        only_origin = json.loads(message_plaintext("hi", origin={"surface": "web"}))
        self.assertNotIn("quiet", only_origin)
        self.assertEqual(only_origin["origin"], {"surface": "web"})

    def test_structured_mini_app_action_is_validated_and_serialized(self) -> None:
        action = {"type": "mini_app", "title": "Open Pi", "instance_id": "aBC-123_xyz"}
        self.assertEqual(json.loads(message_plaintext("job", mini_app_action=action))["mini_app_action"], action)
        with self.assertRaises(ValueError):
            message_plaintext("job", mini_app_action={"type": "mini_app", "title": "Pi", "instance_id": "bad id"})

    def test_attachment_payload_carries_quiet_and_origin(self) -> None:
        audio = Attachment(kind="audio", filename="a.m4a", mime_type="audio/mp4", data=b"x")
        quiet = json.loads(
            message_plaintext_with_attachments("", (audio,), quiet=True, origin=ORIGIN)
        )
        self.assertIs(quiet["quiet"], True)
        self.assertEqual(quiet["origin"], ORIGIN)

        plain = json.loads(message_plaintext_with_attachments("", (audio,)))
        self.assertNotIn("quiet", plain)
        self.assertNotIn("origin", plain)


class DriveStreamTests(unittest.TestCase):
    def test_default_stream_is_unchanged(self) -> None:
        sent = asyncio.run(record_stream())

        anchor, anchor_push, _, _ = sent[0]
        self.assertNotIn("quiet", anchor)
        self.assertNotIn("origin", anchor)
        self.assertEqual(anchor_push, "suppress")
        self.assertTrue(all(push == "suppress" for _, push, _, _ in sent[1:-1]))
        done, done_push, done_preview, _ = sent[-1]
        self.assertEqual(done["state"], "done")
        self.assertEqual(done_push, "notify")
        self.assertEqual(done_preview, "Hello, world")

    def test_quiet_stream_suppresses_every_phase(self) -> None:
        sent = asyncio.run(record_stream(quiet=True, origin=ORIGIN))

        self.assertGreaterEqual(len(sent), 3)
        anchor = sent[0][0]
        self.assertTrue(anchor["streaming"])
        self.assertIs(anchor["quiet"], True)
        self.assertEqual(anchor["origin"], ORIGIN)
        for payload, push_behavior, push_preview, push_image_url in sent:
            self.assertEqual(push_behavior, "suppress")
            self.assertIsNone(push_preview)
            self.assertIsNone(push_image_url)
        # Deltas and done inherit the flag from the anchor instead of repeating it.
        for payload, _, _, _ in sent[1:]:
            self.assertEqual(payload["kind"], "tao-silence-stream")
            self.assertNotIn("quiet", payload)
        self.assertEqual(sent[-1][0]["text"], "Hello, world")


class E2EFakeClient(TaoBotClient):
    def __init__(self, keys: AccountKeys, peer: AccountKeys) -> None:
        super().__init__("http://127.0.0.1:1033", keys, "bot-device")
        self.peer = peer
        self.sent: list[MessageEnvelope] = []
        self.acked: list[list[str]] = []

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        self.sent.append(envelope)
        return {"message_id": envelope.message_id}

    async def account_public(self, account_id: str) -> dict[str, Any]:
        return {
            "encryption_public_key": self.peer.encryption_public_key,
            "signing_public_key": self.peer.signing_public_key,
        }

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {}


def e2e_app() -> tuple[TaoBotApp, E2EFakeClient, AccountKeys]:
    bot_keys = AccountKeys.generate()
    peer = AccountKeys.generate()
    client = E2EFakeClient(bot_keys, peer)
    app = TaoBotApp(
        client=client,
        keys=bot_keys,
        label="Quiet Bot",
        avatar_file=None,
        # Profile already sent, so only the reply goes out.
        sent_profile_account_ids={peer.account_id},
        write_profile_state=lambda _updated: None,
    )
    return app, client, peer


def decrypt(peer: AccountKeys, envelope: MessageEnvelope) -> dict[str, Any]:
    return json.loads(
        peer.decrypt_from_payload(
            envelope
        )
    )


class E2EAppQuietTests(unittest.TestCase):
    def test_stream_reply_threads_quiet_and_origin(self) -> None:
        app, client, peer = e2e_app()

        asyncio.run(
            app.stream_reply(
                recipient_account_id=peer.account_id,
                recipient_encryption_public_key=peer.encryption_public_key,
                reply=StreamingReply(chunks=tokens("a", "b")),
                quiet=True,
                origin=ORIGIN,
            )
        )

        self.assertEqual({envelope.push_behavior for envelope in client.sent}, {"suppress"})
        anchor = decrypt(peer, client.sent[0])
        self.assertIs(anchor["quiet"], True)
        self.assertEqual(anchor["origin"], ORIGIN)

    def test_quiet_handler_reply_is_suppressed(self) -> None:
        app, client, peer = e2e_app()
        bot = Bot()

        @bot.message
        def handle(chat: Chat) -> bytes:
            return message_plaintext(chat.text, quiet=True, origin=ORIGIN)

        incoming = peer.message_envelope(
            sender_device_id="peer-device",
            recipient_account_id=app.keys.account_id,
            recipient_encryption_public_key=app.keys.encryption_public_key,
            plaintext=message_plaintext("seen in the browser"),
        )

        asyncio.run(app.process_envelope(incoming, bot._handle_message))

        self.assertEqual(len(client.sent), 1)
        self.assertEqual(client.sent[0].push_behavior, "suppress")
        self.assertIsNone(client.sent[0].push_preview)
        self.assertIs(decrypt(peer, client.sent[0])["quiet"], True)
        self.assertEqual(client.acked, [[incoming.message_id]])


class FakeTokenClient(TaoBotTokenClient):
    def __init__(self) -> None:
        super().__init__("http://127.0.0.1:1033", "test-token")
        self.sent: list[dict[str, Any]] = []

    async def send(
        self,
        recipient_account_id: str,
        plaintext: bytes,
        *,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
    ) -> dict[str, Any]:
        self.sent.append(
            {
                "payload": json.loads(plaintext),
                "push_behavior": push_behavior,
                "push_preview": push_preview,
            }
        )
        return {"message_id": "reply"}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        return {}


def token_app(client: FakeTokenClient) -> TaoBotTokenApp:
    return TaoBotTokenApp(client=client, account_id="bot", write_cursor=lambda _c: None)


class TokenAppQuietTests(unittest.TestCase):
    def test_stream_reply_threads_quiet_and_origin(self) -> None:
        client = FakeTokenClient()

        asyncio.run(
            token_app(client).stream_reply(
                "alice", StreamingReply(chunks=tokens("a", "b")), quiet=True, origin=ORIGIN
            )
        )

        self.assertEqual({sent["push_behavior"] for sent in client.sent}, {"suppress"})
        self.assertTrue(all(sent["push_preview"] is None for sent in client.sent))
        self.assertIs(client.sent[0]["payload"]["quiet"], True)
        self.assertEqual(client.sent[0]["payload"]["origin"], ORIGIN)

    def test_quiet_handler_reply_is_suppressed(self) -> None:
        bot = Bot()

        @bot.message
        def handle(chat: Chat) -> bytes:
            return message_plaintext(chat.text, quiet=True)

        client = FakeTokenClient()
        update = {
            "message_id": "m-1",
            "sender_account_id": "alice",
            "plaintext_b64": b64encode(message_plaintext("hello")),
        }
        asyncio.run(token_app(client).process_update(update, bot._handle_message))

        self.assertEqual(len(client.sent), 1)
        self.assertEqual(client.sent[0]["push_behavior"], "suppress")
        self.assertIsNone(client.sent[0]["push_preview"])

    def test_normal_handler_reply_still_notifies(self) -> None:
        bot = Bot()

        @bot.message
        def handle(chat: Chat) -> str:
            return chat.text

        client = FakeTokenClient()
        update = {
            "message_id": "m-1",
            "sender_account_id": "alice",
            "plaintext_b64": b64encode(message_plaintext("hello")),
        }
        asyncio.run(token_app(client).process_update(update, bot._handle_message))

        self.assertIsNone(client.sent[0]["push_behavior"])
        self.assertEqual(client.sent[0]["push_preview"], "hello")


if __name__ == "__main__":
    unittest.main()
