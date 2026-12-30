"""A key-holding bot in a group on a real broker (docs/group-chats.md §7): the server admin signs a
group with two people and the group bot, a member writes to the bot with a history package, and
the bot — a whole ``Bot`` run as in production — checks the group, answers into it (a copy for
each person, through ``POST /v1/groups/{id}/messages``) and sends a group file both people read.

Needs a build of the broker beside this library (``cd ../Server && cargo build --release``); the
test is skipped without one, and never builds it itself."""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from typing import Any

from tao_bot import Bot, Chat
from tao_bot.app import write_state
from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys
from tao_bot.files import FileBlob
from tao_bot.groups import ChatRevision, GroupDocument, new_group_id, sign_group_document
from tao_bot.protocol import json_bytes

from test_calls_e2e import BROKER_MISSING, broker_command, free_ports, wait_for_port


@unittest.skipIf(broker_command() is None, BROKER_MISSING)
class GroupsEndToEndTests(unittest.TestCase):
    process: subprocess.Popen[bytes] | None
    base_url: str
    admin_keys: AccountKeys
    bot_keys: AccountKeys

    @classmethod
    def setUpClass(cls) -> None:
        cls.workdir = tempfile.TemporaryDirectory(prefix="tao-groups-e2e-")
        workdir = Path(cls.workdir.name)
        cls.admin_keys = AccountKeys.generate()
        cls.bot_keys = AccountKeys.generate()
        environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
        cls.log = (workdir / "broker.log").open("wb")
        cls.process = None
        for attempt in range(3):
            [port] = free_ports(1)
            environment.update(
                TAO_BIND=f"127.0.0.1:{port}",
                TAO_DB=str(workdir / "broker.sqlite3"),
                TAO_FILE_DIRECTORY=str(workdir / "files"),
                TAO_ADMIN_TOKEN="groups-e2e-admin-token-0123456789abcdef",
                TAO_ADMIN_ACCOUNT_ID=cls.admin_keys.account_id,
                TAO_GROUP_BOT_ACCOUNT_ID=cls.bot_keys.account_id,
            )
            command = broker_command()
            assert command is not None
            process = subprocess.Popen(
                command, env=environment, cwd=workdir, stdout=cls.log, stderr=subprocess.STDOUT
            )
            try:
                wait_for_port(port, process, seconds=60)
            except (RuntimeError, TimeoutError):
                process.kill()
                process.wait(5)
                if attempt == 2:
                    cls.tearDownClass()
                    raise
                continue
            cls.process = process
            cls.base_url = f"http://127.0.0.1:{port}"
            break

    @classmethod
    def tearDownClass(cls) -> None:
        if cls.process is not None:
            cls.process.terminate()
            try:
                cls.process.wait(10)
            except subprocess.TimeoutExpired:
                cls.process.kill()
                cls.process.wait(5)
        cls.log.close()
        cls.workdir.cleanup()

    def test_the_bot_answers_a_group_with_copies_and_a_group_file(self) -> None:
        asyncio.run(asyncio.wait_for(self.exercise(), 90))

    async def person(self, keys: AccountKeys, name: str) -> TaoBotClient:
        client = TaoBotClient(
            self.base_url,
            keys,
            f"{name.lower()}-device",
            admin_token="groups-e2e-admin-token-0123456789abcdef",
        )
        await client.register_account(name)
        await client.register_device(f"{name}'s phone")
        return client

    async def exercise(self) -> None:
        workdir = Path(self.workdir.name)
        admin = await self.person(self.admin_keys, "Admin")
        alice = await self.person(AccountKeys.generate(), "Alice")
        bob = await self.person(AccountKeys.generate(), "Bob")

        state_file = workdir / "wika.json"
        write_state(str(state_file), self.bot_keys, "wika-device", "Wika", None, set())
        bot = Bot(
            base_url=self.base_url,
            state_file=str(state_file),
            label="Wika",
            poll_interval=0.2,
            admin_token="groups-e2e-admin-token-0123456789abcdef",
        )
        bot._parsed_args = True  # unittest's argv is not the bot's
        asked: list[Chat] = []

        @bot.message
        async def answer(chat: Chat) -> Any:
            asked.append(chat)
            if chat.text.endswith("file"):
                return chat.reply_file(b"%PDF group report", filename="report.pdf", text="the file")
            await chat.send(chat.react("👀"))
            return f"{chat.sender_display_name} asked with {len(chat.history)} earlier"

        running = asyncio.create_task(bot.run_async())
        try:
            await asyncio.wait_for(bot.wait_ready(), 30)
            group_id = new_group_id()
            document = sign_group_document(
                self.admin_keys,
                GroupDocument(
                    group_id=group_id,
                    revision=1,
                    previous="",
                    admin_account_id=self.admin_keys.account_id,
                    title="Family",
                    archived=False,
                    members=(alice.keys.account_id, bob.keys.account_id),
                    bot_account_id=self.bot_keys.account_id,
                    issued_at=int(time.time() * 1000),
                ),
            )
            self.revision = ChatRevision.of(document)
            await admin._signed_json(
                method="PUT", path=f"/v1/groups/{group_id}", payload={"document": document.as_json()}
            )
            view = await alice.group(group_id)
            keys = {member["account_id"]: member["encryption_public_key"] for member in view["members"]}
            keys[alice.keys.account_id] = alice.keys.encryption_public_key

            history = [{"client_message_id": "m-1", "author_account_id": bob.keys.account_id,
                        "sent_at": int(time.time() * 1000), "text": "Rain tomorrow?"}]
            question = await self.say(alice, group_id, keys, "@Wika the weather?", history)
            reply = await self.next_from_bot(bob, group_id)
            self.assertEqual(reply["kind"], "tao-silence-reaction")
            self.assertEqual(reply["target_client_message_id"], question)
            reply = await self.next_from_bot(bob, group_id)
            self.assertEqual(reply["text"], "Alice asked with 1 earlier")
            mine = await self.next_from_bot(alice, group_id, skip_kind="tao-silence-reaction")
            self.assertEqual(mine["client_message_id"], reply["client_message_id"])
            self.assertEqual(asked[0].group.title, "Family")
            self.assertEqual(asked[0].history[0].author_name, "Bob")

            await self.say(alice, group_id, keys, "@Wika file", [])
            with_file = await self.next_from_bot(bob, group_id)
            blob = FileBlob.from_payload(with_file["attachments"][0]["blob"])
            self.assertEqual(await bob.download_encrypted_file(blob), b"%PDF group report")
            self.assertEqual(await alice.download_encrypted_file(blob), b"%PDF group report")
            state = json.loads(state_file.read_text())
            self.assertEqual(state["groups"]["server_admin_account_id"], self.admin_keys.account_id)
            self.assertIn(group_id, state["groups"]["groups"])
        finally:
            bot.stop()
            await asyncio.wait_for(running, 30)

    async def say(
        self,
        sender: TaoBotClient,
        group_id: str,
        keys: dict[str, str],
        text: str,
        history: list[dict[str, Any]],
    ) -> str:
        """``text`` from ``sender`` to the group, addressed to the bot: a copy for every person
        and, since it is addressed to it, the bot — whose copy alone carries ``history``."""
        client_message_id = str(uuid.uuid4())
        payload = {"version": "v1", "kind": "tao-silence-message", "chat": group_id,
                   "client_message_id": client_message_id, "text": text,
                   "addressed_to": [self.bot_keys.account_id], "thread_root_id": None,
                   "attachments": [], "chat_revision": self.revision.as_payload()}
        copies = []
        for account_id, key in keys.items():
            if account_id == self.admin_keys.account_id:
                continue
            content = {**payload, "history": history} if account_id == self.bot_keys.account_id else payload
            copies.append(
                sender.keys.message_envelope(
                    sender_device_id=sender.device_id,
                    recipient_account_id=account_id,
                    recipient_encryption_public_key=key,
                    plaintext=json_bytes(content),
                    chat_id=group_id,
                )
            )
        response = await sender.send_group_message(group_id, copies)
        self.assertEqual(response["rejected"], [])
        self.assertEqual(response["missing_account_ids"], [])
        return client_message_id

    async def next_from_bot(
        self, reader: TaoBotClient, group_id: str, *, skip_kind: str | None = None
    ) -> dict[str, Any]:
        """The next copy the bot sent ``reader`` in the group, opened and acknowledged."""
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            inbox = await reader.inbox()
            for item in inbox.get("messages", []):
                envelope = item["envelope"]
                if envelope["sender_account_id"] != self.bot_keys.account_id:
                    await reader.ack([envelope["message_id"]])
                    continue
                from tao_bot.client import message_envelope_from_payload

                opened = message_envelope_from_payload(envelope)
                self.assertEqual(opened.chat_id, group_id)
                self.assertIsNotNone(opened.server_sequence)
                payload = json.loads(reader.keys.decrypt_from_payload(opened))
                await reader.ack([envelope["message_id"]])
                self.assertEqual(payload["chat"], group_id)
                if skip_kind is not None and payload["kind"] == skip_kind:
                    continue
                return payload
            await asyncio.sleep(0.2)
        raise AssertionError("the bot sent nothing")
