from __future__ import annotations

import asyncio
import json
import unittest
from typing import Any

from tao_bot import Bot, Chat, Location, location_plaintext
from tao_bot.app import TaoBotMessage, decode_plaintext, message_location, push_preview_from_plaintext
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import MessageEnvelope, json_bytes

# The example of docs/protocol.md "Locations".
SPEC_LOCATION: dict[str, Any] = {
    "latitude": 50.4501,
    "longitude": 30.5241,
    "accuracy_m": 12,
    "captured_at": 1793280000000,
    "title": "Maidan Nezalezhnosti",
    "address": "Khreshchatyk St, Kyiv",
}


class LocationParsingTests(unittest.TestCase):
    def test_decode_parses_the_location_and_keeps_the_fallback_text(self) -> None:
        decoded = decode_plaintext(message_with_location(SPEC_LOCATION, "📍 50.45010, 30.52410 (±12 m)"))

        assert decoded is not None
        self.assertEqual(
            decoded.location,
            Location(
                latitude=50.4501,
                longitude=30.5241,
                accuracy_m=12,
                captured_at_ms=1793280000000,
                title="Maidan Nezalezhnosti",
                address="Khreshchatyk St, Kyiv",
            ),
        )
        self.assertEqual(decoded.text, "📍 50.45010, 30.52410 (±12 m)")

    def test_a_bare_point_and_a_message_without_one(self) -> None:
        self.assertEqual(
            message_location({"latitude": -33, "longitude": 151.20929}),
            Location(latitude=-33.0, longitude=151.20929),
        )
        plain = decode_plaintext(json_bytes({"version": "v1", "kind": "tao-silence-message", "text": "hi"}))
        assert plain is not None
        self.assertIsNone(plain.location)

    def test_edges_of_the_range_are_valid(self) -> None:
        for latitude, longitude in [(90, 180), (-90, -180), (0, 0)]:
            with self.subTest(latitude=latitude, longitude=longitude):
                self.assertIsNotNone(message_location({"latitude": latitude, "longitude": longitude}))

    def test_a_missing_non_numeric_or_out_of_range_coordinate_is_no_location(self) -> None:
        broken_locations: list[dict[str, Any]] = [
            {"longitude": 30.5},
            {"latitude": 50.4},
            {"latitude": "50.4", "longitude": 30.5},
            {"latitude": 50.4, "longitude": None},
            {"latitude": True, "longitude": 30.5},
            {"latitude": 90.00001, "longitude": 30.5},
            {"latitude": -91, "longitude": 30.5},
            {"latitude": 50.4, "longitude": 180.5},
            {"latitude": 50.4, "longitude": -181},
            {"latitude": float("nan"), "longitude": 30.5},
            {"latitude": 50.4, "longitude": float("inf")},
        ]
        for broken in broken_locations:
            with self.subTest(location=broken):
                self.assertIsNone(message_location(broken))
                decoded = decode_plaintext(message_with_location(broken, "📍 fallback"))
                assert decoded is not None
                self.assertIsNone(decoded.location)
                self.assertEqual(decoded.text, "📍 fallback")
        for not_an_object in [None, [50.4, 30.5], "50.4,30.5", 1]:
            with self.subTest(location=not_an_object):
                self.assertIsNone(message_location(not_an_object))

    def test_invalid_optional_fields_read_as_absent(self) -> None:
        location = message_location(
            {
                "latitude": 50.4501,
                "longitude": 30.5241,
                "accuracy_m": -1,
                "captured_at": "yesterday",
                "title": "  ",
                "address": 42,
            }
        )
        self.assertEqual(location, Location(latitude=50.4501, longitude=30.5241))
        lenient = message_location(
            {"latitude": 1, "longitude": 2, "accuracy_m": False, "title": f" {'x' * 250} ", "address": " Here "}
        )
        assert lenient is not None
        self.assertIsNone(lenient.accuracy_m)
        self.assertEqual(lenient.title, "x" * 200)
        self.assertEqual(lenient.address, "Here")


class LocationPayloadTests(unittest.TestCase):
    def test_location_plaintext_shape(self) -> None:
        payload = json.loads(
            location_plaintext(
                50.450104,
                30.524096,
                accuracy_m=12,
                title=" Maidan Nezalezhnosti ",
                address="Khreshchatyk St, Kyiv",
                thread_root_id="root",
            )
        )

        self.assertEqual(payload["version"], "v1")
        self.assertEqual(payload["kind"], "tao-silence-message")
        self.assertEqual(payload["thread_root_id"], "root")
        self.assertTrue(payload["client_message_id"])
        self.assertEqual(
            payload["location"],
            {
                "latitude": 50.4501,
                "longitude": 30.5241,
                "accuracy_m": 12,
                "title": "Maidan Nezalezhnosti",
                "address": "Khreshchatyk St, Kyiv",
            },
        )
        self.assertEqual(
            payload["text"],
            "📍 50.45010, 30.52410 (±12 m)\nMaidan Nezalezhnosti\nKhreshchatyk St, Kyiv",
        )

    def test_a_bare_point_has_a_one_line_fallback(self) -> None:
        payload = json.loads(location_plaintext(-33.8568, 151.2153, client_message_id="cm-1"))

        self.assertEqual(payload["client_message_id"], "cm-1")
        self.assertEqual(payload["location"], {"latitude": -33.8568, "longitude": 151.2153})
        self.assertEqual(payload["text"], "📍 -33.85680, 151.21530")
        self.assertEqual(
            json.loads(location_plaintext(-0.000001, 0, accuracy_m=7.6, address="Null Island"))["text"],
            "📍 0.00000, 0.00000 (±8 m)\nNull Island",
        )

    def test_the_builder_round_trips_through_the_parser(self) -> None:
        decoded = decode_plaintext(location_plaintext(48.85837, 2.294481, accuracy_m=3.5, title="Tour Eiffel"))

        assert decoded is not None
        self.assertEqual(
            decoded.location,
            Location(latitude=48.85837, longitude=2.29448, accuracy_m=3.5, title="Tour Eiffel"),
        )

    def test_the_builder_refuses_what_a_receiver_would_drop(self) -> None:
        for arguments, options in [
            ((91, 0), {}),
            ((0, -180.1), {}),
            ((float("nan"), 0), {}),
            (("50.4", 30.5), {}),
            ((True, 30.5), {}),
            ((50.4, 30.5), {"accuracy_m": -1}),
            ((50.4, 30.5), {"title": "x" * 201}),
            ((50.4, 30.5), {"address": "x" * 201}),
        ]:
            with self.subTest(arguments=arguments, options=options), self.assertRaises(ValueError):
                location_plaintext(*arguments, **options)  # type: ignore[arg-type]

    def test_push_preview_never_carries_coordinates(self) -> None:
        self.assertEqual(push_preview_from_plaintext(location_plaintext(50.4501, 30.5241)), "📍 Location")
        self.assertEqual(
            push_preview_from_plaintext(location_plaintext(50.4501, 30.5241, title="Maidan")), "📍 Maidan"
        )
        broken = message_with_location({"latitude": 99, "longitude": 30.5}, "📍 99.00000, 30.50000")
        self.assertEqual(push_preview_from_plaintext(broken), "📍 Location")

    def test_location_envelope_carries_its_client_id_as_a_deletion_key(self) -> None:
        sender, recipient = AccountKeys.generate(), AccountKeys.generate()

        envelope = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=location_plaintext(1, 2, client_message_id="cm-place", thread_root_id="cm-root"),
        )

        self.assertEqual(envelope.client_message_id, "cm-place")
        self.assertEqual(envelope.thread_root_id, "cm-root")


class LocationChatTests(unittest.TestCase):
    def test_handler_sees_the_location_and_can_reply_with_one(self) -> None:
        async def run() -> None:
            bot = Bot()

            @bot.message
            def handle(chat: Chat) -> bytes:
                assert chat.location is not None
                self.assertEqual((chat.location.latitude, chat.location.longitude), (50.4501, 30.5241))
                self.assertEqual(chat.text, "📍 50.45010, 30.52410 (±12 m)")
                return chat.reply_location(50.4512, 30.5225, title="Pharmacy", address="Khreshchatyk 1")

            plaintext = message_with_location(SPEC_LOCATION, "📍 50.45010, 30.52410 (±12 m)", thread_root_id="root")
            reply = await bot._handle_message(raw_message(plaintext))

            assert isinstance(reply, bytes)
            payload = json.loads(reply)
            self.assertEqual(
                payload["location"],
                {"latitude": 50.4512, "longitude": 30.5225, "title": "Pharmacy", "address": "Khreshchatyk 1"},
            )
            self.assertEqual(payload["text"], "📍 50.45120, 30.52250\nPharmacy\nKhreshchatyk 1")
            self.assertEqual(payload["thread_root_id"], "root")

        asyncio.run(run())

    def test_a_plain_message_has_no_location(self) -> None:
        async def run() -> None:
            bot = Bot()
            seen: list[Location | None] = []

            @bot.message
            def handle(chat: Chat) -> None:
                seen.append(chat.location)

            await bot._handle_message(
                raw_message(json_bytes({"version": "v1", "kind": "tao-silence-message", "text": "hi"}))
            )
            self.assertEqual(seen, [None])

        asyncio.run(run())


def message_with_location(location: dict[str, Any], text: str, *, thread_root_id: str | None = None) -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-message",
            "client_message_id": "cm-location",
            "text": text,
            "thread_root_id": thread_root_id,
            "location": location,
        }
    )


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
