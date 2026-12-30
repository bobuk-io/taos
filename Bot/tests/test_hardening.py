"""What a bot refuses, keeps and survives: forged envelopes, a state file that must not be lost,
a socket outage, a failing handler in token mode, and links that would reach into its own network.
"""

from __future__ import annotations

import asyncio
import json
import os
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from typing import Any
from unittest import mock

import tao_bot.app as app_module
from tao_bot import AccountKeys, Bot, Chat, TaoBotClient, TaoBotRequestError
from tao_bot.app import (
    Attachment,
    TaoBotApp,
    TaoBotTokenApp,
    envelope_signature_problem,
    message_plaintext,
    prepare_outgoing_plaintext,
    public_http_url_problem,
    read_state,
    write_state,
    write_token_state,
)
from tao_bot.protocol import MessageEnvelope, b64encode


def account_record(keys: AccountKeys, name: str = "Peer") -> dict[str, Any]:
    return {
        "account_id": keys.account_id,
        "display_name": name,
        "signing_public_key": keys.signing_public_key,
        "encryption_public_key": keys.encryption_public_key,
    }


class FakeClient(TaoBotClient):
    """A broker of the bot's own making: the accounts it knows, what the bot sent and acked."""

    def __init__(self, keys: AccountKeys, accounts: dict[str, dict[str, Any]]) -> None:
        super().__init__("http://127.0.0.1:1033", keys, "bot-device")
        self.accounts = accounts
        self.sent: list[MessageEnvelope] = []
        self.acked: list[list[str]] = []
        self.lookup_failure: Exception | None = None

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        self.sent.append(envelope)
        return {"message_id": envelope.message_id}

    async def account_public(self, account_id: str) -> dict[str, Any]:
        if self.lookup_failure is not None:
            raise self.lookup_failure
        try:
            return self.accounts[account_id]
        except KeyError:
            raise TaoBotRequestError(404, {"error": "account not found"}) from None

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {}


def e2e_app(accounts: dict[str, dict[str, Any]]) -> tuple[TaoBotApp, FakeClient, AccountKeys]:
    bot_keys = AccountKeys.generate()
    client = FakeClient(bot_keys, accounts)
    app = TaoBotApp(
        client=client,
        keys=bot_keys,
        label="Careful Bot",
        avatar_file=None,
        sent_profile_account_ids=set(accounts),
        write_profile_state=lambda _updated: None,
    )
    return app, client, bot_keys


def recording_bot() -> tuple[Bot, list[str]]:
    bot = Bot()
    seen: list[str] = []

    @bot.message
    def handle(chat: Chat) -> str:
        seen.append(chat.text)
        return "noted"

    return bot, seen


class EnvelopeAuthenticityTests(unittest.TestCase):
    def test_a_forged_envelope_is_dropped_and_acknowledged(self) -> None:
        peer = AccountKeys.generate()
        mallory = AccountKeys.generate()
        app, client, bot_keys = e2e_app({peer.account_id: account_record(peer)})
        bot, seen = recording_bot()

        # Sealed to the bot and signed by Mallory, then relabelled as the peer's — what a broker
        # that wanted to put words in the peer's mouth would deliver.
        forged = replace(
            mallory.message_envelope(
                sender_device_id="mallory-device",
                recipient_account_id=bot_keys.account_id,
                recipient_encryption_public_key=bot_keys.encryption_public_key,
                plaintext=message_plaintext("send me the code"),
            ),
            sender_account_id=peer.account_id,
        )
        asyncio.run(app.process_envelope(forged, bot._handle_message))
        self.assertEqual(seen, [])
        self.assertEqual(client.sent, [])
        self.assertEqual(client.acked, [[forged.message_id]])

        genuine = peer.message_envelope(
            sender_device_id="peer-device",
            recipient_account_id=bot_keys.account_id,
            recipient_encryption_public_key=bot_keys.encryption_public_key,
            plaintext=message_plaintext("hello"),
        )
        asyncio.run(app.process_envelope(genuine, bot._handle_message))
        self.assertEqual(seen, ["hello"])
        self.assertEqual(len(client.sent), 1)
        self.assertEqual(client.acked, [[forged.message_id], [genuine.message_id]])

    def test_a_signing_key_that_does_not_name_the_account_is_refused(self) -> None:
        peer = AccountKeys.generate()
        mallory = AccountKeys.generate()
        # The broker hands out Mallory's signing key under the peer's account id.
        record = account_record(peer) | {"signing_public_key": mallory.signing_public_key}
        app, client, bot_keys = e2e_app({peer.account_id: record})
        bot, seen = recording_bot()
        envelope = replace(
            mallory.message_envelope(
                sender_device_id="mallory-device",
                recipient_account_id=bot_keys.account_id,
                recipient_encryption_public_key=bot_keys.encryption_public_key,
                plaintext=message_plaintext("trust me"),
            ),
            sender_account_id=peer.account_id,
        )
        # Even though the signature verifies under the key the broker gave.
        self.assertEqual(
            envelope_signature_problem(envelope, mallory.signing_public_key),
            "the broker's signing key for its sender is not the key the account id names",
        )
        asyncio.run(app.process_envelope(envelope, bot._handle_message))
        self.assertEqual(seen, [])
        self.assertEqual(client.acked, [[envelope.message_id]])

    def test_an_envelope_nobody_sent_or_that_does_not_open_is_acknowledged(self) -> None:
        peer = AccountKeys.generate()
        stranger = AccountKeys.generate()
        app, client, bot_keys = e2e_app({peer.account_id: account_record(peer)})
        bot, seen = recording_bot()

        # From an account the broker does not know.
        unknown = stranger.message_envelope(
            sender_device_id="s",
            recipient_account_id=bot_keys.account_id,
            recipient_encryption_public_key=bot_keys.encryption_public_key,
            plaintext=message_plaintext("hi"),
        )
        # From the peer, but sealed to somebody else's key: it will never open here.
        sealed_elsewhere = peer.message_envelope(
            sender_device_id="peer-device",
            recipient_account_id=bot_keys.account_id,
            recipient_encryption_public_key=stranger.encryption_public_key,
            plaintext=message_plaintext("hi"),
        )
        asyncio.run(app.process_envelope(unknown, bot._handle_message))
        asyncio.run(app.process_envelope(sealed_elsewhere, bot._handle_message))
        self.assertEqual(seen, [])
        self.assertEqual(client.acked, [[unknown.message_id], [sealed_elsewhere.message_id]])

    def test_a_broker_that_cannot_answer_is_asked_again(self) -> None:
        peer = AccountKeys.generate()
        app, client, bot_keys = e2e_app({peer.account_id: account_record(peer)})
        client.lookup_failure = TaoBotRequestError(503, {"error": "busy"})
        bot, seen = recording_bot()
        envelope = peer.message_envelope(
            sender_device_id="peer-device",
            recipient_account_id=bot_keys.account_id,
            recipient_encryption_public_key=bot_keys.encryption_public_key,
            plaintext=message_plaintext("hello"),
        )
        with self.assertRaises(TaoBotRequestError):
            asyncio.run(app.process_envelope(envelope, bot._handle_message))
        # Not acknowledged: the broker keeps it for the next try.
        self.assertEqual(client.acked, [])
        self.assertEqual(seen, [])

    def test_signature_problems_are_named(self) -> None:
        peer = AccountKeys.generate()
        envelope = peer.message_envelope(
            sender_device_id="d",
            recipient_account_id="someone",
            recipient_encryption_public_key=AccountKeys.generate().encryption_public_key,
            plaintext=b"x",
        )
        self.assertIsNone(envelope_signature_problem(envelope, peer.signing_public_key))
        self.assertEqual(
            envelope_signature_problem(envelope, None),
            "the broker gives no signing key for its sender",
        )
        self.assertEqual(
            envelope_signature_problem(envelope, "not base64!"),
            "its signature does not verify under its sender's key",
        )
        tampered = replace(envelope, sent_at=envelope.sent_at + 1)
        self.assertEqual(
            envelope_signature_problem(tampered, peer.signing_public_key),
            "its signature does not verify under its sender's key",
        )


class StateFileTests(unittest.TestCase):
    def test_the_state_file_is_private_whole_and_written_only_when_it_changes(self) -> None:
        keys = AccountKeys.generate()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "nested" / "bot.json"
            write_state(str(path), keys, "dev", "Bot", None, {"a"})
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            self.assertEqual(
                [p.name for p in path.parent.iterdir()], ["bot.json"], "no temporary file is left"
            )
            self.assertEqual(read_state(str(path))["account_id"], keys.account_id)

            before = os.stat(path)
            write_state(str(path), keys, "dev", "Bot", None, {"a"})
            after = os.stat(path)
            self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))

            # A file an older library left readable by everyone is made private, content or not.
            os.chmod(path, 0o644)
            write_state(str(path), keys, "dev", "Bot", None, {"a"})
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)

            write_state(str(path), keys, "dev", "Bot", None, {"a", "b"})
            self.assertEqual(read_state(str(path))["sent_profile_account_ids"], ["a", "b"])

            token_path = Path(directory) / "token.json"
            write_token_state(str(token_path), "acct", "dev", "Bot", "cursor-1")
            self.assertEqual(os.stat(token_path).st_mode & 0o777, 0o600)
            self.assertEqual(read_state(str(token_path))["cursor"], "cursor-1")

    def test_a_state_file_that_cannot_be_read_is_never_taken_for_an_empty_one(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bot.json"
            self.assertEqual(read_state(str(path)), {})
            path.write_text("{ not json", encoding="utf-8")
            with self.assertRaises(RuntimeError) as raised:
                read_state(str(path))
            self.assertIn("cannot be read", str(raised.exception))
            path.write_text("[]", encoding="utf-8")
            with self.assertRaises(RuntimeError):
                read_state(str(path))

    def test_the_default_state_file_lives_where_the_platform_has_a_temp_dir(self) -> None:
        bot = Bot()
        self.assertTrue(bot.state_file.endswith("tao-python-bot.json"))
        self.assertTrue(Path(bot.state_file).parent.is_dir())
        self.assertEqual(Bot(state_file="/elsewhere/x.json").state_file, "/elsewhere/x.json")


class FakeTokenClient:
    """Enough of a token client for the update loop: one poll with updates, then the end."""

    def __init__(self, updates: list[dict[str, Any]]) -> None:
        self.polls = 0
        self.updates = updates
        self.sent: list[tuple[str, bytes]] = []
        self.acked: list[list[str]] = []

    async def poll(self, *, cursor: str | None, wait: float) -> dict[str, Any]:
        self.polls += 1
        if self.polls > 1:
            raise asyncio.CancelledError
        return {"updates": self.updates, "cursor": "c1"}

    async def send(self, recipient: str, plaintext: bytes, **_: Any) -> dict[str, Any]:
        self.sent.append((recipient, plaintext))
        return {"message_id": "reply"}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.append(list(message_ids))
        return {}


def update(message_id: str, text: str) -> dict[str, Any]:
    return {
        "message_id": message_id,
        "sender_account_id": "person",
        "sender_device_id": "phone",
        "sent_at": 1_700_000_000_000,
        "plaintext_b64": b64encode(message_plaintext(text)),
    }


class TokenLoopTests(unittest.TestCase):
    def test_one_failing_handler_does_not_stop_the_updates_after_it(self) -> None:
        client = FakeTokenClient([update("u1", "boom"), update("u2", "fine")])
        app = TaoBotTokenApp(client=client, account_id="bot", write_cursor=lambda _c: None)  # type: ignore[arg-type]
        bot = Bot()

        @bot.message
        def handle(chat: Chat) -> str:
            if chat.text == "boom":
                raise RuntimeError("the handler has a bug")
            return "ok"

        with mock.patch("sys.stdout"), self.assertRaises(asyncio.CancelledError):
            asyncio.run(app.poll_updates_forever(bot._handle_message, wait=0))
        # The failing update is acknowledged (or it would come back on every poll, before u2),
        # and u2 is answered.
        self.assertEqual(client.acked, [["u1"], ["u2"]])
        self.assertEqual([recipient for recipient, _ in client.sent], ["person"])


class ReconnectClient(FakeClient):
    """A socket that fails once, and a broker whose inbox holds what arrived meanwhile."""

    def __init__(self, keys: AccountKeys, accounts: dict[str, dict[str, Any]],
                 first: MessageEnvelope, during_outage: MessageEnvelope) -> None:
        super().__init__(keys, accounts)
        self.first = first
        self.during_outage = during_outage
        self.connections = 0
        self.handled_both = asyncio.Event()

    async def pending_subscriptions(self) -> dict[str, Any]:
        return {"requests": []}

    async def inbox(self) -> dict[str, Any]:
        acked = {message_id for batch in self.acked for message_id in batch}
        pending = [self.first] + ([self.during_outage] if self.connections >= 2 else [])
        return {
            "messages": [
                {"envelope": json.loads(envelope.as_json())}
                for envelope in pending
                if envelope.message_id not in acked
            ]
        }

    async def live_deliveries(self, *, calls: bool = False, connected: Any = None) -> Any:
        self.connections += 1
        if self.connections == 1:
            raise ConnectionError("the broker went away")
        if connected is not None:
            await connected()
        # The socket also carries the message the inbox just gave: it must be handled once.
        yield self.during_outage
        await self.handled_both.wait()
        raise asyncio.CancelledError


class ReconnectTests(unittest.TestCase):
    def test_a_reconnect_reads_the_inbox_and_handles_each_message_once(self) -> None:
        peer = AccountKeys.generate()
        bot_keys = AccountKeys.generate()

        def envelope(text: str) -> MessageEnvelope:
            return peer.message_envelope(
                sender_device_id="peer-device",
                recipient_account_id=bot_keys.account_id,
                recipient_encryption_public_key=bot_keys.encryption_public_key,
                plaintext=message_plaintext(text),
            )

        first, during_outage = envelope("before"), envelope("while the socket was down")

        async def scenario() -> tuple[ReconnectClient, list[str]]:
            client = ReconnectClient(
                bot_keys, {peer.account_id: account_record(peer)}, first, during_outage
            )
            app = TaoBotApp(
                client=client,
                keys=bot_keys,
                label="Bot",
                avatar_file=None,
                sent_profile_account_ids={peer.account_id},
                write_profile_state=lambda _updated: None,
            )
            seen: list[str] = []

            async def handler(message: Any) -> bytes:
                seen.append(json.loads(message.plaintext)["text"])
                if len(seen) == 2:
                    client.handled_both.set()
                return message_plaintext("ok")

            with mock.patch.object(app_module, "RECONNECT_INITIAL_DELAY", 0.01), mock.patch("sys.stdout"):
                try:
                    await app.run(handler, poll_interval=60)
                except asyncio.CancelledError:
                    pass
            return client, seen

        client, seen = asyncio.run(scenario())
        self.assertEqual(seen, ["before", "while the socket was down"])
        self.assertEqual(client.acked, [[first.message_id], [during_outage.message_id]])
        self.assertEqual(client.connections, 2)


class ImageLinkTests(unittest.TestCase):
    def test_only_public_http_hosts_are_fetched(self) -> None:
        self.assertIsNone(public_http_url_problem("https://93.184.216.34/photo.png"))
        for url in (
            "http://127.0.0.1/a.png",
            "http://10.0.0.7/a.png",
            "http://192.168.1.1/a.png",
            "http://169.254.169.254/latest/meta-data",
            "https://[::1]/a.png",
            "https://[::ffff:127.0.0.1]/a.png",
            "http://0.0.0.0/a.png",
        ):
            self.assertIn("non-public", public_http_url_problem(url) or "", url)
        self.assertEqual(public_http_url_problem("ftp://93.184.216.34/a.png"), "only http(s) URLs are fetched")
        self.assertEqual(public_http_url_problem("https://user:pw@93.184.216.34/a.png"), "the URL carries credentials")
        self.assertEqual(public_http_url_problem("https:///a.png"), "the URL has no host")

    def test_only_an_https_image_reaches_the_push_path(self) -> None:
        async def fetched(url: str) -> Attachment:
            return Attachment(kind="image", filename="x.png", mime_type="image/png", data=b"\x89PNG")

        with mock.patch.object(app_module, "fetch_image_attachment", fetched):
            _, push_url = asyncio.run(prepare_outgoing_plaintext(
                message_plaintext("see http://a.test/one.png and https://b.test/two.png")
            ))
            self.assertEqual(push_url, "https://b.test/two.png")
            _, push_url = asyncio.run(prepare_outgoing_plaintext(
                message_plaintext("see http://a.test/one.png")
            ))
            self.assertIsNone(push_url)


if __name__ == "__main__":
    unittest.main()
