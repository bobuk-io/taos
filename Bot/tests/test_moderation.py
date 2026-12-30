from __future__ import annotations

import argparse
import json
import tempfile
import unittest
from pathlib import Path

from tao_bot.crypto import AccountKeys
from tao_bot.moderation import load_keys, message_plaintext


class ModerationToolTests(unittest.TestCase):
    def test_load_keys_from_bot_state_file(self) -> None:
        keys = AccountKeys.generate()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "bot-state.json"
            path.write_text(
                json.dumps(
                    {
                        "account_id": keys.account_id,
                        "device_id": "bot-device",
                        "signing_private_key": keys.signing_private_key_b64,
                        "encryption_private_key": keys.encryption_private_key_b64,
                    }
                ),
                encoding="utf-8",
            )

            loaded, state = load_keys(
                argparse.Namespace(state_file=str(path), transfer_payload=None)
            )

        self.assertEqual(loaded.account_id, keys.account_id)
        self.assertEqual(state["device_id"], "bot-device")

    def test_load_keys_from_transfer_payload_keeps_device_id(self) -> None:
        keys = AccountKeys.generate()
        exported = keys.export_for_transfer(
            device_id="copied-device", label="Copied", server_url="https://chat.example.org"
        )

        loaded, state = load_keys(
            argparse.Namespace(
                state_file=None,
                transfer_payload=exported.qr_payload,
            )
        )

        self.assertEqual(loaded.account_id, keys.account_id)
        self.assertEqual(state["device_id"], "copied-device")

    def test_message_plaintext_uses_documented_payload_shape(self) -> None:
        raw = message_plaintext(
            "hello",
            client_message_id="client-1",
            sync_recipient_account_id="recipient-1",
        )
        payload = json.loads(raw)

        self.assertEqual(
            payload,
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "text": "hello",
                "client_message_id": "client-1",
                "sync_recipient_account_id": "recipient-1",
            },
        )


if __name__ == "__main__":
    unittest.main()
