from __future__ import annotations

import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from unittest.mock import patch

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from tao_bot import FileBlob, decrypt_file, encrypt_file
from tao_bot.app import (
    Attachment,
    attachment_payload,
    decode_plaintext,
    message_plaintext_with_attachments,
)
from tao_bot.client import message_envelope_from_payload
from tao_bot.protocol import b64decode
from test_client import RecordingClient


class FileClient(RecordingClient):
    def __init__(self, capability=True):
        super().__init__()
        self.capability = capability
        self.uploaded = b""
        self.bad_digest = False

    async def _request(self, **kwargs):
        await super()._request(**kwargs)
        if kwargs["path"] == "/v1/server-info":
            return {"capabilities": ["encrypted-files"] if self.capability else []}
        if kwargs["path"] == "/v1/files":
            self.uploaded = b64decode(json.loads(kwargs["body"])["ciphertext"])
            return {
                "file_id": "a" * 32,
                "sha256": "0" * 64
                if self.bad_digest
                else hashlib.sha256(self.uploaded).hexdigest(),
                "size_bytes": len(self.uploaded),
                "created_at": 1_788_517_898_667,
            }
        return {}


class SavedFilesTests(unittest.TestCase):
    def test_aes256_combined_randomness_digest_tag_and_size(self):
        plaintext = b"private binary contents"
        ciphertext, key = encrypt_file(plaintext)
        other, other_key = encrypt_file(plaintext)
        self.assertNotEqual(ciphertext, other)
        self.assertNotEqual(key, other_key)
        self.assertEqual(len(b64decode(key)), 32)
        self.assertEqual(len(ciphertext), len(plaintext) + 28)
        # Direct AES-GCM oracle uses CryptoKit's 12-byte nonce + ciphertext/tag layout.
        self.assertEqual(
            AESGCM(b64decode(key)).decrypt(ciphertext[:12], ciphertext[12:], None),
            plaintext,
        )
        blob = FileBlob(
            "a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), len(plaintext)
        )
        self.assertEqual(decrypt_file(ciphertext, blob), plaintext)
        with self.assertRaises(ValueError):
            decrypt_file(ciphertext[:-1], blob)
        tampered = ciphertext[:-1] + bytes([ciphertext[-1] ^ 1])
        with self.assertRaises(ValueError):
            decrypt_file(tampered, blob)
        with self.assertRaises(InvalidTag):
            decrypt_file(
                tampered, replace(blob, sha256=hashlib.sha256(tampered).hexdigest())
            )
        with self.assertRaises(ValueError):
            decrypt_file(ciphertext, replace(blob, size_bytes=len(plaintext) + 1))
        for file_id in ("../secret", "A" * 32, "a" * 31):
            with self.assertRaises(ValueError):
                replace(blob, file_id=file_id)
        empty_ciphertext, empty_key = encrypt_file(b"")
        self.assertEqual(len(empty_ciphertext), 28)
        empty_blob = FileBlob(
            "b" * 32, empty_key, hashlib.sha256(empty_ciphertext).hexdigest(), 0
        )
        self.assertEqual(decrypt_file(empty_ciphertext, empty_blob), b"")

    def test_publish_wire_lazy_parse_explicit_download_and_inline_fallback(self):
        async def run():
            client = FileClient()
            attachment = await client.publish_attachment(
                "recipient",
                b"secret document",
                filename="private.pdf",
                mime_type="application/pdf",
                document_type="pdf",
            )
            self.assertIsNone(attachment.data)
            payload = attachment_payload(attachment)
            self.assertEqual(payload["data"], "")
            self.assertEqual(
                set(payload["blob"]), {"file_id", "key_b64", "sha256", "size_bytes"}
            )
            self.assertEqual(payload["blob"]["size_bytes"], 15)
            upload = client.calls[1]
            self.assertEqual(upload[:2], ("POST", "/v1/files"))
            self.assertTrue(upload[3])
            self.assertEqual(set(upload[2]), {"recipient_account_id", "ciphertext"})
            self.assertNotIn("private.pdf", json.dumps(upload[2]))
            self.assertNotIn(attachment.blob.key_b64, json.dumps(upload[2]))
            plaintext = message_plaintext_with_attachments("caption", (attachment,))
            with patch(
                "tao_bot.client._blocking_request_bytes", return_value=client.uploaded
            ) as fetch:
                decoded = decode_plaintext(plaintext)
                self.assertEqual(decoded.attachments[0].blob, attachment.blob)
                fetch.assert_not_called()  # History decode/indexing never fetches blob bytes.
                self.assertEqual(
                    await client.download_encrypted_file(attachment.blob),
                    b"secret document",
                )
                args = fetch.call_args.args
                self.assertEqual(args[1:3], ("GET", b""))
                self.assertEqual(args[3]["x-tao-account-id"], client.keys.account_id)
                self.assertEqual(
                    args[4], 44
                )  # max expected ciphertext bytes + one overflow byte
            legacy = FileClient(capability=False)
            inline = await legacy.publish_attachment(
                "recipient",
                b"legacy",
                filename="old.bin",
                mime_type="application/octet-stream",
            )
            self.assertIsNone(inline.blob)
            self.assertEqual(inline.data, b"legacy")
            self.assertEqual(len(legacy.calls), 1)
            self.assertEqual(
                decode_plaintext(message_plaintext_with_attachments("", (inline,)))
                .attachments[0]
                .data,
                b"legacy",
            )
            empty_blob = await client.upload_encrypted_file(client.keys.account_id, b"")
            self.assertEqual(empty_blob.size_bytes, 0)
            self.assertEqual(decrypt_file(client.uploaded, empty_blob), b"")
            client.bad_digest = True
            with self.assertRaises(ValueError):
                await client.upload_encrypted_file("recipient", b"contents")

        asyncio.run(run())

    def test_saved_single_signed_envelope_own_route_ms_and_encrypted_sync_recipient(
        self,
    ):
        async def run():
            client = FileClient()
            await client.save_message(
                "Saved secret",
                attachments=(
                    Attachment(
                        "file", "test.bin", "application/octet-stream", data=b"inline"
                    ),
                ),
            )
            self.assertEqual(len(client.calls), 1)
            method, path, payload, signed = client.calls[0]
            self.assertEqual(
                (method, path, signed), ("POST", "/v1/saved-messages", True)
            )
            self.assertEqual(payload["sender_account_id"], client.keys.account_id)
            self.assertEqual(payload["recipient_account_id"], client.keys.account_id)
            self.assertEqual(payload["sender_device_id"], client.device_id)
            self.assertGreater(payload["sent_at"], 100_000_000_000)
            self.assertNotIn("Saved secret", json.dumps(payload))
            plaintext = client.keys.decrypt_from_payload(
                message_envelope_from_payload(payload)
            )
            self.assertEqual(
                json.loads(plaintext)["sync_recipient_account_id"],
                client.keys.account_id,
            )
            self.assertEqual(json.loads(plaintext)["text"], "Saved secret")
            envelope = message_envelope_from_payload(payload)
            with self.assertRaises(ValueError):
                await client.send_saved_message(
                    replace(envelope, recipient_account_id="not-own")
                )

        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
