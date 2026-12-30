from __future__ import annotations

import asyncio
import hashlib
import json
import unittest
from dataclasses import replace

from cryptography.exceptions import InvalidTag
from tao_bot import Bot, FileBlob, TaoBotTokenClient, decrypt_file, encrypt_file
from tao_bot.app import TaoBotTokenApp, attachment_payload
from tao_bot.client import MAX_ERROR_BODY_BYTES, TaoBotRequestError
from tao_bot.protocol import b64decode
from tao_bot.token_client import MAX_FILE_RECEIPT_BYTES
from test_client_transport import OfflineHTTPHandler, offline_transport
from test_token_client import payload_update


class RecordingTokenFiles(TaoBotTokenClient):
    def __init__(self, capable=True):
        super().__init__("https://broker.invalid", "private-bearer")
        self.calls = []
        self.capable = capable
        self.ciphertext = b""
        self.bad_digest = False

    async def _request(self, method, path, *, body=b"", **options):
        self.calls.append((method, path, json.loads(body) if body else None, options))
        if path == "/v1/server-info":
            return {"capabilities": ["encrypted-files"] if self.capable else []}
        if path == "/v1/bot-api/files":
            self.ciphertext = b64decode(json.loads(body)["ciphertext"])
            return {
                "file_id": "a" * 32,
                "sha256": "0" * 64
                if self.bad_digest
                else hashlib.sha256(self.ciphertext).hexdigest(),
                "size_bytes": len(self.ciphertext),
                "created_at": 1788517898667,
            }
        return {}


class TokenFilesTests(unittest.TestCase):
    def test_publish_wire_fresh_crypto_zero_inline_and_bad_receipt(self):
        async def exercise():
            client = RecordingTokenFiles()
            first = await client.publish_attachment(
                "alice",
                b"private bytes",
                filename="secret.pdf",
                mime_type="application/pdf",
                document_type="com.adobe.pdf",
            )
            wire = client.calls[1]
            self.assertEqual(wire[:2], ("POST", "/v1/bot-api/files"))
            self.assertEqual(set(wire[2]), {"recipient_account_id", "ciphertext"})
            self.assertEqual(wire[3], {"max_bytes": MAX_FILE_RECEIPT_BYTES})
            self.assertNotIn("secret.pdf", json.dumps(wire[2]))
            self.assertNotIn(first.blob.key_b64, json.dumps(wire[2]))
            self.assertIsNone(first.data)
            self.assertEqual(attachment_payload(first)["data"], "")
            self.assertEqual(
                decrypt_file(client.ciphertext, first.blob), b"private bytes"
            )
            first_ciphertext = client.ciphertext
            second = await client.upload_encrypted_file("alice", b"private bytes")
            self.assertNotEqual(second.key_b64, first.blob.key_b64)
            self.assertNotEqual(client.ciphertext, first_ciphertext)
            empty = await client.upload_encrypted_file("bot-self", b"")
            self.assertEqual(empty.size_bytes, 0)
            self.assertEqual(len(client.ciphertext), 28)
            self.assertEqual(decrypt_file(client.ciphertext, empty), b"")
            legacy = RecordingTokenFiles(capable=False)
            inline = await legacy.publish_attachment(
                "alice",
                b"legacy",
                filename="old.bin",
                mime_type="application/octet-stream",
            )
            self.assertIsNone(inline.blob)
            self.assertEqual(inline.data, b"legacy")
            self.assertEqual(len(legacy.calls), 1)
            client.bad_digest = True
            with self.assertRaises(ValueError):
                await client.upload_encrypted_file("alice", b"private bytes")

        asyncio.run(exercise())

    def test_token_app_receives_lazy_descriptor_and_fetches_only_explicitly(self):
        client = TaoBotTokenClient("https://broker.invalid", "private-bearer")
        ciphertext, key = encrypt_file(b"document")
        blob = FileBlob("a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), 8)
        bot = Bot(label="Files")
        seen = []

        @bot.message
        def handle(chat):
            seen.extend(chat.attachments)

        app = TaoBotTokenApp(
            client=client, account_id="bot", write_cursor=lambda cursor: None
        )
        payload = {
            "version": "v1",
            "kind": "tao-silence-message",
            "text": "caption",
            "attachments": [
                {
                    "kind": "file",
                    "filename": "secret.bin",
                    "mime_type": "application/octet-stream",
                    "data": "",
                    "blob": blob.as_payload(),
                }
            ],
        }
        handler = OfflineHTTPHandler(200, None, b'{"acked_message_ids":["m-1"]}')
        with offline_transport(handler):
            asyncio.run(
                app.process_update(payload_update(payload), bot._handle_message)
            )
        self.assertEqual(len(handler.requests), 1)
        self.assertEqual(
            handler.requests[0].full_url,
            "https://broker.invalid/v1/bot-api/updates/ack",
        )
        self.assertIsNone(seen[0].data)
        self.assertEqual(seen[0].blob, blob)
        response = OfflineHTTPHandler(200, None, ciphertext)
        with offline_transport(response):
            data = asyncio.run(client.download_encrypted_file(seen[0].blob))
        self.assertEqual(data, b"document")
        self.assertEqual(
            response.requests[0].full_url,
            "https://broker.invalid/v1/bot-api/files/" + "a" * 32,
        )
        self.assertEqual(
            response.requests[0].get_header("Authorization"), "Bearer private-bearer"
        )
        self.assertFalse(
            any(
                name.lower().startswith("x-tao-")
                for name, _ in response.requests[0].header_items()
            )
        )
        self.assertEqual(response.body.read_sizes, [len(ciphertext) + 1])

    def test_bearer_requests_reject_all_redirects_without_second_request(self):
        client = TaoBotTokenClient("https://broker.invalid", "private-bearer")
        ciphertext, key = encrypt_file(b"content")
        blob = FileBlob("a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), 7)
        operations = {
            "GET file": lambda: client.download_encrypted_file(blob),
            "POST file": lambda: client.upload_encrypted_file("alice", b"content"),
            "GET token API": client.whoami,
        }
        for status in (301, 302, 303, 307, 308):
            for target in (
                "https://third-party.invalid/file",
                "http://third-party.invalid/file",
                "http://broker.invalid/file",
                "/same-origin",
            ):
                for name, operation in operations.items():
                    with self.subTest(status=status, target=target, operation=name):
                        handler = OfflineHTTPHandler(status, target, b"denied")
                        with (
                            offline_transport(handler),
                            self.assertRaises(TaoBotRequestError) as raised,
                        ):
                            asyncio.run(operation())
                        self.assertEqual(raised.exception.status, status)
                        self.assertEqual(len(handler.requests), 1)
                        self.assertEqual(
                            handler.requests[0].get_header("Authorization"),
                            "Bearer private-bearer",
                        )
                        self.assertTrue(handler.body.closed)
                        self.assertEqual(
                            handler.body.read_sizes, [MAX_ERROR_BODY_BYTES + 1]
                        )

    def test_receipts_errors_and_binary_downloads_are_bounded_and_validated(self):
        client = TaoBotTokenClient("https://broker.invalid", "private-bearer")
        receipt = OfflineHTTPHandler(200, None, b"x" * (MAX_FILE_RECEIPT_BYTES + 100))
        with offline_transport(receipt), self.assertRaises(ValueError):
            asyncio.run(client.upload_encrypted_file("alice", b"content"))
        self.assertEqual(receipt.body.read_sizes, [MAX_FILE_RECEIPT_BYTES + 1])
        self.assertTrue(receipt.body.closed)
        ciphertext, key = encrypt_file(b"content")
        blob = FileBlob("a" * 32, key, hashlib.sha256(ciphertext).hexdigest(), 7)
        for raw in (ciphertext + b"extra", b"x" * len(ciphertext)):
            with self.subTest(raw=raw):
                response = OfflineHTTPHandler(200, None, raw)
                with offline_transport(response), self.assertRaises(ValueError):
                    asyncio.run(client.download_encrypted_file(blob))
                self.assertEqual(response.body.read_sizes, [len(ciphertext) + 1])
                self.assertTrue(response.body.closed)
        tampered = ciphertext[:-1] + bytes([ciphertext[-1] ^ 1])
        forged = replace(blob, sha256=hashlib.sha256(tampered).hexdigest())
        response = OfflineHTTPHandler(200, None, tampered)
        with offline_transport(response), self.assertRaises(InvalidTag):
            asyncio.run(client.download_encrypted_file(forged))
        for operation in (
            lambda: client.whoami(),
            lambda: client.download_encrypted_file(blob),
            lambda: client.upload_encrypted_file("alice", b"content"),
        ):
            error = OfflineHTTPHandler(500, None, b"x" * (MAX_ERROR_BODY_BYTES + 100))
            with (
                offline_transport(error),
                self.assertRaises(TaoBotRequestError) as raised,
            ):
                asyncio.run(operation())
            self.assertEqual(
                raised.exception.payload,
                {"error": "HTTP error response body too large"},
            )
            self.assertEqual(error.body.read_sizes, [MAX_ERROR_BODY_BYTES + 1])
            self.assertTrue(error.body.closed)

    def test_long_poll_preserves_timeout(self):
        response = OfflineHTTPHandler(200, None, b'{"updates":[]}')
        client = TaoBotTokenClient("https://broker.invalid", "private-bearer")
        with offline_transport(response):
            self.assertEqual(asyncio.run(client.poll(wait=25)), {"updates": []})
        self.assertEqual(response.requests[0].timeout, 35)


if __name__ == "__main__":
    unittest.main()
