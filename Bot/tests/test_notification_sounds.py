"""A bot's notification sound (docs/protocol.md "Notification sounds")."""

from __future__ import annotations

import asyncio
import json
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock

from tao_bot import (
    BOT_NOTIFICATION_SOUNDS,
    DEFAULT_BOT_SOUND,
    NOTIFICATION_SOUNDS,
    Bot,
    TaoBotClient,
    TaoBotTokenClient,
    is_bot_sound,
)
from tao_bot.crypto import AccountKeys

CATALOG = Path(__file__).resolve().parents[2] / "docs" / "notification-sounds.json"


class CatalogTests(unittest.TestCase):
    @unittest.skipUnless(CATALOG.exists(), "a vendored copy has no docs/")
    def test_the_copy_is_the_catalog(self) -> None:
        catalog = json.loads(CATALOG.read_text())
        self.assertEqual(
            [(s["id"], s["for"], s["name"], s["notes"]) for s in catalog["sounds"]],
            [(s.id, s.for_, s.name, s.notes) for s in NOTIFICATION_SOUNDS],
        )
        self.assertEqual(catalog["bot_default"], DEFAULT_BOT_SOUND)

    def test_people_sounds_are_not_for_bots(self) -> None:
        self.assertIn("rise", BOT_NOTIFICATION_SOUNDS)
        self.assertFalse(is_bot_sound("family"))
        self.assertFalse(is_bot_sound("friends"))
        self.assertFalse(is_bot_sound("nope"))
        with self.assertRaises(ValueError):
            Bot(notification_sound="family")


class ProfileTests(unittest.TestCase):
    def test_the_profile_carries_the_sound_only_when_given(self) -> None:
        class Client(TaoBotClient):
            async def _request(self, *, method: str, path: str, body: bytes, signed: bool, query: str = "") -> dict[str, Any]:
                self.seen = json.loads(body)
                return {}

        client = Client("http://127.0.0.1:1", AccountKeys.generate(), "d")
        asyncio.run(client.update_account_profile("Wika", None, notification_sound="ladder"))
        self.assertEqual(client.seen["notification_sound"], "ladder")
        asyncio.run(client.update_account_profile("Wika", None))
        self.assertNotIn("notification_sound", client.seen)
        token = TaoBotTokenClient("https://tao.example", "token")
        token._request = AsyncMock(return_value={})  # type: ignore[method-assign]
        asyncio.run(token.update_profile("Wika", None, notification_sound=""))
        self.assertEqual(json.loads(token._request.await_args.kwargs["body"])["notification_sound"], "")

    def test_a_running_bot_tells_the_broker_at_once(self) -> None:
        bot = Bot(label="Wika", notification_sound="run")
        self.assertEqual(bot.notification_sound, "run")
        asyncio.run(bot.set_notification_sound("swing"))  # not started: only remembered
        self.assertEqual(bot.notification_sound, "swing")
        client = TaoBotClient("http://127.0.0.1:1", AccountKeys.generate(), "d")
        client.update_account_profile = AsyncMock(return_value={})  # type: ignore[method-assign]
        bot.client = client
        asyncio.run(bot.set_notification_sound(""))
        client.update_account_profile.assert_awaited_once_with("Wika", None, notification_sound="")
        with self.assertRaises(ValueError):
            asyncio.run(bot.set_notification_sound("friends"))


if __name__ == "__main__":
    unittest.main()
