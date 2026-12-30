from __future__ import annotations

import asyncio
import json
import unittest
from typing import Any

from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys


class RecordingClient(TaoBotClient):
    def __init__(self) -> None:
        super().__init__(
            base_url="http://127.0.0.1:1033",
            keys=AccountKeys.generate(),
            device_id="demo-device",
        )
        self.calls: list[tuple[str, str, dict[str, Any] | None, bool]] = []
        self.headers: list[dict[str, str] | None] = []

    async def _request(
        self,
        *,
        method: str,
        path: str,
        body: bytes,
        signed: bool,
        query: str = "",
        headers: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        payload = json.loads(body) if body else None
        self.calls.append((method, path, payload, signed))
        self.headers.append(headers)
        return {}


class TaoBotClientTests(unittest.TestCase):
    def test_register_identity_publishes_server_profile_after_device_registration(
        self,
    ) -> None:
        async def run() -> None:
            client = RecordingClient()
            avatar = {
                "kind": "image",
                "filename": "avatar.png",
                "mime_type": "image/png",
                "data": "YXZhdGFy",
            }

            await client.register_identity("Demo", "Demo Device", avatar)

            self.assertEqual(
                [(method, path, signed) for method, path, _, signed in client.calls],
                [
                    ("POST", "/v1/accounts", False),
                    ("POST", "/v1/devices", True),
                    ("PUT", "/v1/accounts/me/profile", True),
                ],
            )
            profile_payload = client.calls[2][2]
            self.assertEqual(
                profile_payload, {"display_name": "Demo", "avatar": avatar, "kind": "bot"}
            )

        asyncio.run(run())

    def test_chat_metadata_helpers_call_expected_routes(self) -> None:
        async def run() -> None:
            client = RecordingClient()
            envelope = client.keys.message_envelope(
                sender_device_id=client.device_id,
                recipient_account_id="alice",
                recipient_encryption_public_key=client.keys.encryption_public_key,
                plaintext=b"banner",
            )

            await client.chat_pins("bot")
            await client.pin_message(
                "bot", client_message_id="client-1", transport_message_id="transport-1"
            )
            await client.unpin_message("bot", "pin-1")
            await client.set_bot_chat_banner("alice", envelope)

            self.assertEqual(
                [(method, path, signed) for method, path, _, signed in client.calls],
                [
                    ("GET", "/v1/chats/bot/pins", True),
                    ("POST", "/v1/chats/bot/pins", True),
                    ("DELETE", "/v1/chats/bot/pins/pin-1", True),
                    ("PUT", "/v1/bot/chats/alice/banner", True),
                ],
            )
            self.assertEqual(
                client.calls[1][2],
                {
                    "message_ref": {
                        "client_message_id": "client-1",
                        "transport_message_id": "transport-1",
                    }
                },
            )
    
        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
