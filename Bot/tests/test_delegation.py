from __future__ import annotations

import asyncio
import io
import json
import unittest
import urllib.error
import uuid
from typing import Any
from unittest.mock import patch

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives.asymmetric import ed25519

import tao_bot.client as client_module
from tao_bot import (
    AccountKeys,
    Attachment,
    DelegationRequired,
    TaoBotClient,
    TaoBotRequestError,
    delegated_sync_plaintext,
)
from tao_bot.protocol import b64decode, canonical_message


class DelegatedSyncPlaintextTests(unittest.TestCase):
    def test_payload_targets_the_bot_chat_and_mints_a_client_id(self) -> None:
        payload = json.loads(
            delegated_sync_plaintext(
                "what is the weather?",
                chat_account_id="bot-account",
                thread_root_id="root-1",
                origin={"surface": "browser", "label": "Chrome · macOS"},
            )
        )

        self.assertEqual(payload["kind"], "tao-silence-message")
        self.assertEqual(payload["text"], "what is the weather?")
        self.assertEqual(payload["sync_recipient_account_id"], "bot-account")
        self.assertEqual(payload["thread_root_id"], "root-1")
        self.assertEqual(
            payload["origin"], {"surface": "browser", "label": "Chrome · macOS"}
        )
        self.assertEqual(str(uuid.UUID(payload["client_message_id"])), payload["client_message_id"])
        # It is the person's own outgoing message: never quiet, never streaming.
        self.assertNotIn("quiet", payload)
        self.assertNotIn("streaming", payload)

    def test_payload_keeps_given_client_id_and_attachments(self) -> None:
        payload = json.loads(
            delegated_sync_plaintext(
                "",
                chat_account_id="bot-account",
                client_message_id="cid-1",
                attachments=[
                    Attachment(
                        kind="image",
                        filename="shot.png",
                        mime_type="image/png",
                        data=b"png",
                    )
                ],
            )
        )

        self.assertEqual(payload["client_message_id"], "cid-1")
        self.assertEqual(payload["attachments"][0]["filename"], "shot.png")
        self.assertNotIn("origin", payload)
        self.assertIsNone(payload["thread_root_id"])


class DelegatedSyncEnvelopeTests(unittest.TestCase):
    def test_envelope_is_the_persons_self_sync_signed_by_the_bot(self) -> None:
        bot = AccountKeys.generate()
        person = AccountKeys.generate()
        plaintext = delegated_sync_plaintext("hi", chat_account_id=bot.account_id)

        envelope = bot.delegated_sync_envelope(
            sender_device_id="bot-device",
            account_id=person.account_id,
            account_encryption_public_key=person.encryption_public_key,
            plaintext=plaintext,
        )

        self.assertEqual(envelope.sender_account_id, person.account_id)
        self.assertEqual(envelope.recipient_account_id, person.account_id)
        self.assertEqual(envelope.sender_device_id, "bot-device")
        self.assertEqual(envelope.push_behavior, "suppress")
        self.assertIsNone(envelope.push_preview)
        self.assertEqual(json.loads(envelope.as_json())["push_behavior"], "suppress")

        # The broker verifies the signature with the delegate's (bot's) public key only.
        canonical = canonical_message(envelope).encode("utf-8")
        signature = b64decode(envelope.envelope_signature)
        ed25519.Ed25519PublicKey.from_public_bytes(
            b64decode(bot.signing_public_key)
        ).verify(signature, canonical)
        with self.assertRaises(InvalidSignature):
            ed25519.Ed25519PublicKey.from_public_bytes(
                b64decode(person.signing_public_key)
            ).verify(signature, canonical)

        encrypted = envelope
        self.assertEqual(person.decrypt_from_payload(encrypted), plaintext)
        with self.assertRaises(InvalidTag):
            bot.decrypt_from_payload(encrypted)

    def test_message_envelope_is_unchanged(self) -> None:
        sender = AccountKeys.generate()
        recipient = AccountKeys.generate()

        envelope = sender.message_envelope(
            sender_device_id="sender-device",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=b"hello",
        )

        self.assertEqual(envelope.sender_account_id, sender.account_id)
        self.assertIsNone(envelope.push_behavior)
        self.assertTrue(
            sender.verify_own_signature(
                canonical_message(envelope).encode("utf-8"), envelope.envelope_signature
            )
        )


class RecordingClient(TaoBotClient):
    def __init__(self) -> None:
        super().__init__("http://127.0.0.1:1033", AccountKeys.generate(), "bot-device")
        self.calls: list[tuple[str, str, dict[str, Any] | None, bool]] = []

    async def _request(
        self,
        *,
        method: str,
        path: str,
        body: bytes,
        signed: bool,
        query: str = "",
    ) -> dict[str, Any]:
        self.calls.append((method, path, json.loads(body) if body else None, signed))
        return {"message_id": "accepted"}


def http_error(status: int, body: bytes) -> urllib.error.HTTPError:
    return urllib.error.HTTPError(
        "http://127.0.0.1:1033/v1/delegated-messages",
        status,
        "error",
        {},  # type: ignore[arg-type]
        io.BytesIO(body),
    )


class SendDelegatedMessageTests(unittest.TestCase):
    def envelope(self, client: TaoBotClient) -> Any:
        person = AccountKeys.generate()
        return client.keys.delegated_sync_envelope(
            sender_device_id=client.device_id,
            account_id=person.account_id,
            account_encryption_public_key=person.encryption_public_key,
            plaintext=delegated_sync_plaintext("hi", chat_account_id=client.keys.account_id),
        )

    def test_posts_the_envelope_as_a_signed_request(self) -> None:
        client = RecordingClient()
        envelope = self.envelope(client)

        result = asyncio.run(client.send_delegated_message(envelope))

        self.assertEqual(result, {"message_id": "accepted"})
        self.assertEqual(
            client.calls,
            [("POST", "/v1/delegated-messages", json.loads(envelope.as_json()), True)],
        )

    def send_failing_with(self, status: int, body: bytes) -> None:
        client = TaoBotClient("http://127.0.0.1:1033", AccountKeys.generate(), "bot-device")
        envelope = self.envelope(client)

        def fake_urlopen(request: Any, timeout: float = 0) -> Any:
            self.assertEqual(request.full_url, "http://127.0.0.1:1033/v1/delegated-messages")
            self.assertEqual(request.get_header("X-tao-device-id"), "bot-device")
            raise http_error(status, body)

        with patch.object(client_module.urllib.request, "build_opener") as opener:
            opener.return_value.open.side_effect = fake_urlopen
            asyncio.run(client.send_delegated_message(envelope))

    def test_403_delegation_required_raises_delegation_required(self) -> None:
        # The broker's exact body.
        with self.assertRaises(DelegationRequired) as raised:
            self.send_failing_with(403, b'{"error":"delegation required"}')

        self.assertEqual(raised.exception.status, 403)
        self.assertEqual(raised.exception.payload, {"error": "delegation required"})
        # Callers that only catch RuntimeError keep working.
        self.assertIsInstance(raised.exception, RuntimeError)

    def test_delegation_required_tolerates_the_code_spelling(self) -> None:
        for body in [b'{"error":"delegation_required"}', b'{"code":"delegation_required"}']:
            with self.subTest(body=body), self.assertRaises(DelegationRequired):
                self.send_failing_with(403, body)

    def test_other_errors_keep_the_generic_error(self) -> None:
        for status, body in [
            # Granted, but the bot's subscription with the account is no longer accepted.
            (403, b'{"error":"accepted subscription required"}'),
            (403, b'{"error":"forbidden"}'),
            (401, b'{"error":"invalid signature"}'),
            (400, b'{"error":"invalid_input"}'),
            (404, b"not found"),
        ]:
            with self.subTest(status=status):
                with self.assertRaises(TaoBotRequestError) as raised:
                    self.send_failing_with(status, body)
                self.assertNotIsInstance(raised.exception, DelegationRequired)
                self.assertEqual(raised.exception.status, status)
                self.assertIn(f"request failed with HTTP {status}", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
