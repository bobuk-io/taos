from __future__ import annotations

import asyncio
import json
import unittest
import uuid
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import replace
from typing import Any
from unittest.mock import AsyncMock, patch

from tao_bot import Bot, Call, CallEnded, CallRecord
from tao_bot.app import TaoBotMessage, decode_plaintext
from tao_bot.calls import (
    CallInfo,
    CallInviteError,
    CallManager,
    LiveKitJoin,
    SignedCallTransport,
    call_invite_plaintext,
    call_record_plaintext,
    call_record_push,
    call_record_text,
    is_call_key,
    new_call_key,
    open_call_invite,
)
from tao_bot.client import TaoBotClient, TaoBotRequestError
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import MessageEnvelope, b64encode, json_bytes
from tao_bot.token_client import TaoBotTokenClient

JOIN = LiveKitJoin(url="ws://lk", room="call-x", identity="a:d", token="t", expires_at=0)


def call_info(**fields: Any) -> CallInfo:
    values: dict[str, Any] = {
        "call_id": "call-1",
        "media": "audio",
        "state": "ringing",
        "caller_account_id": "caller",
        "caller_device_id": "caller-phone",
        "callee_account_id": "bot",
        "created_at_ms": 1_000,
        "revision": 1,
        "ring_expires_at_ms": 61_000,
    }
    values.update(fields)
    return CallInfo(**values)


def sealed_invite(
    caller: AccountKeys, callee: AccountKeys, call_id: str, key: str, *, device: str = "phone"
) -> MessageEnvelope:
    return caller.message_envelope(
        sender_device_id=device,
        recipient_account_id=callee.account_id,
        recipient_encryption_public_key=callee.encryption_public_key,
        plaintext=call_invite_plaintext(call_id, key),
    )


class InviteTests(unittest.TestCase):
    def setUp(self) -> None:
        self.caller, self.callee = AccountKeys.generate(), AccountKeys.generate()
        self.key = new_call_key()
        self.call = call_info(
            caller_account_id=self.caller.account_id,
            caller_device_id="phone",
            callee_account_id=self.callee.account_id,
            invite=sealed_invite(self.caller, self.callee, "call-1", self.key),
        )

    def test_a_key_is_32_bytes_of_unpadded_base64url(self) -> None:
        key = new_call_key()
        self.assertEqual(len(key), 43)
        self.assertTrue(is_call_key(key))
        self.assertFalse(is_call_key(key + "="))
        self.assertFalse(is_call_key(b64encode(b"x" * 31)))
        self.assertFalse(is_call_key(None))

    def test_the_invite_opens_to_its_key(self) -> None:
        invite = self.call.invite
        assert invite is not None
        plaintext = self.callee.decrypt_from_payload(
            invite
        )
        self.assertEqual(
            json.loads(plaintext),
            {
                "version": "v1",
                "kind": "tao-silence-call",
                "call_id": "call-1",
                "media": "audio",
                "key": self.key,
            },
        )
        # An invite is no chat message: it carries no deletion keys.
        self.assertIsNone(invite.client_message_id)
        self.assertEqual(
            open_call_invite(self.callee, self.call, self.caller.signing_public_key), self.key
        )

    def test_an_invite_for_another_call_or_from_someone_else_is_refused(self) -> None:
        other_call = sealed_invite(self.caller, self.callee, "call-2", self.key)
        stranger = AccountKeys.generate()
        forged = replace(
            sealed_invite(stranger, self.callee, "call-1", self.key),
            sender_account_id=self.caller.account_id,
        )
        refusals = {
            "names another call": (replace(self.call, invite=other_call), self.caller),
            "from another device": (replace(self.call, caller_device_id="mac"), self.caller),
            "signed by another key": (replace(self.call, invite=forged), self.caller),
            "a key that is not the caller's": (self.call, stranger),
            "no invite": (replace(self.call, invite=None), self.caller),
        }
        for name, (call, signer) in refusals.items():
            with self.subTest(name), self.assertRaises(CallInviteError):
                open_call_invite(self.callee, call, signer.signing_public_key)

    def test_an_invite_must_carry_a_proper_key_and_kind(self) -> None:
        for plaintext in (
            call_invite_plaintext("call-1", "short"),
            json_bytes({"version": "v1", "kind": "tao-silence-message", "call_id": "call-1"}),
            call_invite_plaintext("call-1", self.key, media="video"),
        ):
            invite = self.caller.message_envelope(
                sender_device_id="phone",
                recipient_account_id=self.callee.account_id,
                recipient_encryption_public_key=self.callee.encryption_public_key,
                plaintext=plaintext,
            )
            with self.subTest(plaintext=plaintext), self.assertRaises(CallInviteError):
                open_call_invite(
                    self.callee, replace(self.call, invite=invite), self.caller.signing_public_key
                )

    def test_the_call_object_parses(self) -> None:
        invite = self.call.invite
        assert invite is not None
        payload = {
            "call_id": "call-1",
            "media": "audio",
            "state": "ended",
            "caller_account_id": "a",
            "caller_device_id": "phone",
            "callee_account_id": "b",
            "created_at_ms": 1_000,
            "answered_at_ms": 4_000,
            "answered_device_id": "mac",
            "ended_at_ms": 208_000,
            "end_reason": "hangup",
            "ended_by_account_id": "a",
            "revision": 17,
            "invite": json.loads(invite.as_json()),
        }
        info = CallInfo.from_payload(payload)
        assert info is not None
        self.assertEqual(info.invite, invite)
        self.assertEqual(info.outcome, "answered")
        self.assertEqual(info.duration_ms, 204_000)
        unanswered = CallInfo.from_payload(
            {**payload, "answered_at_ms": None, "end_reason": "cancelled"}
        )
        assert unanswered is not None
        self.assertEqual((unanswered.outcome, unanswered.duration_ms), ("cancelled", None))
        self.assertIsNone(call_info().outcome)
        for broken in (None, [], {**payload, "revision": "17"}, {**payload, "call_id": ""}):
            with self.subTest(broken=broken):
                self.assertIsNone(CallInfo.from_payload(broken))


class FakeSocket:
    def __init__(self, frames: list[Any]) -> None:
        self.frames = frames

    async def __aenter__(self) -> FakeSocket:
        return self

    async def __aexit__(self, *_: Any) -> None:
        return None

    def __aiter__(self) -> Any:
        async def frames() -> Any:
            for frame in self.frames:
                yield frame

        return frames()


class LiveSocketTests(unittest.TestCase):
    def frames(self) -> list[Any]:
        keys = AccountKeys.generate()
        envelope = keys.message_envelope(
            sender_device_id="phone",
            recipient_account_id="bot",
            recipient_encryption_public_key=keys.encryption_public_key,
            plaintext=b"hello",
        )
        call = {
            "call_id": "call-1",
            "media": "audio",
            "state": "ringing",
            "caller_account_id": keys.account_id,
            "caller_device_id": "phone",
            "callee_account_id": "bot",
            "created_at_ms": 1,
            "revision": 3,
        }
        return [
            json.dumps({"type": "call", "call": call}),
            envelope.as_json().decode(),
            json.dumps({"type": "something-new", "data": 1}),
            json.dumps({"type": "call", "call": {"call_id": "broken"}}),
            b"binary",
        ]

    def read(self, method: str) -> tuple[list[Any], list[str]]:
        client = TaoBotClient("https://tao.example", AccountKeys.generate(), "bot-device")
        urls: list[str] = []
        signed_paths: list[str] = []
        sign_request = client.keys.sign_request

        def connect(url: str, **_: Any) -> FakeSocket:
            urls.append(url)
            return FakeSocket(self.frames())

        def sign(**fields: Any) -> Any:
            signed_paths.append(fields["path"])
            return sign_request(**fields)

        async def collect() -> list[Any]:
            if method == "deliveries":
                return [item async for item in client.live_deliveries(calls=True)]
            return [item async for item in client.live_envelopes()]

        with (
            patch("tao_bot.client.websockets.connect", connect),
            patch.object(client.keys, "sign_request", sign),
        ):
            items = asyncio.run(collect())
        self.assertEqual(signed_paths, ["/v1/live/bot-device"])
        return items, urls

    def test_call_frames_are_calls_and_envelopes_stay_envelopes(self) -> None:
        items, urls = self.read("deliveries")
        self.assertEqual(urls, ["wss://tao.example/v1/live/bot-device?calls=1"])
        self.assertEqual([type(item) for item in items], [CallInfo, MessageEnvelope])
        self.assertEqual(items[0].revision, 3)

    def test_live_envelopes_skips_every_typed_frame(self) -> None:
        items, urls = self.read("envelopes")
        self.assertEqual(urls, ["wss://tao.example/v1/live/bot-device"])
        self.assertEqual([type(item) for item in items], [MessageEnvelope])


class RecordingClient(TaoBotClient):
    def __init__(self) -> None:
        super().__init__("http://127.0.0.1:1033", AccountKeys.generate(), "bot-device")
        self.requests: list[tuple[str, str, Any, bool]] = []

    async def _request(
        self, *, method: str, path: str, body: bytes, signed: bool, query: str = ""
    ) -> dict[str, Any]:
        self.requests.append((method, path, json.loads(body) if body else None, signed))
        return {}


class ClientRouteTests(unittest.TestCase):
    def test_signed_call_routes(self) -> None:
        client = RecordingClient()
        invite = sealed_invite(client.keys, AccountKeys.generate(), "call-1", new_call_key())

        async def run() -> None:
            await client.start_call("call-1", invite)
            await client.answer_call("call-1")
            await client.end_call("call-1", "busy")
            await client.calls()

        asyncio.run(run())
        self.assertEqual(
            client.requests,
            [
                (
                    "POST",
                    "/v1/calls",
                    {"call_id": "call-1", "media": "audio", "invite": json.loads(invite.as_json())},
                    True,
                ),
                ("POST", "/v1/calls/call-1/answer", {}, True),
                ("POST", "/v1/calls/call-1/end", {"reason": "busy"}, True),
                ("GET", "/v1/calls", None, True),
            ],
        )
        with self.assertRaises(ValueError):
            asyncio.run(client.end_call("not/a call", "hangup"))

    def test_token_call_routes(self) -> None:
        client = TaoBotTokenClient("https://tao.example", "bot-token")
        client._request = AsyncMock(return_value={})  # type: ignore[method-assign]

        async def run() -> None:
            await client.start_call("alice")
            await client.answer_call("call-1")
            await client.end_call("call-1", "declined")
            await client.calls(after=17, wait=25)

        asyncio.run(run())
        calls = client._request.await_args_list
        self.assertEqual(calls[0].args, ("POST", "/v1/bot-api/calls"))
        self.assertEqual(
            json.loads(calls[0].kwargs["body"]), {"recipient_account_id": "alice", "media": "audio"}
        )
        self.assertEqual(calls[1].args, ("POST", "/v1/bot-api/calls/call-1/answer"))
        self.assertEqual(calls[2].args, ("POST", "/v1/bot-api/calls/call-1/end"))
        self.assertEqual(json.loads(calls[2].kwargs["body"]), {"reason": "declined"})
        self.assertEqual(calls[3].args, ("GET", "/v1/bot-api/calls"))
        self.assertEqual(calls[3].kwargs["query"], "?after=17&wait=25.000")
        self.assertEqual(calls[3].kwargs["timeout"], 35.0)


class CallRecordTests(unittest.TestCase):
    def test_the_fallback_text_and_the_push(self) -> None:
        self.assertEqual(call_record_text("answered", 204_000), "📞 Call · 3:24")
        self.assertEqual(call_record_text("answered", 5_400), "📞 Call · 0:05")
        self.assertEqual(call_record_text("answered", 3_723_000), "📞 Call · 1:02:03")
        self.assertEqual(call_record_text("missed"), "📞 Missed call")
        self.assertEqual(call_record_text("cancelled"), "📞 Missed call")
        self.assertEqual(call_record_text("declined"), "📞 Declined call")
        self.assertEqual(call_record_text("busy"), "📞 Busy")
        self.assertEqual(call_record_text("failed"), "📞 Call failed")
        self.assertEqual(call_record_push("missed"), ("notify", "Missed call"))
        self.assertEqual(call_record_push("cancelled"), ("notify", "Missed call"))
        for outcome in ("answered", "declined", "busy", "failed"):
            self.assertEqual(call_record_push(outcome), ("suppress", None))

    def test_the_message_carries_the_call(self) -> None:
        answered = json.loads(
            call_record_plaintext(
                CallRecord("call-1", "audio", "answered", 204_000), client_message_id="m-1"
            )
        )
        self.assertEqual(
            answered,
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "client_message_id": "m-1",
                "text": "📞 Call · 3:24",
                "call": {
                    "call_id": "call-1",
                    "media": "audio",
                    "outcome": "answered",
                    "duration_ms": 204_000,
                },
            },
        )
        missed = json.loads(
            call_record_plaintext(
                CallRecord("call-1", "audio", "missed", 1_000), sync_recipient_account_id="alice"
            )
        )
        self.assertNotIn("duration_ms", missed["call"])
        self.assertEqual(missed["sync_recipient_account_id"], "alice")
        uuid.UUID(missed["client_message_id"])

    def test_a_signed_bot_writes_the_record_with_a_self_sync_copy(self) -> None:
        peer = AccountKeys.generate()

        class Client(RecordingClient):
            sent: list[MessageEnvelope]

            async def account_public(self, account_id: str) -> dict[str, Any]:
                return {"encryption_public_key": peer.encryption_public_key}

            async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
                self.sent.append(envelope)
                return {}

        client = Client()
        client.sent = []
        transport = SignedCallTransport(client, client.keys)
        asyncio.run(transport.send_record(peer.account_id, CallRecord("call-1", "audio", "missed")))
        to_peer, own = client.sent
        self.assertEqual(to_peer.recipient_account_id, peer.account_id)
        # push_preview is retired (docs/protocol.md "Messages"): the record notifies without text.
        self.assertEqual((to_peer.push_behavior, to_peer.push_preview), ("notify", None))
        self.assertEqual(own.recipient_account_id, client.keys.account_id)
        self.assertEqual((own.push_behavior, own.push_preview), ("suppress", None))
        peer_copy = json.loads(
            peer.decrypt_from_payload(to_peer)
        )
        own_copy = json.loads(
            client.keys.decrypt_from_payload(own)
        )
        self.assertEqual(peer_copy["call"]["outcome"], "missed")
        self.assertEqual(own_copy["sync_recipient_account_id"], peer.account_id)
        self.assertEqual(own_copy["client_message_id"], peer_copy["client_message_id"])
        self.assertEqual(to_peer.client_message_id, peer_copy["client_message_id"])

    def test_an_incoming_record_reaches_its_handler_and_never_the_message_handler(self) -> None:
        plaintext = call_record_plaintext(CallRecord("call-1", "audio", "declined"))
        decoded = decode_plaintext(plaintext)
        assert decoded is not None
        self.assertEqual(decoded.call_record, CallRecord("call-1", "audio", "declined"))
        message = TaoBotMessage(
            envelope=MessageEnvelope("m", "alice", "phone", "bot", 1, "", "", ""),
            plaintext=plaintext,
            sender_encryption_public_key="",
        )
        bot = Bot()
        seen: list[Any] = []
        bot.message(lambda chat: seen.append(("message", chat.text)))
        self.assertIsNone(asyncio.run(bot._handle_message(message)))
        self.assertEqual(seen, [])

        @bot.call_record
        def record(chat: Any, record: CallRecord) -> str:
            seen.append(("record", record.outcome, chat.call_record))
            return "Sorry I could not talk"

        reply = asyncio.run(bot._handle_message(message))
        self.assertEqual(seen, [("record", "declined", decoded.call_record)])
        assert isinstance(reply, bytes)
        self.assertEqual(json.loads(reply)["text"], "Sorry I could not talk")


class FakeTransport:
    """A broker for one bot (account ``bot``, device ``bot-device``) that keeps its calls."""

    account_id = "bot"
    device_id = "bot-device"

    def __init__(self, calls: list[CallInfo] | None = None) -> None:
        self.listed = calls or []
        self.revision = 100
        self.known: dict[str, CallInfo] = {}
        self.ended: list[tuple[str, str]] = []
        self.answered: list[str] = []
        self.records: list[tuple[str, CallRecord]] = []
        self.started = asyncio.Event()
        self.bad_invite = False
        self.answer_error: TaoBotRequestError | None = None

    def touch(self, info: CallInfo, **fields: Any) -> CallInfo:
        self.revision += 1
        info = replace(info, revision=self.revision, **fields)
        self.known[info.call_id] = info
        return info

    async def start(self, peer_account_id: str) -> tuple[CallInfo, LiveKitJoin, str]:
        info = self.touch(
            call_info(
                call_id=str(uuid.uuid4()),
                caller_account_id="bot",
                caller_device_id="bot-device",
                callee_account_id=peer_account_id,
            )
        )
        self.started.set()
        return info, JOIN, new_call_key()

    async def answer(self, call_id: str) -> tuple[CallInfo, LiveKitJoin, str | None]:
        if self.answer_error is not None:
            raise self.answer_error
        self.answered.append(call_id)
        info = self.known[call_id]
        return (
            self.touch(info, state="active", answered_at_ms=2_000, answered_device_id="bot-device"),
            JOIN,
            None,
        )

    async def end(self, call_id: str, reason: str) -> CallInfo:
        self.ended.append((call_id, reason))
        info = self.known.get(call_id)
        if info is None:
            raise TaoBotRequestError(404, {"error": "call not found"})
        if info.state == "ended":
            return info
        if info.state == "ringing" and reason == "hangup":
            reason = "cancelled" if info.caller_account_id == "bot" else "declined"
        elif info.state == "active" and reason != "failed":
            reason = "hangup"
        return self.touch(info, state="ended", ended_at_ms=9_000, end_reason=reason)

    async def calls(self) -> list[CallInfo]:
        for info in self.listed:
            self.known[info.call_id] = info
        return self.listed

    async def incoming_key(self, call: CallInfo) -> str:
        if self.bad_invite:
            raise CallInviteError("forged")
        return new_call_key()

    async def send_record(self, peer_account_id: str, record: CallRecord) -> None:
        self.records.append((peer_account_id, record))


def ringing_for_bot(transport: FakeTransport, call_id: str = "in-1") -> CallInfo:
    return transport.touch(call_info(call_id=call_id, caller_account_id="alice"))


@contextmanager
def offline_media() -> Iterator[None]:
    """Calls without LiveKit: joining a room does nothing, and the SDK need not be installed."""
    with patch.object(Call, "_connect", AsyncMock()), patch("tao_bot.calls._livekit"):
        yield


async def settle() -> None:
    for _ in range(20):
        await asyncio.sleep(0)


class CallManagerTests(unittest.TestCase):
    def test_without_a_handler_a_call_is_declined(self) -> None:
        async def run() -> None:
            transport = FakeTransport()
            manager = CallManager(transport)
            manager.apply(ringing_for_bot(transport))
            await settle()
            self.assertEqual(transport.ended, [("in-1", "declined")])
            self.assertEqual(manager.active, ())
            self.assertEqual(transport.records, [])

        asyncio.run(run())

    def test_a_bot_in_a_call_answers_another_busy(self) -> None:
        async def run(max_calls: int | None) -> tuple[FakeTransport, list[str]]:
            transport = FakeTransport()
            seen: list[str] = []
            release = asyncio.Event()

            async def handler(call: Call) -> None:
                seen.append(call.call_id)
                await release.wait()

            manager = CallManager(transport, handler=handler, max_calls=max_calls)
            manager.apply(ringing_for_bot(transport, "first"))
            await settle()
            manager.apply(ringing_for_bot(transport, "second"))
            await settle()
            release.set()
            await settle()
            return transport, seen

        transport, seen = asyncio.run(run(1))
        self.assertEqual(seen, ["first"])
        self.assertIn(("second", "busy"), transport.ended)
        transport, seen = asyncio.run(run(None))
        self.assertEqual(seen, ["first", "second"])
        self.assertNotIn(("second", "busy"), transport.ended)

    def test_a_handler_that_returns_declines_and_one_that_fails_fails(self) -> None:
        async def run() -> FakeTransport:
            transport = FakeTransport()

            def handler(call: Call) -> None:
                if call.call_id == "broken":
                    raise RuntimeError("oops")

            manager = CallManager(transport, handler=handler)
            with patch("builtins.print"), patch("traceback.print_exc"):
                manager.apply(ringing_for_bot(transport, "quiet"))
                await settle()
                manager.apply(ringing_for_bot(transport, "broken"))
                await settle()
            return transport

        transport = asyncio.run(run())
        self.assertEqual(transport.ended, [("quiet", "hangup"), ("broken", "failed")])
        self.assertEqual(transport.known["quiet"].end_reason, "declined")

    def test_a_call_whose_invite_does_not_open_is_refused(self) -> None:
        async def run() -> FakeTransport:
            transport = FakeTransport()
            transport.bad_invite = True
            handler = AsyncMock()
            manager = CallManager(transport, handler=handler)
            with patch("builtins.print"):
                manager.apply(ringing_for_bot(transport))
                await settle()
            handler.assert_not_awaited()
            return transport

        self.assertEqual(asyncio.run(run()).ended, [("in-1", "failed")])

    def test_answering_joins_and_the_peer_hanging_up_ends_the_call(self) -> None:
        async def run() -> None:
            transport = FakeTransport()
            answered = asyncio.Event()

            async def handler(call: Call) -> None:
                await call.answer()
                answered.set()
                await call.wait_ended()
                with self.assertRaises(CallEnded):
                    await call.answer()

            manager = CallManager(transport, handler=handler)
            with offline_media(), patch("builtins.print"):
                manager.apply(ringing_for_bot(transport))
                await asyncio.wait_for(answered.wait(), 1)
                (call,) = manager.active
                self.assertTrue(call.answered)
                self.assertEqual(transport.answered, ["in-1"])
                # A stale copy changes nothing; the caller's hangup ends it.
                manager.apply(replace(transport.known["in-1"], state="ringing", revision=1))
                self.assertEqual(call.state, "active")
                manager.apply(
                    transport.touch(
                        transport.known["in-1"], state="ended", end_reason="hangup", ended_at_ms=9_000
                    )
                )
                self.assertEqual(await call.wait_ended(), "answered")
                self.assertEqual(call.duration_ms, 7_000)
                await settle()
            self.assertEqual(transport.ended, [])
            self.assertEqual(transport.records, [])  # the caller writes the record, not the bot

        asyncio.run(run())

    def test_a_call_that_ended_or_was_answered_elsewhere_cannot_be_answered(self) -> None:
        async def answer_with(error: TaoBotRequestError) -> BaseException | None:
            transport = FakeTransport()
            transport.answer_error = error
            raised: list[BaseException] = []

            async def handler(call: Call) -> None:
                try:
                    await call.answer()
                except BaseException as failure:
                    raised.append(failure)
                    raise

            manager = CallManager(transport, handler=handler)
            with offline_media(), patch("builtins.print"), patch("traceback.print_exc"):
                manager.apply(ringing_for_bot(transport))
                await settle()
            return raised[0] if raised else None

        for code in ("call_ended", "call_answered"):
            with self.subTest(code):
                error = asyncio.run(answer_with(TaoBotRequestError(409, {"error": code})))
                self.assertIsInstance(error, CallEnded)
        # 410 is about the bot's own account, not the call: it is not taken for an ended call.
        error = asyncio.run(answer_with(TaoBotRequestError(410, {"error": "account deleted"})))
        self.assertIsInstance(error, TaoBotRequestError)

    def test_an_unanswered_call_the_bot_placed_is_written_as_missed(self) -> None:
        async def run() -> None:
            transport = FakeTransport()
            manager = CallManager(transport)
            await manager.start()

            async def broker_gives_up() -> None:
                await transport.started.wait()
                await settle()
                (info,) = transport.known.values()
                manager.apply(transport.touch(info, state="ended", end_reason="missed"))

            with offline_media(), patch("builtins.print"):
                ending = asyncio.ensure_future(broker_gives_up())
                call = await manager.place("alice")
                await ending
                await call.wait_ended()
            self.assertFalse(call.answered)
            self.assertEqual(call.outcome, "missed")
            self.assertEqual(
                transport.records, [("alice", CallRecord(call.call_id, "audio", "missed"))]
            )

        asyncio.run(run())

    def test_an_answered_call_the_bot_placed_is_written_with_its_length(self) -> None:
        async def run() -> None:
            transport = FakeTransport()
            manager = CallManager(transport)
            await manager.start()

            async def person_answers() -> None:
                await transport.started.wait()
                (info,) = transport.known.values()
                manager.apply(transport.touch(info, state="active", answered_at_ms=4_000))

            with (
                offline_media(),
                patch.object(Call, "_wait_listening", AsyncMock()),
                patch("builtins.print"),
            ):
                answering = asyncio.ensure_future(person_answers())
                call = await manager.place("alice")
                await answering
                self.assertTrue(call.answered)
                self.assertEqual(call.state, "active")
                await call.hangup()
            self.assertEqual(transport.ended, [(call.call_id, "hangup")])
            self.assertEqual(call.outcome, "answered")
            self.assertEqual(
                transport.records, [("alice", CallRecord(call.call_id, "audio", "answered", 5_000))]
            )

        asyncio.run(run())

    def test_ringing_out_gives_up_after_the_ring_timeout(self) -> None:
        async def run() -> None:
            transport = FakeTransport()
            manager = CallManager(transport)
            with offline_media(), patch("builtins.print"):
                # Nothing is placed before the manager has taken up the calls there are.
                placing = asyncio.ensure_future(manager.place("alice", ring_timeout=0.01))
                await settle()
                self.assertFalse(transport.started.is_set())
                await manager.start()
                call = await placing
            self.assertEqual(call.outcome, "cancelled")
            self.assertEqual(transport.records[0][1].outcome, "cancelled")

        asyncio.run(run())

    def test_word_of_a_call_before_its_start_answers_is_kept(self) -> None:
        async def run() -> None:
            transport = FakeTransport()
            manager = CallManager(transport)
            await manager.start()
            original_start = transport.start

            async def start(peer: str) -> tuple[CallInfo, LiveKitJoin, str]:
                info, join, key = await original_start(peer)
                # The socket tells of the call (already declined) before the start's answer.
                manager.apply(transport.touch(info, state="ended", end_reason="declined"))
                return info, join, key

            transport.start = start  # type: ignore[method-assign]
            with offline_media(), patch("builtins.print"):
                call = await manager.place("alice")
                await call.wait_ended()
            self.assertEqual(call.outcome, "declined")

        asyncio.run(run())

    def test_calls_an_earlier_run_left_behind_are_ended_at_start(self) -> None:
        async def run() -> None:
            outgoing = call_info(
                call_id="out",
                caller_account_id="bot",
                caller_device_id="bot-device",
                callee_account_id="alice",
            )
            talking = call_info(
                call_id="talk",
                state="active",
                caller_account_id="alice",
                answered_device_id="bot-device",
                answered_at_ms=2_000,
            )
            ringing = call_info(call_id="ring", caller_account_id="alice")
            transport = FakeTransport([outgoing, talking, ringing])
            manager = CallManager(transport)
            with patch("builtins.print"):
                await manager.start()
                await settle()
            self.assertTrue(manager.started)
            self.assertEqual(
                transport.ended, [("out", "hangup"), ("talk", "failed"), ("ring", "declined")]
            )
            self.assertEqual(transport.records, [("alice", CallRecord("out", "audio", "cancelled"))])

        asyncio.run(run())


class BotCallApiTests(unittest.TestCase):
    def test_the_decorator_takes_both_forms(self) -> None:
        bot = Bot()

        @bot.call
        def first(call: Call) -> None:
            return None

        self.assertIs(bot._call_handler, first)
        self.assertEqual(bot._max_calls, 1)

        @bot.call(max_calls=None)
        def second(call: Call) -> None:
            return None

        self.assertIs(bot._call_handler, second)
        self.assertIsNone(bot._max_calls)
        self.assertEqual(bot.calls, ())

    def test_without_the_sdk_nothing_rings_and_nothing_is_answered(self) -> None:
        async def run() -> FakeTransport:
            transport = FakeTransport()
            manager = CallManager(transport, handler=lambda call: call.answer())
            await manager.start()
            with patch.dict("sys.modules", {"livekit": None}), patch("builtins.print"), patch(
                "traceback.print_exc"
            ):
                with self.assertRaisesRegex(RuntimeError, "extra calls|--extra calls"):
                    await manager.place("alice")
                manager.apply(ringing_for_bot(transport))
                await settle()
            return transport

        transport = asyncio.run(run())
        self.assertFalse(transport.started.is_set())
        self.assertEqual(transport.answered, [])
        self.assertEqual(transport.ended, [("in-1", "failed")])

    def test_a_chat_without_calls_says_so(self) -> None:
        message = TaoBotMessage(
            envelope=MessageEnvelope("m", "alice", "phone", "bot", 1, "", "", ""),
            plaintext=b"call me",
            sender_encryption_public_key="",
        )
        decoded = decode_plaintext(message.plaintext)
        assert decoded is not None
        from tao_bot import Chat

        with self.assertRaises(RuntimeError):
            asyncio.run(Chat(message, decoded).call())


if __name__ == "__main__":
    unittest.main()
