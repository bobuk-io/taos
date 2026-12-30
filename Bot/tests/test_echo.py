from __future__ import annotations

import asyncio
import json
import tempfile
import unittest
from pathlib import Path

from tao_bot.app import (
    TaoBotMessage,
    profile_fingerprint,
    profile_plaintext,
    string_set,
)
from tao_bot.echo import bot as echo_bot
from tao_bot.protocol import MessageEnvelope, b64decode


class EchoBotTests(unittest.TestCase):
    def test_profile_plaintext_includes_avatar_payload(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            avatar_path = Path(directory) / "echo.png"
            avatar_path.write_bytes(b"png-bytes")

            payload = json.loads(profile_plaintext("Echo Bot", str(avatar_path)))

        self.assertEqual(payload["version"], "v1")
        self.assertEqual(payload["kind"], "tao-silence-iam")
        self.assertEqual(payload["display_name"], "Echo Bot")
        self.assertEqual(payload["avatar"]["kind"], "image")
        self.assertEqual(payload["avatar"]["filename"], "echo.png")
        self.assertEqual(payload["avatar"]["mime_type"], "image/png")
        self.assertEqual(b64decode(payload["avatar"]["data"]), b"png-bytes")

    def test_string_set_ignores_non_string_values(self) -> None:
        self.assertEqual(string_set(["alice", 1, "", "bob"]), {"alice", "bob"})

    def test_profile_fingerprint_changes_when_avatar_changes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            avatar_path = Path(directory) / "avatar.jpg"
            avatar_path.write_bytes(b"first-avatar")
            first = profile_fingerprint("LLM Bot", str(avatar_path))

            avatar_path.write_bytes(b"second-avatar")
            second = profile_fingerprint("LLM Bot", str(avatar_path))

        self.assertNotEqual(first, second)

    def test_echo_registration_preserves_raw_payload(self) -> None:
        async def run() -> None:
            plaintext = json.dumps(
                {
                    "version": "v1",
                    "kind": "tao-silence-message",
                    "text": "caption",
                    "attachments": [
                        {
                            "kind": "image",
                            "filename": "image.png",
                            "mime_type": "image/png",
                            "data": "aW1hZ2U",
                        },
                    ],
                },
                separators=(",", ":"),
                sort_keys=True,
            ).encode("utf-8")

            reply = await echo_bot._handle_message(raw_message(plaintext))

            self.assertEqual(reply, plaintext)

        asyncio.run(run())

    def test_echo_buttons_handler_preserves_raw_button_payload(self) -> None:
        async def run() -> None:
            plaintext = json.dumps(
                {
                    "version": "v1",
                    "kind": "tao-silence-message",
                    "text": "pressed",
                    "attachments": [],
                    "button": {
                        "title": "Again",
                        "chat_text": "Again",
                        "message_text": "pressed",
                    },
                },
                separators=(",", ":"),
                sort_keys=True,
            ).encode("utf-8")

            reply = await echo_bot._handle_message(raw_message(plaintext))

            self.assertEqual(reply, plaintext)

        asyncio.run(run())


def raw_message(plaintext: bytes) -> TaoBotMessage:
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
        plaintext=plaintext,
        sender_encryption_public_key="sender-key",
    )


if __name__ == "__main__":
    unittest.main()
