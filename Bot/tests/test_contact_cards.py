from __future__ import annotations

import asyncio
import json
import unittest
from typing import Any

from tao_bot import Bot, Chat, ContactCard, contact_plaintext
from tao_bot.app import TaoBotMessage, decode_plaintext, push_preview_from_plaintext
from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import MessageEnvelope, json_bytes


def card(**overrides: Any) -> ContactCard:
    keys = AccountKeys.generate()
    fields: dict[str, Any] = {
        "account_id": keys.account_id,
        "display_name": "Wika",
        "kind": "bot",
        "signing_public_key": keys.signing_public_key,
        "encryption_public_key": keys.encryption_public_key,
    }
    fields.update(overrides)
    return ContactCard(**fields)


class AccountClient(TaoBotClient):
    def __init__(self, account: dict[str, Any]) -> None:
        super().__init__("http://127.0.0.1:1033", AccountKeys.generate(), "bot-device")
        self.account = account
        self.looked_up: list[str] = []

    async def account_public(self, account_id: str) -> dict[str, Any]:
        self.looked_up.append(account_id)
        return self.account


class ContactCardPayloadTests(unittest.TestCase):
    def test_contact_plaintext_shape(self) -> None:
        shared = card()

        payload = json.loads(contact_plaintext(shared, text="meet Wika", thread_root_id="root"))

        self.assertEqual(payload["version"], "v1")
        self.assertEqual(payload["kind"], "tao-silence-message")
        self.assertEqual(payload["text"], "meet Wika")
        self.assertEqual(payload["thread_root_id"], "root")
        self.assertTrue(payload["client_message_id"])
        self.assertEqual(
            payload["contact"],
            {
                "account_id": shared.account_id,
                "display_name": "Wika",
                "kind": "bot",
                "signing_public_key": shared.signing_public_key,
                "encryption_public_key": shared.encryption_public_key,
            },
        )

        bare = json.loads(contact_plaintext(card(kind=None), client_message_id="cm-1"))
        self.assertEqual(bare["client_message_id"], "cm-1")
        self.assertEqual(bare["text"], "")
        self.assertNotIn("kind", bare["contact"])

    def test_decode_parses_the_card(self) -> None:
        shared = card(kind="person")

        decoded = decode_plaintext(contact_plaintext(shared, text="hi"))

        assert decoded is not None
        self.assertEqual(decoded.contact, shared)
        self.assertEqual(decoded.text, "hi")
        self.assertIsNone(decode_plaintext(json_bytes({"version": "v1", "kind": "tao-silence-message", "text": "x"})).contact)  # type: ignore[union-attr]

    def test_decode_tolerates_missing_name_and_drops_a_card_without_keys(self) -> None:
        shared = card()
        lenient = {
            "account_id": shared.account_id,
            "kind": "robot",
            "signing_public_key": shared.signing_public_key,
            "encryption_public_key": shared.encryption_public_key,
        }
        decoded = decode_plaintext(message_with_contact(lenient))
        assert decoded is not None and decoded.contact is not None
        self.assertEqual(decoded.contact.display_name, "")
        self.assertIsNone(decoded.contact.kind)

        for missing in ("account_id", "signing_public_key", "encryption_public_key"):
            broken = {**lenient, missing: ""}
            with self.subTest(missing=missing):
                decoded = decode_plaintext(message_with_contact(broken))
                assert decoded is not None
                self.assertIsNone(decoded.contact)
                self.assertEqual(decoded.text, "")

    def test_push_preview_names_the_contact(self) -> None:
        self.assertEqual(push_preview_from_plaintext(contact_plaintext(card(), text="look")), "Contact: Wika")
        nameless = card(display_name=" ")
        self.assertEqual(
            push_preview_from_plaintext(contact_plaintext(nameless)),
            f"Contact: {nameless.account_id[:6]}...{nameless.account_id[-6:]}",
        )

    def test_card_envelope_carries_its_client_id_as_a_deletion_key(self) -> None:
        sender, recipient = AccountKeys.generate(), AccountKeys.generate()

        envelope = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=contact_plaintext(card(), client_message_id="cm-card", thread_root_id="cm-root"),
        )

        self.assertEqual(envelope.client_message_id, "cm-card")
        self.assertEqual(envelope.thread_root_id, "cm-root")


class ContactCardChatTests(unittest.TestCase):
    def test_handler_sees_the_card_and_can_reply_with_one(self) -> None:
        async def run() -> None:
            bot = Bot()
            incoming = card()
            outgoing = card(display_name="Echo")

            @bot.message
            def handle(chat: Chat) -> bytes:
                self.assertEqual(chat.contact, incoming)
                return chat.reply_contact(outgoing, "here is Echo")

            plaintext = contact_plaintext(incoming, thread_root_id="root")
            reply = await bot._handle_message(raw_message(plaintext))

            assert isinstance(reply, bytes)
            payload = json.loads(reply)
            self.assertEqual(payload["contact"]["display_name"], "Echo")
            self.assertEqual(payload["text"], "here is Echo")
            self.assertEqual(payload["thread_root_id"], "root")

        asyncio.run(run())


class AccountContactCardTests(unittest.TestCase):
    def test_builds_the_card_from_the_public_account(self) -> None:
        keys = AccountKeys.generate()
        client = AccountClient(
            {
                "account_id": keys.account_id,
                "display_name": "Wika",
                "kind": "bot",
                "signing_public_key": keys.signing_public_key,
                "encryption_public_key": keys.encryption_public_key,
            }
        )

        built = asyncio.run(client.account_contact_card(keys.account_id))
        renamed = asyncio.run(client.account_contact_card(keys.account_id, display_name="W", kind="person"))

        self.assertEqual(
            built,
            ContactCard(keys.account_id, "Wika", "bot", keys.signing_public_key, keys.encryption_public_key),
        )
        self.assertEqual((renamed.display_name, renamed.kind), ("W", "person"))
        self.assertEqual(client.looked_up, [keys.account_id, keys.account_id])

    def test_refuses_keys_that_do_not_belong_to_the_account(self) -> None:
        keys, other = AccountKeys.generate(), AccountKeys.generate()
        for account in [
            {"signing_public_key": other.signing_public_key, "encryption_public_key": keys.encryption_public_key},
            {"signing_public_key": keys.signing_public_key},
            {},
        ]:
            with self.subTest(account=account), self.assertRaises(ValueError):
                asyncio.run(AccountClient(account).account_contact_card(keys.account_id))


def message_with_contact(contact: dict[str, Any]) -> bytes:
    return json_bytes({"version": "v1", "kind": "tao-silence-message", "text": "", "contact": contact})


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
