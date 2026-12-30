from __future__ import annotations

import asyncio
import json
import time
import unittest
from typing import Any

from tao_bot import Bot, Chat, LiveLocations, Location, LocationUpdate
from tao_bot.app import TaoBotMessage, decode_plaintext, message_location, push_preview_from_plaintext
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import MessageEnvelope, json_bytes

HOUR_MS = 60 * 60 * 1000
# The examples of docs/protocol.md "Live locations".
START: dict[str, Any] = {
    "latitude": 50.4501,
    "longitude": 30.5241,
    "accuracy_m": 8,
    "captured_at": 1793280000000,
    "heading_deg": 270,
    "speed_mps": 1.3,
    "live": {"until": 1793283600000},
}
UPDATE: dict[str, Any] = {
    "latitude": 50.4512,
    "longitude": 30.5226,
    "accuracy_m": 10,
    "heading_deg": 265,
    "speed_mps": 1.2,
    "stationary": False,
    "captured_at": 1793280960000,
}


def now_ms() -> int:
    return int(time.time() * 1000)


def start_plaintext(location: dict[str, Any], client_message_id: str = "live-1") -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-message",
            "client_message_id": client_message_id,
            "text": "📍 Live location: 50.45010, 30.52410 (±8 m)",
            "location": location,
        }
    )


def update_plaintext(
    seq: int | None, state: str = "update", location: dict[str, Any] | None = None, target: str = "live-1"
) -> bytes:
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-location",
        "target_client_message_id": target,
        "state": state,
    }
    if seq is not None:
        payload["seq"] = seq
    if location is not None:
        payload["location"] = location
    return json_bytes(payload)


def raw_message(plaintext: bytes, sender: str = "alice") -> TaoBotMessage:
    return TaoBotMessage(
        envelope=MessageEnvelope(
            message_id="message-1",
            sender_account_id=sender,
            sender_device_id=f"{sender}-device",
            recipient_account_id="bot",
            sent_at=1,
            nonce="nonce",
            ciphertext="ciphertext",
            envelope_signature="signature",
        ),
        plaintext=plaintext,
        sender_encryption_public_key="sender-key",
    )


class LiveLocationParsingTests(unittest.TestCase):
    def test_the_start_carries_live_until_heading_and_speed(self) -> None:
        decoded = decode_plaintext(start_plaintext(START))

        assert decoded is not None
        self.assertEqual(
            decoded.location,
            Location(
                latitude=50.4501,
                longitude=30.5241,
                accuracy_m=8,
                captured_at_ms=1793280000000,
                heading_deg=270,
                speed_mps=1.3,
                live_until_ms=1793283600000,
            ),
        )
        assert decoded.location is not None
        self.assertFalse(decoded.location.is_live, "it ended long ago")

    def test_a_share_is_never_live_past_24_hours(self) -> None:
        location = message_location({**START, "live": {"until": START["captured_at"] + 72 * HOUR_MS}})
        assert location is not None
        self.assertEqual(location.live_until_ms, START["captured_at"] + 24 * HOUR_MS)
        running = message_location({"latitude": 1, "longitude": 2, "captured_at": now_ms(), "live": {"until": now_ms() + HOUR_MS}})
        assert running is not None
        self.assertTrue(running.is_live)

    def test_a_broken_live_is_an_ordinary_location(self) -> None:
        for live in [True, {"until": "soon"}, {}, [1], {"until": None}]:
            with self.subTest(live=live):
                location = message_location({**START, "live": live})
                assert location is not None
                self.assertIsNone(location.live_until_ms)
                self.assertFalse(location.is_live)

    def test_invalid_heading_speed_and_stationary_read_as_absent(self) -> None:
        location = message_location(
            {"latitude": 1, "longitude": 2, "heading_deg": 360, "speed_mps": -1, "stationary": "yes"}
        )
        self.assertEqual(location, Location(latitude=1, longitude=2))

    def test_an_update_decodes_and_never_reaches_text(self) -> None:
        decoded = decode_plaintext(update_plaintext(17, location=UPDATE))

        assert decoded is not None
        self.assertEqual(decoded.text, "")
        self.assertEqual(
            decoded.location_update,
            LocationUpdate(
                target_message_id="live-1",
                seq=17,
                state="update",
                location=Location(
                    latitude=50.4512,
                    longitude=30.5226,
                    accuracy_m=10,
                    captured_at_ms=1793280960000,
                    heading_deg=265,
                    speed_mps=1.2,
                    stationary=False,
                ),
            ),
        )
        self.assertIsNone(decoded.location)

    def test_a_stop_needs_neither_a_point_nor_a_seq(self) -> None:
        decoded = decode_plaintext(update_plaintext(None, "stopped"))

        assert decoded is not None and decoded.location_update is not None
        self.assertTrue(decoded.location_update.stopped)
        self.assertIsNone(decoded.location_update.location)

    def test_updates_a_receiver_cannot_apply_are_dropped(self) -> None:
        for plaintext in [
            update_plaintext(3),  # no point
            update_plaintext(None, location=UPDATE),  # no seq
            update_plaintext(-1, location=UPDATE),
            update_plaintext(True, location=UPDATE),  # type: ignore[arg-type]
            update_plaintext(3, "paused", UPDATE),
            update_plaintext(3, location={"latitude": 99, "longitude": 1}),
            update_plaintext(3, location=UPDATE, target=""),
        ]:
            with self.subTest(plaintext=plaintext):
                self.assertIsNone(decode_plaintext(plaintext))

    def test_push_preview_says_live_without_coordinates_or_time(self) -> None:
        self.assertEqual(push_preview_from_plaintext(start_plaintext(START)), "📍 Live location")

    def test_an_update_envelope_carries_its_target_as_a_deletion_key(self) -> None:
        sender, recipient = AccountKeys.generate(), AccountKeys.generate()
        envelope = sender.message_envelope(
            sender_device_id="d",
            recipient_account_id=recipient.account_id,
            recipient_encryption_public_key=recipient.encryption_public_key,
            plaintext=update_plaintext(1, location=UPDATE),
        )
        self.assertEqual(envelope.target_client_message_id, "live-1")
        self.assertIsNone(envelope.client_message_id)


class LiveLocationBotTests(unittest.TestCase):
    def test_updates_go_to_location_update_and_never_to_message(self) -> None:
        async def run() -> None:
            bot = Bot()
            live = LiveLocations()
            messages: list[str] = []
            points: list[tuple[float, float] | None] = []

            @bot.message
            def handle(chat: Chat) -> None:
                messages.append(chat.text)
                live.started(chat)

            @bot.location_update
            def moved(chat: Chat, update: LocationUpdate) -> None:
                share = live.apply(chat, update)
                points.append(None if share is None else (share.location.latitude, share.location.longitude))

            running = {**START, "captured_at": now_ms(), "live": {"until": now_ms() + HOUR_MS}}
            self.assertIsNone(await bot._handle_message(raw_message(start_plaintext(running))))
            further = {**UPDATE, "latitude": 50.46}
            for plaintext, sender in [
                (update_plaintext(2, location=UPDATE), "alice"),
                (update_plaintext(1, location=further), "alice"),  # out of order
                (update_plaintext(3, location=further), "mallory"),  # not the author
                (update_plaintext(3, location=further), "alice"),
                (update_plaintext(None, "stopped"), "alice"),
                (update_plaintext(4, location=UPDATE), "alice"),  # after the stop
            ]:
                self.assertIsNone(await bot._handle_message(raw_message(plaintext, sender)))

            self.assertEqual(messages, ["📍 Live location: 50.45010, 30.52410 (±8 m)"])
            self.assertEqual(points, [(50.4512, 30.5226), None, None, (50.46, 30.5226), (50.46, 30.5226), None])
            self.assertIsNone(live.current("alice"), "stopped")

        asyncio.run(run())

    def test_without_a_handler_updates_are_dropped(self) -> None:
        async def run() -> None:
            bot = Bot()
            seen: list[str] = []

            @bot.message
            def handle(chat: Chat) -> None:
                seen.append(chat.text)

            await bot._handle_message(raw_message(update_plaintext(1, location=UPDATE)))
            self.assertEqual(seen, [])

        asyncio.run(run())

    def test_live_locations_keeps_the_current_share_until_it_ends(self) -> None:
        live = LiveLocations()
        message = raw_message(start_plaintext({**START, "captured_at": now_ms(), "live": {"until": now_ms() + HOUR_MS}}))
        decoded = decode_plaintext(message.plaintext)
        assert decoded is not None
        chat = Chat(message, decoded)

        share = live.started(chat)
        assert share is not None
        self.assertIs(live.current("alice"), share)
        self.assertEqual(share.location.live_until_ms, share.live_until_ms)
        self.assertIsNone(live.current("bob"))
        live.forget("alice", "live-1")
        self.assertIsNone(live.current("alice"))
        # An ordinary location starts nothing.
        plain = raw_message(json_bytes({"version": "v1", "kind": "tao-silence-message", "client_message_id": "p", "text": "x", "location": {"latitude": 1, "longitude": 2}}))
        plain_decoded = decode_plaintext(plain.plaintext)
        assert plain_decoded is not None
        self.assertIsNone(live.started(Chat(plain, plain_decoded)))


if __name__ == "__main__":
    unittest.main()
