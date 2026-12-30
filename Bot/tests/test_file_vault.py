import asyncio
import hashlib
import json
import unittest
from unittest.mock import AsyncMock, patch

from tao_bot import Bot, FileBlob, FileGrant, encrypt_file
from tao_bot.app import TaoBotTokenApp
from tao_bot.protocol import b64encode
from test_app import raw_message
from test_client import RecordingClient
from test_quiet import e2e_app, FakeTokenClient


def grant_payload():
    ciphertext, key = encrypt_file(b"secret file")
    blob = FileBlob("a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), 11)
    return {
        "version": "v1",
        "kind": "tao-silence-file-grant",
        "quiet": True,
        "attachment": {
            "kind": "file",
            "filename": "secret.bin",
            "mime_type": "application/octet-stream",
            "data": "",
            "blob": blob.as_payload(),
        },
        "source": "saved",
        "source_message_id": "saved-client-id",
        "saved_at": 1792562866670,
    }


class FileVaultTests(unittest.TestCase):
    def test_lazy_grants_parse_and_dispatch_all_binary_kinds(self):
        async def run():
            bot = Bot()
            generic = []
            seen = []
            bot.message(lambda chat: generic.append(chat))

            @bot.file_grant
            async def handler(chat, grant):
                seen.append((chat, grant))

            for kind in ("image", "audio", "video", "file"):
                payload = grant_payload()
                payload["attachment"]["kind"] = kind
                message = raw_message(json.dumps(payload).encode())
                with patch(
                    "tao_bot.client._blocking_request_bytes",
                    side_effect=AssertionError("no implicit fetch"),
                ):
                    self.assertIsNone(await bot._handle_message(message))
                grant = seen[-1][1]
                self.assertIsInstance(grant, FileGrant)
                self.assertEqual(grant.sender_account_id, message.sender_account_id)
                self.assertEqual(grant.attachment.kind, kind)
                self.assertIsNone(grant.attachment.data)
                self.assertEqual(
                    (grant.source, grant.source_message_id, grant.saved_at_ms),
                    ("saved", "saved-client-id", 1792562866670),
                )
            self.assertEqual(generic, [])
            bot._file_grant_handler = None
            self.assertIsNone(await bot._handle_message(message))
            self.assertEqual(generic, [])

        asyncio.run(run())

    def test_malformed_grants_log_drop_and_never_fall_through(self):
        async def run():
            bot = Bot()
            bot.message(lambda chat: self.fail("grant reached message handler"))
            bot.file_grant(lambda chat, grant: self.fail("malformed grant dispatched"))
            mutations = [
                ("version", "v2"),
                ("quiet", False),
                ("source", "chat"),
                ("source_message_id", ""),
                ("saved_at", True),
                ("saved_at", "1"),
                ("attachment", None),
                ("attachment", {}),
            ]
            bad = []
            for field, value in mutations:
                payload = grant_payload()
                payload[field] = value
                payload["text"] = "must not become a message"
                bad.append(payload)
            for field, value in [
                ("kind", "text"),
                ("blob", {}),
                ("blob", {"file_id": []}),
                ("data", "inline"),
            ]:
                payload = grant_payload()
                payload["attachment"][field] = value
                bad.append(payload)
            for field, value in [
                ("key_b64", "bad"),
                ("size_bytes", True),
                ("file_id", "../bad"),
                ("sha256", "bad"),
            ]:
                payload = grant_payload()
                payload["attachment"]["blob"][field] = value
                bad.append(payload)
            for payload in bad:
                with self.assertLogs("tao_bot.app", level="WARNING"):
                    self.assertIsNone(
                        await bot._handle_message(
                            raw_message(json.dumps(payload).encode())
                        )
                    )

        asyncio.run(run())

    def test_grants_ack_normally_without_reverse_profile_in_e2e_and_token(self):
        async def run():
            bot = Bot()
            seen = []
            bot.file_grant(lambda chat, grant: seen.append(grant))
            bot.message(lambda chat: self.fail("grant reached message handler"))
            app, client, peer = e2e_app()
            app.sent_profile_account_ids.clear()  # No prior chat: never attempt a profile reply.
            for payload in (
                grant_payload(),
                {"kind": "tao-silence-file-grant", "version": "v1"},
            ):
                incoming = peer.message_envelope(
                    sender_device_id="peer",
                    recipient_account_id=app.keys.account_id,
                    recipient_encryption_public_key=app.keys.encryption_public_key,
                    plaintext=json.dumps(payload).encode(),
                    push_behavior="suppress",
                )
                await app.process_envelope(incoming, bot._handle_message)
                self.assertEqual(client.acked[-1], [incoming.message_id])
            self.assertEqual(client.sent, [])
            self.assertEqual(len(seen), 1)
            token = FakeTokenClient()
            token.ack = AsyncMock(return_value={})
            token_app = TaoBotTokenApp(
                client=token, account_id="vault", write_cursor=lambda cursor: None
            )
            for index, payload in enumerate(
                (grant_payload(), {"kind": "tao-silence-file-grant"})
            ):
                await token_app.process_update(
                    {
                        "message_id": f"grant-{index}",
                        "sender_account_id": "alice",
                        "plaintext_b64": b64encode(json.dumps(payload).encode()),
                    },
                    bot._handle_message,
                )
                token.ack.assert_awaited_with([f"grant-{index}"])
            self.assertEqual(token.sent, [])
            self.assertEqual(len(seen), 2)

        asyncio.run(run())

    def test_account_client_helpers_wire_and_strict_bool(self):
        async def run():
            client = RecordingClient()
            await client.get_file_vault()
            await client.set_file_vault(True)
            await client.add_file_reader("a" * 32, "vault")
            self.assertEqual(
                client.calls,
                [
                    ("GET", "/v1/accounts/me/file-vault", None, True),
                    ("PUT", "/v1/accounts/me/file-vault", {"enabled": True}, True),
                    (
                        "POST",
                        "/v1/files/" + "a" * 32 + "/readers",
                        {"account_id": "vault"},
                        True,
                    ),
                ],
            )
            with self.assertRaises(TypeError):
                await client.set_file_vault(1)

        asyncio.run(run())
