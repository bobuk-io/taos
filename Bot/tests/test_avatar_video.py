from __future__ import annotations

import asyncio
import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from tao_bot import AccountKeys, Bot
from tao_bot.app import (
    avatar_video_metadata,
    profile_file,
    profile_fingerprint,
    profile_plaintext,
    read_state,
    sync_avatar_video,
    write_state,
)

MP4 = b"\x00\x00\x00\x18ftypisom" + b"\x00" * 100


class FakeClient:
    def __init__(self, *, fail: bool = False) -> None:
        self.calls: list[tuple[str, Any]] = []
        self.fail = fail

    async def set_avatar_video(self, data: bytes) -> dict[str, Any]:
        self.calls.append(("set", data))
        if self.fail:
            raise RuntimeError("request failed with HTTP 404")
        return {}

    async def delete_avatar_video(self) -> dict[str, Any]:
        self.calls.append(("delete", None))
        return {}


class AvatarVideoTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.video = Path(self.directory.name) / "avatar.mp4"
        self.video.write_bytes(MP4)
        self.sha = hashlib.sha256(MP4).hexdigest()

    def tearDown(self) -> None:
        self.directory.cleanup()

    def test_only_an_mp4_within_the_limit_is_a_video_avatar(self) -> None:
        self.assertEqual(
            avatar_video_metadata(str(self.video)),
            {"mime_type": "video/mp4", "sha256": self.sha, "size_bytes": len(MP4)},
        )
        not_mp4 = Path(self.directory.name) / "avatar.webm"
        not_mp4.write_bytes(b"\x1a\x45\xdf\xa3" + b"\x00" * 100)
        self.assertIsNone(avatar_video_metadata(str(not_mp4)))
        self.assertIsNone(avatar_video_metadata(str(Path(self.directory.name) / "missing.mp4")))
        self.assertIsNone(avatar_video_metadata(None))

    def test_the_iam_names_the_video_without_its_bytes(self) -> None:
        payload = json.loads(profile_plaintext("Wika", None, str(self.video)))
        self.assertEqual(payload["avatar_video"]["sha256"], self.sha)
        self.assertNotIn("data", payload["avatar_video"])
        self.assertNotIn("avatar_video", json.loads(profile_plaintext("Wika", None)))

    def test_the_fingerprint_moves_only_when_there_is_a_video(self) -> None:
        self.assertEqual(profile_fingerprint("Wika", None), profile_fingerprint("Wika", None, None))
        self.assertNotEqual(profile_fingerprint("Wika", None), profile_fingerprint("Wika", None, str(self.video)))

    def test_the_video_is_uploaded_only_when_the_broker_holds_another(self) -> None:
        client = FakeClient()
        asyncio.run(sync_avatar_video(client, str(self.video), {}))  # type: ignore[arg-type]
        asyncio.run(sync_avatar_video(client, str(self.video), {"avatar_video": {"sha256": self.sha}}))  # type: ignore[arg-type]
        asyncio.run(sync_avatar_video(client, str(self.video), {"avatar_video": {"sha256": "0" * 64}}))  # type: ignore[arg-type]
        self.assertEqual([name for name, _ in client.calls], ["set", "set"])
        self.assertEqual(client.calls[0][1], MP4)

    def test_no_video_removes_the_brokers_and_a_refusal_is_not_fatal(self) -> None:
        client = FakeClient()
        asyncio.run(sync_avatar_video(client, None, {"avatar_video": {"sha256": self.sha}}))  # type: ignore[arg-type]
        asyncio.run(sync_avatar_video(client, None, {}))  # type: ignore[arg-type]
        self.assertEqual(client.calls, [("delete", None)])
        failing = FakeClient(fail=True)
        asyncio.run(sync_avatar_video(failing, str(self.video), {}))  # type: ignore[arg-type]
        self.assertEqual([name for name, _ in failing.calls], ["set"])


class StartupStopped(BaseException):
    """Ends a bot's start-up once its profile is published (not an Exception: nothing retries it)."""


class StartupClient:
    """What a key-file bot's start-up asks the broker, up to its server-info; holds the clip whose
    digest ``held_sha`` names."""

    def __init__(self, base_url: str, keys: AccountKeys, device_id: str, **_: Any) -> None:
        self.keys = keys
        self.calls: list[tuple[str, Any]] = []
        StartupClient.last = self

    held_sha: str | None = None
    last: StartupClient

    async def register_account(self, label: str) -> dict[str, Any]:
        return {}

    async def register_device(self, label: str) -> dict[str, Any]:
        return {}

    async def update_account_profile(
        self,
        label: str,
        avatar: Any,
        *,
        accepts_calls: bool | None = None,
        notification_sound: str | None = None,
    ) -> dict[str, Any]:
        self.calls.append(("profile", avatar))
        account: dict[str, Any] = {"key_bundle": {}}
        if self.held_sha:
            account["avatar_video"] = {"sha256": self.held_sha}
        return account

    async def set_avatar_video(self, data: bytes) -> dict[str, Any]:
        self.calls.append(("set", data))
        return {}

    async def delete_avatar_video(self) -> dict[str, Any]:
        self.calls.append(("delete", None))
        return {}

    # docs/client.md "Device request keys": the start-up reads server-info before it registers (the
    # canon and the device keys), and again after; the second read is where this one stops.
    device_keys_v2 = False
    on_binding_change: Any = None
    server_info_reads = 0

    def restore_binding(self, value: Any) -> None:
        pass

    def binding(self) -> None:
        return None

    async def server_info(self) -> dict[str, Any]:
        self.server_info_reads += 1
        if self.server_info_reads == 1:
            return {"capabilities": []}
        raise StartupStopped


class RemovingTheVideoAvatarTests(unittest.TestCase):
    """docs/python-bot-library.md "Creating A Bot": ``avatar_video_file=""`` means no clip, even
    when the state file remembers one."""

    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.video = Path(self.directory.name) / "avatar.mp4"
        self.video.write_bytes(MP4)
        self.state_file = str(Path(self.directory.name) / "bot.json")
        self.keys = AccountKeys.generate()
        write_state(
            self.state_file, self.keys, "bot-device", "Wika", None, {"alice"},
            avatar_video_file=str(self.video),
        )
        StartupClient.held_sha = hashlib.sha256(MP4).hexdigest()

    def tearDown(self) -> None:
        self.directory.cleanup()

    def start(self, **options: Any) -> StartupClient:
        bot = Bot(state_file=self.state_file, label="Wika", **options)
        bot._parsed_args = True
        with mock.patch("tao_bot.app.TaoBotClient", StartupClient), mock.patch("builtins.print"):
            with self.assertRaises(StartupStopped):
                asyncio.run(bot._run_e2e())
        return StartupClient.last

    def test_an_empty_path_removes_the_clip_the_state_file_remembers(self) -> None:
        client = self.start(avatar_video_file="")
        self.assertIn(("delete", None), client.calls)
        state = read_state(self.state_file)
        self.assertIsNone(state["avatar_video_file"])
        # Contacts are sent the profile again, now without the clip.
        self.assertEqual(state["sent_profile_account_ids"], [])
        self.assertEqual(state["profile_fingerprint"], profile_fingerprint("Wika", None))

        # The next start without the option keeps it removed.
        StartupClient.held_sha = None
        client = self.start()
        self.assertEqual([name for name, _ in client.calls], ["profile"])
        self.assertIsNone(read_state(self.state_file)["avatar_video_file"])

    def test_no_option_keeps_the_clip_the_state_file_remembers(self) -> None:
        client = self.start()
        self.assertEqual([name for name, _ in client.calls], ["profile"])
        state = read_state(self.state_file)
        self.assertEqual(state["avatar_video_file"], str(self.video))
        self.assertEqual(state["sent_profile_account_ids"], ["alice"])

    def test_an_empty_avatar_file_removes_the_still_as_well(self) -> None:
        still = Path(self.directory.name) / "avatar.png"
        still.write_bytes(b"\x89PNG\r\n\x1a\n" + b"\x00" * 16)
        self.assertIsNotNone(self.start(avatar_file=str(still)).calls[0][1])
        self.assertIsNone(self.start(avatar_file="").calls[0][1])
        self.assertIsNone(read_state(self.state_file)["avatar_file"])

    def test_profile_file_reads_given_empty_and_remembered(self) -> None:
        state = {"avatar_video_file": "/var/clip.mp4"}
        self.assertEqual(profile_file("/new.mp4", state, "avatar_video_file"), "/new.mp4")
        self.assertIsNone(profile_file("", state, "avatar_video_file"))
        self.assertEqual(profile_file(None, state, "avatar_video_file"), "/var/clip.mp4")
        self.assertIsNone(profile_file(None, {}, "avatar_video_file"))


if __name__ == "__main__":
    unittest.main()
