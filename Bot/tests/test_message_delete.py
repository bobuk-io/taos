from __future__ import annotations

import argparse
import asyncio
import json
import tempfile
import unittest
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any
from unittest.mock import patch

from tao_bot import Bot, Chat, delete_plaintext
from tao_bot import moderation
from tao_bot.app import (
    StreamingReply,
    TaoBotApp,
    TaoBotMessage,
    TaoBotTokenApp,
    decode_plaintext,
    delegated_sync_plaintext,
    edit_plaintext,
    message_plaintext,
    message_text,
    reaction_plaintext,
    read_plaintext,
    secret_request_plaintext,
    stream_delta_plaintext,
)
from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import (
    DeletionKeys,
    MessageEnvelope,
    b64encode,
    canonical_message,
    delete_messages_payload,
    deletion_keys,
)
from tao_bot.token_client import TaoBotTokenClient


def decrypt(keys: AccountKeys, envelope: MessageEnvelope) -> dict[str, Any]:
    return json.loads(
        keys.decrypt_from_payload(
            envelope
        )
    )


class RecordingClient(TaoBotClient):
    """Records signed requests and envelopes; ``account_public`` answers from ``accounts``."""

    def __init__(self, keys: AccountKeys | None = None) -> None:
        super().__init__("http://127.0.0.1:1033", keys or AccountKeys.generate(), "bot-device")
        self.calls: list[tuple[str, str, dict[str, Any] | None]] = []
        self.sent: list[MessageEnvelope] = []
        self.accounts: dict[str, dict[str, Any]] = {}
        self.acked: list[list[str]] = []

    async def _request(
        self, *, method: str, path: str, body: bytes, signed: bool, query: str = ""
    ) -> dict[str, Any]:
        self.calls.append((method, path, json.loads(body) if body else None))
        if path == "/v1/messages/delete":
            return {"deleted_message_ids": ["t-1"], "deleted_file_ids": [], "refused_client_message_ids": []}
        return {"message_id": "accepted"}

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        self.sent.append(envelope)
        self.calls.append(("POST", "/v1/messages", json.loads(envelope.as_json())))
        return {"message_id": envelope.message_id}

    async def account_public(self, account_id: str) -> dict[str, Any]:
        return self.accounts[account_id]

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {}


def build_app(client: RecordingClient) -> TaoBotApp:
    return TaoBotApp(
        client=client,
        keys=client.keys,
        label="Bot",
        avatar_file=None,
        sent_profile_account_ids=set(),
        write_profile_state=lambda _updated: None,
    )


class DeletionKeyTests(unittest.TestCase):
    def test_keys_come_from_the_plaintext_kind(self) -> None:
        none = DeletionKeys()
        cases = [
            (message_plaintext("hi", client_message_id="cm-1"), DeletionKeys(client_message_id="cm-1")),
            (message_plaintext("hi"), none),
            # A thread reply also names its root, with or without a client id of its own.
            (
                message_plaintext("re", client_message_id="cm-r", thread_root_id="cm-root"),
                DeletionKeys(client_message_id="cm-r", thread_root_id="cm-root"),
            ),
            (message_plaintext("re", thread_root_id="t-root"), DeletionKeys(thread_root_id="t-root")),
            (reaction_plaintext("cm-1", "👍"), DeletionKeys(target_client_message_id="cm-1")),
            (
                reaction_plaintext("cm-1", "👍", thread_root_id="cm-root"),
                DeletionKeys(target_client_message_id="cm-1"),
            ),
            (edit_plaintext("cm-1", "fixed"), DeletionKeys(target_client_message_id="cm-1")),
            (
                stream_delta_plaintext("cm-1", "more", thread_root_id="cm-root"),
                DeletionKeys(target_client_message_id="cm-1"),
            ),
            (delete_plaintext(["cm-1"]), none),
            (read_plaintext(["cm-1"]), none),
            (secret_request_plaintext("PIN?", client_message_id="cm-2"), none),
            (b"legacy text", none),
            # An id the broker would answer with 400 is left out, not sent.
            (message_plaintext("hi", client_message_id="has space"), none),
            (message_plaintext("hi", client_message_id="x" * 129), none),
            (
                message_plaintext("re", client_message_id="cm-r", thread_root_id="bad root"),
                DeletionKeys(client_message_id="cm-r"),
            ),
            (json.dumps({"kind": "tao-silence-message", "client_message_id": "cm-1"}).encode(), none),
        ]
        for plaintext, expected in cases:
            with self.subTest(plaintext=plaintext[:60]):
                self.assertEqual(deletion_keys(plaintext), expected)

    def test_envelope_carries_the_keys_outside_the_signature(self) -> None:
        sender, recipient = AccountKeys.generate(), AccountKeys.generate()

        envelope = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=message_plaintext("hi", client_message_id="cm-1"),
        )
        reaction = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=reaction_plaintext("cm-1", "👍"),
        )
        plain = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=b"hello",
        )

        reply = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=message_plaintext("re", client_message_id="cm-r", thread_root_id="cm-1"),
        )

        wire = json.loads(envelope.as_json())
        self.assertEqual(wire["client_message_id"], "cm-1")
        self.assertNotIn("target_client_message_id", wire)
        self.assertNotIn("thread_root_id", wire)
        self.assertEqual(json.loads(reply.as_json())["thread_root_id"], "cm-1")
        self.assertEqual(reply.unsigned_copy().thread_root_id, "cm-1")
        self.assertEqual(json.loads(reaction.as_json())["target_client_message_id"], "cm-1")
        self.assertNotIn("client_message_id", json.loads(reaction.as_json()))
        self.assertNotIn("client_message_id", json.loads(plain.as_json()))
        self.assertNotIn("target_client_message_id", json.loads(plain.as_json()))
        self.assertNotIn("thread_root_id", json.loads(plain.as_json()))
        self.assertTrue(
            sender.verify_own_signature(
                canonical_message(envelope.unsigned_copy()).encode("utf-8"),
                envelope.envelope_signature,
            )
        )
        self.assertEqual(envelope.unsigned_copy().client_message_id, "cm-1")

    def test_delegated_self_sync_and_saved_messages_carry_the_client_id(self) -> None:
        client = RecordingClient()
        person = AccountKeys.generate()
        delegated = client.keys.delegated_sync_envelope(
            sender_device_id=client.device_id,
            account_id=person.account_id,
            account_encryption_public_key=person.encryption_public_key,
            plaintext=delegated_sync_plaintext(
                "q",
                chat_account_id=client.keys.account_id,
                client_message_id="cm-d",
                thread_root_id="cm-root",
            ),
        )
        self.assertEqual(json.loads(delegated.as_json())["client_message_id"], "cm-d")
        self.assertEqual(json.loads(delegated.as_json())["thread_root_id"], "cm-root")

        asyncio.run(client.save_message("note"))
        method, path, body = client.calls[-1]
        self.assertEqual((method, path), ("POST", "/v1/saved-messages"))
        assert body is not None
        saved = decrypt(client.keys, MessageEnvelope(**body))
        self.assertEqual(body["client_message_id"], saved["client_message_id"])

    def test_streamed_reply_envelopes_carry_their_keys(self) -> None:
        client = RecordingClient()
        peer = AccountKeys.generate()

        async def chunks() -> AsyncIterator[str]:
            for piece in ["Hello ", "world"]:
                yield piece

        asyncio.run(
            build_app(client).stream_reply(
                recipient_account_id=peer.account_id,
                recipient_encryption_public_key=peer.encryption_public_key,
                reply=StreamingReply(chunks=chunks(), thread_root_id="cm-root", client_message_id="cm-s"),
            )
        )

        self.assertGreaterEqual(len(client.sent), 3)
        self.assertEqual(client.sent[0].client_message_id, "cm-s")
        self.assertEqual(client.sent[0].thread_root_id, "cm-root")
        self.assertIsNone(client.sent[0].target_client_message_id)
        for envelope in client.sent[1:]:
            self.assertEqual(envelope.target_client_message_id, "cm-s")
            self.assertIsNone(envelope.client_message_id)
            self.assertIsNone(envelope.thread_root_id)

    def test_handler_replies_in_a_thread_carry_the_root(self) -> None:
        client = RecordingClient()
        peer = AccountKeys.generate()
        client.accounts[peer.account_id] = {
            "encryption_public_key": peer.encryption_public_key,
            "signing_public_key": peer.signing_public_key,
        }
        app = build_app(client)
        app.sent_profile_account_ids.add(peer.account_id)
        bot = Bot()

        @bot.message
        def answer(chat: Chat) -> str:
            return "in the thread"

        incoming = peer.message_envelope(
            sender_device_id="peer-device",
            recipient_account_id=client.keys.account_id,
            recipient_encryption_public_key=client.keys.encryption_public_key,
            plaintext=message_plaintext("q", client_message_id="cm-q", thread_root_id="cm-root"),
        )
        self.assertEqual(incoming.thread_root_id, "cm-root")
        asyncio.run(app.process_envelope(incoming, bot._handle_message))

        (reply,) = client.sent
        self.assertEqual(reply.thread_root_id, "cm-root")
        self.assertEqual(decrypt(peer, reply)["thread_root_id"], "cm-root")

    def test_banner_envelope_carries_no_keys(self) -> None:
        client = RecordingClient()
        peer = AccountKeys.generate()

        asyncio.run(
            build_app(client).set_banner(
                recipient_account_id=peer.account_id,
                recipient_encryption_public_key=peer.encryption_public_key,
                plaintext=message_plaintext("rates", client_message_id="cm-b", thread_root_id="cm-root"),
            )
        )

        method, path, body = client.calls[-1]
        self.assertEqual((method, path), ("PUT", f"/v1/bot/chats/{peer.account_id}/banner"))
        assert body is not None
        self.assertNotIn("client_message_id", body)
        self.assertNotIn("thread_root_id", body)
        self.assertEqual(decrypt(peer, MessageEnvelope(**body))["client_message_id"], "cm-b")

    def test_moderation_tool_sends_keys_on_both_copies(self) -> None:
        sender, recipient = AccountKeys.generate(), AccountKeys.generate()
        posted: list[dict[str, Any]] = []

        def admin_request(
            base_url: str, admin_token: str, method: str, path: str, *, body: bytes = b""
        ) -> dict[str, Any]:
            if method == "GET":
                return {
                    "accounts": [
                        {
                            "account_id": sender.account_id,
                            "encryption_public_key": sender.encryption_public_key,
                            "devices": [{"device_id": "mod", "active": True}],
                        },
                        {
                            "account_id": recipient.account_id,
                            "encryption_public_key": recipient.encryption_public_key,
                            "devices": [],
                        },
                    ]
                }
            posted.append(json.loads(body))
            return {"message_id": "ok"}

        with tempfile.TemporaryDirectory() as directory:
            state_file = Path(directory) / "state.json"
            state_file.write_text(
                json.dumps(
                    {
                        "device_id": "mod",
                        "signing_private_key": sender.signing_private_key_b64,
                        "encryption_private_key": sender.encryption_private_key_b64,
                    }
                )
            )
            args = argparse.Namespace(
                admin_token="admin",
                base_url="http://127.0.0.1:1033",
                state_file=str(state_file),
                transfer_payload=None,
                device_id=None,
                sender_account_id=None,
                recipient_account_id=recipient.account_id,
                text="hello",
                text_file=None,
                push_behavior="notify",
                self_sync=True,
            )
            with patch.object(moderation, "admin_request", admin_request):
                result = moderation.send_message(args)

        self.assertEqual(len(posted), 2)
        for body in posted:
            self.assertEqual(body["client_message_id"], result["client_message_id"])


class DeletePlaintextTests(unittest.TestCase):
    def test_tombstone_shape(self) -> None:
        payload = json.loads(delete_plaintext(["cm-1", "t-2", "cm-1"]))

        self.assertEqual(payload["version"], "v1")
        self.assertEqual(payload["kind"], "tao-silence-delete")
        self.assertEqual(payload["target_client_message_ids"], ["cm-1", "t-2"])
        self.assertIsInstance(payload["deleted_at"], int)
        self.assertGreater(payload["deleted_at"], 100_000_000_000)  # milliseconds
        self.assertNotIn("chat", payload)
        self.assertNotIn("sync_recipient_account_id", payload)

        synced = json.loads(delete_plaintext(["cm-1"], chat="we", sync_recipient_account_id="me"))
        self.assertEqual(synced["chat"], "we")
        self.assertEqual(synced["sync_recipient_account_id"], "me")

    def test_tombstone_names_one_to_500_messages(self) -> None:
        delete_plaintext([f"id-{n}" for n in range(500)])
        with self.assertRaises(ValueError):
            delete_plaintext([])
        with self.assertRaises(ValueError):
            delete_plaintext([f"id-{n}" for n in range(501)])
        with self.assertRaises(TypeError):
            delete_plaintext("cm-1")


class DeleteRouteTests(unittest.TestCase):
    def test_client_posts_the_signed_delete_and_leaves_out_empty_lists(self) -> None:
        client = RecordingClient()

        result = asyncio.run(
            client.delete_messages(peer_account_id="alice", client_message_ids=["cm-1"], file_ids=["f" * 32])
        )
        asyncio.run(client.delete_messages(chat_id="we", message_ids=["t-1"]))

        self.assertEqual(result["deleted_message_ids"], ["t-1"])
        self.assertEqual(
            client.calls,
            [
                ("POST", "/v1/messages/delete", {"peer_account_id": "alice", "client_message_ids": ["cm-1"], "file_ids": ["f" * 32]}),
                ("POST", "/v1/messages/delete", {"chat_id": "we", "message_ids": ["t-1"]}),
            ],
        )

    def test_body_needs_one_chat_and_an_id(self) -> None:
        for kwargs in [
            {"client_message_ids": ["cm-1"]},
            {"peer_account_id": "alice", "chat_id": "we", "client_message_ids": ["cm-1"]},
            {"peer_account_id": "alice"},
            {"peer_account_id": "alice", "message_ids": [f"t-{n}" for n in range(501)]},
        ]:
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                delete_messages_payload(**kwargs)  # type: ignore[arg-type]
        with self.assertRaises(TypeError):
            delete_messages_payload(peer_account_id="alice", client_message_ids="cm-1")

    def test_token_client_posts_the_bot_api_delete(self) -> None:
        calls: list[tuple[str, str, Any]] = []

        class Recording(TaoBotTokenClient):
            async def _request(self, method: str, path: str, *, body: bytes = b"", **_: Any) -> dict[str, Any]:
                calls.append((method, path, json.loads(body)))
                return {"deleted_message_ids": [], "deleted_file_ids": [], "refused_client_message_ids": []}

        client = Recording("http://127.0.0.1:1033", "token")
        result = asyncio.run(client.delete_messages("alice", ["cm-1"], message_ids=["t-1"]))

        self.assertEqual(result["refused_client_message_ids"], [])
        self.assertEqual(
            calls,
            [("POST", "/v1/bot-api/messages/delete", {"peer_account_id": "alice", "client_message_ids": ["cm-1"], "message_ids": ["t-1"]})],
        )

    def test_app_sends_the_tombstone_then_calls_the_route(self) -> None:
        client = RecordingClient()
        peer = AccountKeys.generate()
        client.accounts[peer.account_id] = {
            "encryption_public_key": peer.encryption_public_key,
            "signing_public_key": peer.signing_public_key,
        }

        result = asyncio.run(
            build_app(client).delete_messages(peer.account_id, ["cm-1"], message_ids=["t-2"], file_ids=["f" * 32])
        )

        self.assertEqual(result["deleted_message_ids"], ["t-1"])
        self.assertEqual([path for _, path, _ in client.calls], ["/v1/messages", "/v1/messages/delete"])
        (tombstone,) = client.sent
        self.assertEqual(tombstone.recipient_account_id, peer.account_id)
        self.assertEqual(tombstone.push_behavior, "suppress")
        self.assertIsNone(tombstone.client_message_id)
        self.assertIsNone(tombstone.target_client_message_id)
        payload = decrypt(peer, tombstone)
        self.assertEqual(payload["kind"], "tao-silence-delete")
        self.assertEqual(payload["target_client_message_ids"], ["cm-1", "t-2"])
        self.assertNotIn("sync_recipient_account_id", payload)
        self.assertEqual(
            client.calls[-1][2],
            {"peer_account_id": peer.account_id, "client_message_ids": ["cm-1"], "message_ids": ["t-2"], "file_ids": ["f" * 32]},
        )

    def test_app_deletes_from_saved_messages_with_the_self_sync_copy(self) -> None:
        client = RecordingClient()
        own = client.keys.account_id

        asyncio.run(build_app(client).delete_messages(own, ["cm-1"]))

        (tombstone,) = client.sent
        self.assertEqual(tombstone.recipient_account_id, own)
        self.assertEqual(decrypt(client.keys, tombstone)["sync_recipient_account_id"], own)
        self.assertEqual(client.calls[-1][2], {"peer_account_id": own, "client_message_ids": ["cm-1"]})

    def test_app_deleting_only_files_sends_no_tombstone(self) -> None:
        client = RecordingClient()

        asyncio.run(build_app(client).delete_messages("alice", [], file_ids=["f" * 32]))

        self.assertEqual(client.sent, [])
        self.assertEqual(client.calls, [("POST", "/v1/messages/delete", {"peer_account_id": "alice", "file_ids": ["f" * 32]})])


class IncomingTombstoneTests(unittest.TestCase):
    def test_decode_gives_the_targets_and_no_text(self) -> None:
        decoded = decode_plaintext(delete_plaintext(["cm-1", "t-2"]))

        assert decoded is not None
        self.assertEqual(decoded.deleted, ("cm-1", "t-2"))
        self.assertEqual(decoded.text, "")
        self.assertIsNone(message_text(delete_plaintext(["cm-1"])))
        for malformed in [
            {"version": "v1", "kind": "tao-silence-delete"},
            {"version": "v1", "kind": "tao-silence-delete", "target_client_message_ids": []},
            {"version": "v1", "kind": "tao-silence-delete", "target_client_message_ids": "cm-1"},
            {"version": "v1", "kind": "tao-silence-delete", "target_client_message_ids": [1, ""]},
        ]:
            with self.subTest(payload=malformed):
                self.assertIsNone(decode_plaintext(json.dumps(malformed).encode()))
        self.assertEqual(decode_plaintext(message_plaintext("hi")).deleted, ())  # type: ignore[union-attr]

    def test_deleted_handler_gets_the_targets_and_message_handler_never_does(self) -> None:
        async def run() -> None:
            bot = Bot()
            seen: list[tuple[str, tuple[str, ...]]] = []
            messages: list[str] = []

            @bot.message
            def message(chat: Chat) -> str:
                messages.append(chat.text)
                return "reply"

            self.assertIsNone(await bot._handle_message(tombstone_message(["cm-1"])))

            @bot.deleted
            async def deleted(chat: Chat, target_ids: tuple[str, ...]) -> None:
                self.assertEqual(chat.deleted, target_ids)
                seen.append((chat.account_id, target_ids))

            self.assertIsNone(await bot._handle_message(tombstone_message(["cm-1", "cm-2"])))
            self.assertEqual(seen, [("alice", ("cm-1", "cm-2"))])
            self.assertEqual(messages, [])

        asyncio.run(run())

    def test_token_app_routes_a_tombstone_away_from_the_message_handler(self) -> None:
        class FakeTokenClient(TaoBotTokenClient):
            def __init__(self) -> None:
                super().__init__("http://127.0.0.1:1033", "token")
                self.sent: list[bytes] = []
                self.acked: list[list[str]] = []

            async def send(self, recipient_account_id: str, plaintext: bytes, **_: Any) -> dict[str, Any]:
                self.sent.append(plaintext)
                return {}

            async def ack(self, message_ids: list[str]) -> dict[str, Any]:
                self.acked.append(list(message_ids))
                return {}

        bot = Bot()
        seen: list[tuple[str, ...]] = []

        @bot.message
        def message(chat: Chat) -> str:
            raise AssertionError("a tombstone reached @bot.message")

        @bot.deleted
        def deleted(chat: Chat, target_ids: tuple[str, ...]) -> None:
            seen.append(target_ids)

        client = FakeTokenClient()
        app = TaoBotTokenApp(client=client, account_id="bot", write_cursor=lambda _cursor: None)
        update = {
            "message_id": "m-1",
            "sender_account_id": "alice",
            "sent_at": 1_700_000_000_000,
            "plaintext_b64": b64encode(delete_plaintext(["cm-1"])),
        }
        asyncio.run(app.process_update(update, bot._handle_message))

        self.assertEqual(seen, [("cm-1",)])
        self.assertEqual(client.sent, [])
        self.assertEqual(client.acked, [["m-1"]])

    def test_key_holding_app_routes_a_tombstone_away_from_the_message_handler(self) -> None:
        client = RecordingClient()
        peer = AccountKeys.generate()
        client.accounts[peer.account_id] = {
            "encryption_public_key": peer.encryption_public_key,
            "signing_public_key": peer.signing_public_key,
        }
        app = build_app(client)
        app.sent_profile_account_ids.add(peer.account_id)
        bot = Bot()

        @bot.message
        def message(chat: Chat) -> str:
            raise AssertionError("a tombstone reached @bot.message")

        envelope = peer.message_envelope(
            sender_device_id="peer-device",
            recipient_account_id=client.keys.account_id,
            recipient_encryption_public_key=client.keys.encryption_public_key,
            plaintext=delete_plaintext(["cm-1"]),
            push_behavior="suppress",
        )
        asyncio.run(app.process_envelope(envelope, bot._handle_message))

        self.assertEqual(client.sent, [])
        self.assertEqual(client.acked, [[envelope.message_id]])


def tombstone_message(targets: list[str]) -> TaoBotMessage:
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
        plaintext=delete_plaintext(targets),
        sender_encryption_public_key="sender-key",
    )


if __name__ == "__main__":
    unittest.main()
