from __future__ import annotations

import unittest
from dataclasses import replace
import json
from tao_bot.app import reaction_plaintext, edit_plaintext, read_plaintext

from tao_bot.crypto import AccountKeys
from tao_bot.protocol import canonical_message, timestamp_ms
from tao_bot.client import message_envelope_from_payload


class AccountKeysTests(unittest.TestCase):
    def test_mixed_epoch_history_normalizes_without_changing_signed_values(self) -> None:
        sender, recipient = AccountKeys.generate(), AccountKeys.generate()
        original = sender.message_envelope(sender_device_id="device", recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key, plaintext=b"time")
        self.assertGreater(original.sent_at, 100_000_000_000)
        messages = []
        for time in (1_782_730_113_123, 1_782_730_113):
            envelope = replace(original, sent_at=time)
            envelope = replace(envelope, envelope_signature=sender.sign(canonical_message(envelope).encode()))
            decoded = message_envelope_from_payload(json.loads(envelope.as_json()))
            self.assertEqual(decoded.sent_at, time)
            self.assertTrue(sender.verify_own_signature(canonical_message(decoded).encode(), decoded.envelope_signature))
            messages.append(decoded)
        self.assertEqual([m.sent_at_ms for m in sorted(messages, key=lambda m: m.sent_at_ms)], [1_782_730_113_000, 1_782_730_113_123])
        self.assertEqual(timestamp_ms(100_000_000_000), 100_000_000_000)

    def test_reaction_edit_and_receipt_times_use_milliseconds(self) -> None:
        for payload, key in ((reaction_plaintext("id", "👍"), "reacted_at"),
                             (edit_plaintext("id", "new"), "edited_at"),
                             (read_plaintext(["id"]), "read_at")):
            self.assertGreater(json.loads(payload)[key], 100_000_000_000)
        self.assertEqual(json.loads(edit_plaintext("id", "new", edited_at=1_782_730_113))["edited_at"], 1_782_730_113_000)
        self.assertEqual(json.loads(read_plaintext(["id"], read_at=1_782_730_113))["read_at"], 1_782_730_113_000)

    def test_registration_signature_uses_canonical_key_bundle(self) -> None:
        keys = AccountKeys.generate()
        registration = keys.registration("Bot")

        self.assertEqual(keys.account_id, registration and keys.account_id)
        self.assertTrue(
            keys.verify_own_signature(
                (
                    "tao-silence:key-bundle:v1\n"
                    f"signing-public-key:{registration.signing_public_key}\n"
                    f"encryption-public-key:{registration.encryption_public_key}\n"
                    "display-name:Bot"
                ).encode("utf-8"),
                registration.key_bundle_signature,
            )
        )

    def test_transfer_export_import_keeps_account_identity(self) -> None:
        keys = AccountKeys.generate()
        exported = keys.export_for_transfer(
            device_id="bot-device", label="Bot Device", server_url="https://chat.example.org"
        )

        self.assertTrue(
            exported.qr_payload.startswith("taos://transfer-account?payload=")
        )

        # Round-trips from the full URL and from the bare base64url body alike (no passphrase).
        body = exported.qr_payload.split("payload=", 1)[1]
        for payload in (exported.qr_payload, body):
            imported = AccountKeys.import_transfer_payload(payload)
            self.assertEqual(keys.account_id, imported.account_id)
            self.assertEqual(keys.signing_public_key, imported.signing_public_key)
            self.assertEqual(keys.encryption_public_key, imported.encryption_public_key)

    def test_a_transfer_payload_moves_the_account_for_ten_minutes_only(self) -> None:
        keys = AccountKeys.generate()
        made = 1_800_000_000
        payload = keys.export_for_transfer(
            device_id="bot-device", label="Bot", server_url="https://chat.example.org", created_at=made
        ).qr_payload
        self.assertEqual(AccountKeys.import_transfer_payload(payload, now=made + 600 + 120).account_id, keys.account_id)
        self.assertEqual(AccountKeys.import_transfer_payload(payload, now=made - 120).account_id, keys.account_id)
        for now in (made + 600 + 121, made - 121):
            with self.assertRaisesRegex(ValueError, "expired"):
                AccountKeys.import_transfer_payload(payload, now=now)

    def test_message_envelope_encrypts_and_signs_payload(self) -> None:
        sender = AccountKeys.generate()
        recipient = AccountKeys.generate()

        envelope = sender.message_envelope(
            sender_device_id="sender-device",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=b"hello tao",
        )

        self.assertTrue(
            sender.verify_own_signature(
                canonical_message(envelope.unsigned_copy()).encode("utf-8"),
                envelope.envelope_signature,
            )
        )
        plaintext = recipient.decrypt_from_payload(
            envelope
        )
        self.assertEqual(plaintext, b"hello tao")


if __name__ == "__main__":
    unittest.main()
