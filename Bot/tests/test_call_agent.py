"""The call agent (tao_bot/call_agent.py) against a fake call: scripted frames heard through a fake
VAD, the agent's playback paced like LiveKit's audio source, its data packets and messages kept.
Also the sealed data packets (docs/protocol.md "Call data packets") and the messages of a call
(``in_call``, ``call_summary``, ``accepts_calls``)."""

from __future__ import annotations

import asyncio
import io
import json
import time
import unittest
import wave
from collections.abc import AsyncIterator, Callable
from dataclasses import replace
from types import SimpleNamespace
from typing import Any
from unittest.mock import AsyncMock, patch

import numpy as np

from tao_bot import Bot, CallEnded, CallSummary
from tao_bot.app import Attachment, TaoBotMessage, decode_plaintext, message_plaintext
from tao_bot.call_agent import (
    AmbientSound,
    Artifact,
    BatchSpeechToText,
    CallAgent,
    CallAgentSettings,
    CallLine,
    CallTranscript,
    CallTurn,
    EnergyVAD,
    Resampler,
    ScriptedSTT,
    SentenceChunker,
    ThinkingSound,
    ToneTTS,
    Transcript,
    artifact_label,
    cut_at_word,
    tone_pcm,
)
from tao_bot.calls import (
    Call,
    CallDataError,
    SignedCallTransport,
    TokenCallTransport,
    call_data_key,
    open_call_data,
    seal_call_data,
)
from tao_bot.client import TaoBotClient
from tao_bot.crypto import AccountKeys
from tao_bot.files import FileBlob
from tao_bot.protocol import MessageEnvelope, b64decode
from tao_bot.token_client import TaoBotTokenClient

FRAME = 960
VOICED = b"\x01" + b"\x00" * (FRAME - 1)
SILENT = b"\x00" * FRAME
THINKING_LEVEL = 1234


class MarkedVAD:
    """Hears the caller's scripted frames: a frame is speech when its first byte is 1."""

    def is_speech(self, frame: bytes, sample_rate: int) -> bool:
        return frame[:1] == b"\x01"


class FakeSource:
    def __init__(self, call: FakeCall) -> None:
        self.call = call

    @property
    def queued_duration(self) -> float:
        return max(0.0, self.call.playout_at - time.monotonic())

    async def wait_for_playout(self) -> None:
        await asyncio.sleep(max(0.0, self.call.playout_at - time.monotonic()))


class FakeCall:
    """A call that has rung for the agent: its audio comes from ``say``, its playback is paced in
    real time behind a queue of ``audio_queue_ms``, and what it sends is kept."""

    def __init__(self, *, call_id: str = "call-1", fail_answer: bool = False, peer_ready: bool = True) -> None:
        self.call_id = call_id
        self.peer_account_id = "alice"
        self.info = SimpleNamespace(answered_at_ms=1_000)
        self.audio_queue_ms = 1000
        self.source = FakeSource(self)
        self.playout_at = 0.0
        # [time it plays, pcm, dropped by a clear]
        self.frames: list[list[Any]] = []
        self.cleared: list[float] = []
        self.data_sent: list[dict[str, Any]] = []
        self.messages: list[tuple[dict[str, Any], str | None]] = []
        self.joined: list[Callable[[], Any]] = []
        self.answered = False
        self.hung_up = False
        self.duration_ms: int | None = None
        self.fail_answer = fail_answer
        self.peer_left = False
        self._peer_ready = asyncio.Event()
        if peer_ready:
            self._peer_ready.set()
        self._ended = asyncio.Event()
        self._audio: asyncio.Queue[bytes | None] = asyncio.Queue()
        self._data: asyncio.Queue[dict[str, Any] | None] = asyncio.Queue()

    @property
    def ended(self) -> bool:
        return self._ended.is_set()

    @property
    def outcome(self) -> str | None:
        return "answered" if self.ended else None

    async def answer(self) -> None:
        await asyncio.sleep(0)
        if self.fail_answer:
            self.end()
            raise CallEnded(self)  # type: ignore[arg-type]
        self.answered = True

    async def audio(self) -> AsyncIterator[Any]:
        while True:
            frame = await self._audio.get()
            if frame is None:
                return
            yield SimpleNamespace(data=frame)

    async def play_frame(self, frame: Any) -> None:
        if self.ended:
            raise CallEnded(self)  # type: ignore[arg-type]
        now = time.monotonic()
        start = max(now, self.playout_at)
        self.frames.append([start, bytes(frame.data), False])
        self.playout_at = start + 0.01
        ahead = self.playout_at - now - self.audio_queue_ms / 1000
        if ahead > 0:
            await asyncio.sleep(ahead)

    def stop_playback(self) -> None:
        now = time.monotonic()
        self.cleared.append(now)
        for frame in self.frames:
            if frame[0] > now:
                frame[2] = True
        self.playout_at = now

    async def send_data(self, payload: dict[str, Any]) -> bool:
        self.data_sent.append(dict(payload))
        return True

    async def data(self) -> AsyncIterator[dict[str, Any]]:
        while True:
            packet = await self._data.get()
            if packet is None:
                return
            yield packet

    def on_peer_joined(self, callback: Callable[[], Any]) -> None:
        self.joined.append(callback)

    async def wait_peer_ready(self, timeout: float) -> bool:
        """As ``Call.wait_peer_ready``: ``peer_joins`` makes it true, ``peer_leaves`` false again."""
        ended = asyncio.create_task(self._ended.wait())
        ready = asyncio.create_task(self._peer_ready.wait())
        try:
            await asyncio.wait({ended, ready}, timeout=max(0.0, timeout), return_when=asyncio.FIRST_COMPLETED)
            if self.ended:
                raise CallEnded(self)  # type: ignore[arg-type]
            return self._peer_ready.is_set()
        finally:
            ended.cancel()
            ready.cancel()

    async def send_message(
        self, plaintext: bytes, *, push_behavior: str | None = "suppress", push_preview: str | None = None
    ) -> None:
        self.messages.append((json.loads(plaintext), push_behavior))

    async def publish_attachment(self, attachment: Attachment) -> Attachment:
        blob = FileBlob("0" * 32, "A" * 43, "f" * 64, len(attachment.data or b""))
        return replace(attachment, data=None, blob=blob)

    async def hangup(self) -> None:
        self.hung_up = True
        self.end()

    def end(self) -> None:
        if not self.ended:
            self.duration_ms = 5_000
            self._ended.set()
            self._audio.put_nowait(None)
            self._data.put_nowait(None)

    async def wait_ended(self) -> str:
        await self._ended.wait()
        return "answered"

    # The test's side.

    def peer_joins(self) -> None:
        self.peer_left = False
        for callback in self.joined:
            callback()
        self._peer_ready.set()

    def peer_leaves(self) -> None:
        self.peer_left = True
        self._peer_ready.clear()

    async def say(self, voiced_ms: int = 0, silent_ms: int = 0) -> None:
        """The caller talks for ``voiced_ms``, then is silent for ``silent_ms``, in real time."""
        for frame in [VOICED] * (voiced_ms // 10) + [SILENT] * (silent_ms // 10):
            self._audio.put_nowait(frame)
            await asyncio.sleep(0.01)

    def tap(self, turn: int) -> None:
        self._data.put_nowait({"seq": 1, "type": "interrupt", "turn": turn})

    def signals(self, kind: str | None = None) -> list[dict[str, Any]]:
        return [packet for packet in self.data_sent if kind is None or packet["type"] == kind]

    def states(self) -> list[str]:
        return [packet["state"] for packet in self.signals("state")]

    def heard(self) -> list[bytes]:
        return [pcm for _, pcm, dropped in self.frames if not dropped]


def thinking(pcm: bytes) -> bool:
    samples = np.frombuffer(pcm, dtype="<i2")
    return bool(len(samples)) and bool(np.all(samples == samples[0])) and abs(int(samples[0])) > 100


def level(pcm: bytes) -> float:
    return float(np.sqrt(np.mean(np.frombuffer(pcm, dtype="<i2").astype(np.float64) ** 2)))


def settings(**fields: Any) -> CallAgentSettings:
    fields.setdefault("thinking_sound", None)
    return CallAgentSettings(**fields)


async def until(condition: Callable[[], Any], seconds: float = 5.0) -> None:
    deadline = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > deadline:
            raise AssertionError("timed out waiting")
        await asyncio.sleep(0.01)


class Recorder:
    """A reply hook that records its turns and speaks/shows what a script says."""

    def __init__(self, script: Callable[[CallTurn], AsyncIterator[Any]]) -> None:
        self.script = script
        self.turns: list[CallTurn] = []
        self.ended: list[tuple[int, str, bool]] = []

    def __call__(self, turn: CallTurn) -> AsyncIterator[Any]:
        self.turns.append(turn)
        return self.script(turn)

    def on_turn_end(self, turn: CallTurn, spoken: str, interrupted: bool) -> None:
        self.ended.append((turn.turn_id, spoken, interrupted))


class SealedDataTests(unittest.TestCase):
    KEY = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    CALL_ID = "0b9a6f2e-4f7c-4d1a-9a57-2f1d3c4b5a69"
    SENDER = "BotAccountId:bot-device"
    PACKET = (
        "ARAREhMUFRYXGBkaG9tn37JclpTFBf_XEUfE15JIqq0vm4GbGi2NHhP2EfYkdYtEJB6I95lZSYDC_HaYcFHnrxzEZGryX"
        "WUvJGRxWwx9cl9WXA"
    )

    def test_the_vector_of_the_protocol_byte_for_byte(self) -> None:
        self.assertEqual(
            call_data_key(self.KEY, self.CALL_ID).hex(),
            "6d7c5f29e9d61892d294f6ffc94de0806747f2815dad1e8ecce83210b003f653",
        )
        packet = seal_call_data(
            self.KEY,
            self.CALL_ID,
            self.SENDER,
            {"type": "state", "state": "listening", "turn": 0},
            1,
            nonce=bytes.fromhex("101112131415161718191a1b"),
        )
        self.assertEqual(packet, b64decode(self.PACKET))
        self.assertEqual(len(packet), 82)
        self.assertEqual(
            open_call_data(self.KEY, self.CALL_ID, self.SENDER, packet),
            {"seq": 1, "type": "state", "state": "listening", "turn": 0},
        )

    def test_a_packet_opens_only_for_its_call_its_sender_and_once(self) -> None:
        packet = b64decode(self.PACKET)
        other_key = "AQECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        refusals = {
            "another call": lambda: open_call_data(self.KEY, "another-call", self.SENDER, packet),
            "another sender": lambda: open_call_data(self.KEY, self.CALL_ID, "Other:device", packet),
            "a replayed seq": lambda: open_call_data(
                self.KEY, self.CALL_ID, self.SENDER, packet, after_seq=1
            ),
            "another version": lambda: open_call_data(
                self.KEY, self.CALL_ID, self.SENDER, b"\x02" + packet[1:]
            ),
            "another key": lambda: open_call_data(other_key, self.CALL_ID, self.SENDER, packet),
            "a flipped bit": lambda: open_call_data(
                self.KEY, self.CALL_ID, self.SENDER, packet[:-1] + bytes([packet[-1] ^ 1])
            ),
            "too short": lambda: open_call_data(self.KEY, self.CALL_ID, self.SENDER, packet[:20]),
        }
        for name, attempt in refusals.items():
            with self.subTest(name), self.assertRaises(CallDataError):
                attempt()

    def test_fresh_packets_differ_and_stay_small(self) -> None:
        payload = {"type": "caption", "role": "agent", "turn": 3, "text": "Привет " * 70}
        first = seal_call_data(self.KEY, self.CALL_ID, self.SENDER, payload, 2)
        second = seal_call_data(self.KEY, self.CALL_ID, self.SENDER, payload, 2)
        self.assertNotEqual(first, second)
        self.assertLess(len(first), 4096)
        self.assertNotIn("Привет".encode(), first)
        with self.assertRaises(ValueError):
            seal_call_data(self.KEY, self.CALL_ID, self.SENDER, {"type": "x", "text": "a" * 5000}, 3)


class CallDataTests(unittest.TestCase):
    def test_the_call_opens_only_its_peers_packets_in_order(self) -> None:
        key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

        async def run() -> list[dict[str, Any]]:
            manager = SimpleNamespace(transport=SimpleNamespace(device_id="bot-device"))
            info = SimpleNamespace(call_id="c1", state="active", answered_at_ms=1, revision=1)
            call = Call(manager, direction="incoming", peer_account_id="alice", info=info, key=key)  # type: ignore[arg-type]

            def packet(identity: str, seq: int, *, sealed_as: str | None = None, topic: str = "tao.call",
                       with_key: str = key) -> Any:
                data = seal_call_data(with_key, "c1", sealed_as or identity, {"type": "interrupt", "turn": seq}, seq)
                return SimpleNamespace(data=data, topic=topic, participant=SimpleNamespace(identity=identity))

            call._on_data_received(packet("alice:phone", 1))
            call._on_data_received(packet("alice:phone", 1))  # a replay
            call._on_data_received(packet("mallory:x", 2))  # not the peer
            call._on_data_received(packet("alice:phone", 2, sealed_as="alice:mac"))  # sealed for another
            call._on_data_received(packet("alice:phone", 3, topic="other"))
            call._on_data_received(packet("alice:phone", 4, with_key=new_key()))
            call._on_data_received(packet("alice:phone", 5))
            reader = call.data()
            return [await anext(reader), await anext(reader)]

        from tao_bot.calls import new_call_key as new_key

        packets = asyncio.run(run())
        self.assertEqual([item["seq"] for item in packets], [1, 5])


class PeerReadyTests(unittest.TestCase):
    """``Call.wait_peer_ready`` and ``on_peer_joined`` against the room's events, in the orders a real
    LiveKit sends them: the subscription comes before the caller is in the room."""

    JOINED, ACTIVE = 1, 2

    def in_a_room(self, scenario: Callable[[Call, dict[str, Any], list[str]], Any]) -> None:
        sdk = SimpleNamespace(ParticipantState=SimpleNamespace(PARTICIPANT_STATE_ACTIVE=self.ACTIVE),
                              TrackKind=SimpleNamespace(KIND_AUDIO=1))

        async def run() -> None:
            manager = SimpleNamespace(transport=SimpleNamespace(device_id="bot-device"), spawn=asyncio.ensure_future)
            info = SimpleNamespace(call_id="c1", state="active", answered_at_ms=1, revision=1)
            call = Call(manager, direction="incoming", peer_account_id="alice", info=info, key="k")  # type: ignore[arg-type]
            present: dict[str, Any] = {}
            call.room = SimpleNamespace(remote_participants=present)  # type: ignore[assignment]
            told: list[str] = []
            call.on_peer_joined(lambda: told.append("joined"))
            await scenario(call, present, told)
            if call._peer_gone is not None:
                call._peer_gone.cancel()

        with patch("tao_bot.calls._livekit", return_value=sdk):
            asyncio.run(run())

    def participant(self, state: int, identity: str = "alice:phone", sid: str = "PA_1") -> Any:
        return SimpleNamespace(identity=identity, state=state, sid=sid, track_publications={})

    def test_a_subscription_alone_is_not_a_caller_in_the_room(self) -> None:
        async def scenario(call: Call, present: dict[str, Any], told: list[str]) -> None:
            call._on_local_track_subscribed(None)
            present["mallory:x"] = stranger = self.participant(self.ACTIVE, "mallory:x", "PA_2")
            call._on_participant_connected(stranger)
            self.assertFalse(await call.wait_peer_ready(0.05))
            self.assertEqual((told, call.peer_left), ([], False))
            waiting = asyncio.create_task(call.wait_peer_ready(5))
            await asyncio.sleep(0.02)
            present["alice:phone"] = alice = self.participant(self.ACTIVE)
            call._on_participant_connected(alice)
            call._on_participant_active(alice)
            self.assertTrue(await waiting)
            self.assertEqual(told, ["joined"], "one join is told once")

        self.in_a_room(scenario)

    def test_a_caller_listed_before_its_connection_is_up_counts_once_it_is(self) -> None:
        async def scenario(call: Call, present: dict[str, Any], told: list[str]) -> None:
            present["alice:phone"] = alice = self.participant(self.JOINED)
            call._on_local_track_subscribed(None)
            call._on_participant_connected(alice)
            self.assertFalse(await call.wait_peer_ready(0.05))
            self.assertEqual(told, [])
            alice.state = self.ACTIVE
            call._on_participant_active(alice)  # LiveKit says no "connected" for one it listed
            self.assertTrue(await call.wait_peer_ready(0))
            self.assertEqual(told, ["joined"])

        self.in_a_room(scenario)

    def test_the_callers_microphone_is_enough(self) -> None:
        async def scenario(call: Call, present: dict[str, Any], told: list[str]) -> None:
            present["alice:phone"] = alice = self.participant(self.JOINED)
            call._on_track_subscribed(SimpleNamespace(kind=1), None, alice)
            self.assertTrue(await call.wait_peer_ready(0))
            self.assertEqual((told, call.peer_identity), (["joined"], "alice:phone"))

        self.in_a_room(scenario)

    def test_leaving_and_ending_end_the_wait(self) -> None:
        async def scenario(call: Call, present: dict[str, Any], told: list[str]) -> None:
            present["alice:phone"] = alice = self.participant(self.ACTIVE)
            call._on_participant_connected(alice)
            del present["alice:phone"]
            call._on_participant_disconnected(alice)
            call._on_local_track_subscribed(None)
            self.assertFalse(await call.wait_peer_ready(0.05))
            self.assertTrue(call.peer_left)
            # It comes back: told again.
            present["alice:phone"] = again = self.participant(self.ACTIVE, sid="PA_3")
            call._on_participant_connected(again)
            self.assertTrue(await call.wait_peer_ready(0))
            self.assertEqual((told, call.peer_left), (["joined", "joined"], False))
            present.clear()
            waiting = asyncio.create_task(call.wait_peer_ready(5))
            await asyncio.sleep(0.02)
            call._ended.set()
            with self.assertRaises(CallEnded):
                await asyncio.wait_for(waiting, 1)

        self.in_a_room(scenario)


class ChunkerTests(unittest.TestCase):
    def chunks(self, *deltas: str) -> list[str]:
        chunker = SentenceChunker()
        out: list[str] = []
        for delta in deltas:
            out += chunker.feed(delta)
        return out + chunker.flush()

    def test_sentences_end_at_marks_followed_by_space(self) -> None:
        self.assertEqual(
            self.chunks("It costs 3.5 dollars today", ". Is that fine? Yes!", " Ok"),
            ["It costs 3.5 dollars today.", "Is that fine?", "Yes! Ok"],
        )

    def test_the_first_chunk_may_end_at_a_clause_and_later_ones_do_not(self) -> None:
        self.assertEqual(
            self.chunks("Well, this is the first clause of the answer, and then, more of it comes. "),
            ["Well, this is the first clause of the answer,", "and then, more of it comes."],
        )

    def test_a_long_run_is_cut_at_a_space(self) -> None:
        text = "word " * 100
        chunks = self.chunks(text)
        self.assertTrue(all(len(chunk) <= 300 for chunk in chunks))
        self.assertEqual(" ".join(chunks).split(), text.split())

    def test_newlines_and_other_scripts(self) -> None:
        self.assertEqual(self.chunks("第一句话说完了很长。第二句", "\n"), ["第一句话说完了很长。第二句"])
        self.assertEqual(self.chunks("A first line here\nand the second"), ["A first line here", "and the second"])


class AdapterTests(unittest.TestCase):
    def test_batch_stt_takes_the_utterance_at_commit_as_wav(self) -> None:
        received: list[bytes] = []

        async def transcribe(wav: bytes) -> str:
            received.append(wav)
            return "hello"

        async def run() -> tuple[Transcript, Transcript]:
            stream = await BatchSpeechToText(transcribe, sample_rate=16_000).open(None)  # type: ignore[arg-type]
            await stream.push(b"\x01\x00" * 1600)
            pending = stream.commit()
            await stream.push(b"\x02\x00" * 800)  # the next utterance
            first = await pending
            second = await stream.commit()
            return first, second

        first, second = asyncio.run(run())
        self.assertEqual((first.text, second.text), ("hello", "hello"))
        with wave.open(io.BytesIO(received[0])) as reader:
            self.assertEqual((reader.getframerate(), reader.getnchannels(), reader.getnframes()), (16_000, 1, 1600))
        with wave.open(io.BytesIO(received[1])) as reader:
            self.assertEqual(reader.getnframes(), 800)

    def test_energy_vad_follows_the_noise_floor(self) -> None:
        vad = EnergyVAD()
        rate = 48_000
        hiss = (np.random.default_rng(1).normal(0, 30, 480)).astype("<i2").tobytes()
        tone = tone_pcm(300, 0.01, rate, 0.3)
        self.assertFalse(vad.is_speech(SILENT, rate))
        for _ in range(100):
            self.assertFalse(vad.is_speech(hiss, rate))
        self.assertTrue(vad.is_speech(tone, rate))

    def test_the_default_vad_is_webrtc_behind_the_energy_gate(self) -> None:
        from tao_bot.call_agent import WebRtcVAD, default_vad

        vad = default_vad()
        self.assertIsInstance(vad, WebRtcVAD)
        self.assertFalse(vad.is_speech(SILENT, 48_000))
        # A frame the gate calls quiet never reaches WebRTC's VAD.
        hiss = (np.random.default_rng(2).normal(0, 20, 480)).astype("<i2").tobytes()
        self.assertFalse(any(vad.is_speech(hiss, 48_000) for _ in range(50)))

    def test_resampling_keeps_the_length(self) -> None:
        pcm = tone_pcm(440, 0.5, 24_000)
        for native in (True, False):
            resampler = Resampler(24_000, 48_000)
            if not native:
                resampler._native = None
            out = b"".join(resampler.push(pcm[i : i + 4_000]) for i in range(0, len(pcm), 4_000))
            out += resampler.flush()
            self.assertAlmostEqual(len(out) / 2 / 48_000, 0.5, delta=0.02, msg=f"native {native}")

    def test_heard_text_and_labels(self) -> None:
        self.assertEqual(cut_at_word("one two three four", 0.5), "one two")
        self.assertEqual(cut_at_word("one two three four", 0.0), "")
        self.assertEqual(cut_at_word("one two three four", 1.0), "one two three four")
        image = Attachment(kind="image", filename="route.png", mime_type="image/png", data=b"x")
        self.assertEqual(artifact_label(Artifact("Here", (image,))), "route.png")
        self.assertEqual(artifact_label(Artifact("See https://maps.example.com/x")), "maps.example.com")
        self.assertEqual(artifact_label(Artifact("**Weather**\nsunny")), "Weather")


class MessageTests(unittest.TestCase):
    def test_in_call_and_call_summary_go_out_and_come_back(self) -> None:
        artifact = json.loads(message_plaintext("Look", client_message_id="a1", in_call="call-9"))
        self.assertEqual(artifact["in_call"], {"call_id": "call-9"})
        summary = json.loads(
            message_plaintext(
                "We talked",
                client_message_id="s1",
                call_summary=CallSummary("call-9", 204_000, ("a1", "a2")),
            )
        )
        self.assertEqual(
            summary["call_summary"], {"call_id": "call-9", "duration_ms": 204_000, "artifacts": ["a1", "a2"]}
        )
        self.assertNotIn("in_call", summary)
        decoded = decode_plaintext(json.dumps(artifact).encode())
        assert decoded is not None
        self.assertEqual(decoded.in_call, "call-9")
        decoded = decode_plaintext(json.dumps(summary).encode())
        assert decoded is not None
        self.assertEqual(decoded.call_summary, CallSummary("call-9", 204_000, ("a1", "a2")))
        with self.assertRaises(ValueError):
            message_plaintext("x", in_call="c", call_summary=CallSummary("c"))
        self.assertIsNone(decode_plaintext(message_plaintext("plain")).in_call)  # type: ignore[union-attr]

    def test_a_message_in_a_call_reaches_the_message_handler_with_its_call(self) -> None:
        plaintext = message_plaintext("a photo", in_call="call-9")
        message = TaoBotMessage(
            envelope=MessageEnvelope("m", "alice", "phone", "bot", 1, "", "", ""),
            plaintext=plaintext,
            sender_encryption_public_key="",
        )
        bot = Bot()
        seen: list[Any] = []
        bot.message(lambda chat: seen.append((chat.text, chat.in_call, chat.call_summary)))
        asyncio.run(bot._handle_message(message))
        self.assertEqual(seen, [("a photo", "call-9", None)])

    def test_a_signed_bot_sends_into_a_call_with_its_self_sync_copy(self) -> None:
        peer = AccountKeys.generate()

        class Client(TaoBotClient):
            sent: list[MessageEnvelope]

            async def account_public(self, account_id: str) -> dict[str, Any]:
                return {"encryption_public_key": peer.encryption_public_key}

            async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
                self.sent.append(envelope)
                return {}

        client = Client("http://127.0.0.1:1", AccountKeys.generate(), "bot-device")
        client.sent = []
        transport = SignedCallTransport(client, client.keys)
        plaintext = message_plaintext("route", client_message_id="art-1", in_call="call-9")
        asyncio.run(transport.send_message(peer.account_id, plaintext, push_behavior="suppress"))
        to_peer, own = client.sent
        self.assertEqual((to_peer.push_behavior, own.push_behavior), ("suppress", "suppress"))
        self.assertEqual(to_peer.client_message_id, "art-1")
        peer_copy = json.loads(peer.decrypt_from_payload(to_peer))
        own_copy = json.loads(client.keys.decrypt_from_payload(own))
        self.assertEqual(peer_copy["in_call"], {"call_id": "call-9"})
        self.assertEqual(own_copy["sync_recipient_account_id"], peer.account_id)
        self.assertEqual(own_copy["client_message_id"], "art-1")

    def test_a_token_bot_sends_into_a_call_through_the_bot_api(self) -> None:
        client = TaoBotTokenClient("https://tao.example", "token")
        client.send = AsyncMock(return_value={})  # type: ignore[method-assign]
        transport = TokenCallTransport(client, "bot", "bot-device")
        asyncio.run(transport.send_message("alice", b"{}", push_behavior="suppress"))
        client.send.assert_awaited_once_with("alice", b"{}", push_behavior="suppress", push_preview=None)

    def test_the_profile_says_whether_the_bot_takes_calls(self) -> None:
        bot = Bot()
        self.assertFalse(bot.accepts_calls)
        bot.call(lambda call: None)
        self.assertTrue(bot.accepts_calls)

        class Client(TaoBotClient):
            async def _request(self, *, method: str, path: str, body: bytes, signed: bool, query: str = "") -> dict[str, Any]:
                self.seen = json.loads(body)
                return {}

        client = Client("http://127.0.0.1:1", AccountKeys.generate(), "d")
        asyncio.run(client.update_account_profile("Wika", None, accepts_calls=True))
        self.assertEqual(client.seen, {"display_name": "Wika", "avatar": None, "kind": "bot", "accepts_calls": True})
        asyncio.run(client.update_account_profile("Wika", None))
        self.assertNotIn("accepts_calls", client.seen)
        token = TaoBotTokenClient("https://tao.example", "token")
        token._request = AsyncMock(return_value={})  # type: ignore[method-assign]
        asyncio.run(token.update_profile("Wika", None, accepts_calls=False))
        self.assertEqual(
            json.loads(token._request.await_args.kwargs["body"]),
            {"display_name": "Wika", "avatar": None, "accepts_calls": False},
        )


class AgentTests(unittest.TestCase):
    """The agent's turns, in real time against ``FakeCall``."""

    def run_agent(
        self,
        scenario: Callable[[FakeCall, CallAgent], Any],
        *,
        reply: Any,
        texts: list[str] = (),  # type: ignore[assignment]
        call: FakeCall | None = None,
        tts: ToneTTS | None = None,
        **options: Any,
    ) -> tuple[FakeCall, CallAgent, ScriptedSTT, ToneTTS]:
        call = call or FakeCall()
        stt = ScriptedSTT(list(texts), sample_rate=48_000)
        tts = tts or ToneTTS(sample_rate=48_000)
        agent_settings = options.pop("settings", settings())
        agent = CallAgent(stt=stt, reply=reply, tts=tts, vad=MarkedVAD, settings=agent_settings, **options)

        async def run() -> None:
            task = asyncio.create_task(agent(call))
            try:
                await scenario(call, agent)
            finally:
                call.end()
                await asyncio.wait_for(task, 10)

        asyncio.run(run())
        return call, agent, stt, tts

    def test_a_turn_from_speech_to_speech_with_an_artifact_and_a_summary(self) -> None:
        async def script(turn: CallTurn) -> AsyncIterator[Any]:
            yield "Sunny at 500 Hz for 0.3 s. "
            yield Artifact("**Forecast**\nhttps://weather.example/kyiv")
            yield "Bye at 600 Hz for 0.2 s."

        recorder = Recorder(script)
        summaries: list[CallTranscript] = []

        async def greeting(call: Any) -> str:
            return "Hello at 700 Hz for 0.3 s."

        async def summarize(transcript: CallTranscript) -> str:
            summaries.append(transcript)
            return "We talked about the weather."

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.states()[-1:] == ["listening"] and "speaking" in call.states())
            self.assertTrue(agent.session(call.call_id) is not None)
            await call.say(silent_ms=300)
            await call.say(voiced_ms=400, silent_ms=700)
            await until(lambda: len(recorder.ended) == 1)
            await until(lambda: len(call.messages) == 1)

        call, agent, stt, tts = self.run_agent(
            scenario,
            reply=recorder,
            texts=["what is the weather"],
            greeting=greeting,
            summarize=summarize,
            on_turn_end=recorder.on_turn_end,
        )
        self.assertEqual(call.audio_queue_ms, 200)
        self.assertEqual(call.signals()[0], {"type": "hello", "agent": "tao_bot/call_agent v1",
                                             "features": ["state", "caption", "interrupt"]})
        self.assertEqual(
            [(p["type"], p.get("state") or p.get("role"), p["turn"]) for p in call.signals()[1:]],
            [
                ("state", "listening", 0),
                ("state", "speaking", 0),
                ("caption", "agent", 0),
                ("state", "listening", 0),
                ("caption", "user", 1),
                ("state", "thinking", 1),
                ("state", "speaking", 1),
                ("caption", "agent", 1),
                ("caption", "agent", 1),
                ("state", "listening", 1),
            ],
        )
        self.assertEqual(call.signals("caption")[1]["text"], "what is the weather")
        self.assertEqual(tts.spoken, ["Hello at 700 Hz for 0.3 s.", "Sunny at 500 Hz for 0.3 s.", "Bye at 600 Hz for 0.2 s."])
        # 300 ms of pre-roll, the rest of the speech and 200 ms of tail went to the STT.
        self.assertEqual(stt.utterances, [(300 + 280 + 200) * 96])
        turn = recorder.turns[0]
        self.assertEqual((turn.turn_id, turn.text), (1, "what is the weather"))
        self.assertEqual(turn.history, (CallLine("agent", "Hello at 700 Hz for 0.3 s.", turn=0),))
        self.assertEqual(recorder.ended, [(1, "Sunny at 500 Hz for 0.3 s. Bye at 600 Hz for 0.2 s.", False)])
        self.assertAlmostEqual(turn.timings.eou or 0, 0.6, delta=0.15)
        self.assertIsNotNone(turn.timings.total)
        self.assertIsNotNone(turn.timings.first_audio)
        # The artifact went into the call at once, then the summary after it.
        (artifact, artifact_push), (summary, summary_push) = call.messages
        self.assertEqual((artifact_push, summary_push), ("suppress", "suppress"))
        self.assertEqual(artifact["in_call"], {"call_id": "call-1"})
        self.assertEqual(artifact["text"], "**Forecast**\nhttps://weather.example/kyiv")
        self.assertIsNone(artifact["thread_root_id"])
        self.assertEqual(summary["text"], "We talked about the weather.")
        self.assertEqual(
            summary["call_summary"],
            {"call_id": "call-1", "duration_ms": 5_000, "artifacts": [artifact["client_message_id"]]},
        )
        self.assertEqual(summaries[0].artifacts[0].label, "weather.example")
        self.assertEqual([line.role for line in summaries[0].lines], ["agent", "user", "agent"])
        self.assertIsNone(agent.session(call.call_id))

    def test_talking_over_the_agent_ducks_it_and_then_cuts_it(self) -> None:
        async def script(turn: CallTurn) -> AsyncIterator[str]:
            if turn.text == "first":
                yield "A long one at 500 Hz for 4 s. And more after it."
            else:
                yield "Short at 600 Hz for 0.2 s."

        recorder = Recorder(script)

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: "speaking" in call.states())
            await asyncio.sleep(0.6)
            # A short "mm-hm": ducked, then back to full, and not a turn.
            await call.say(voiced_ms=200, silent_ms=800)
            self.assertEqual(call.cleared, [])
            await asyncio.sleep(0.3)
            # Talking over it: cut.
            cut_from = time.monotonic()
            await call.say(voiced_ms=450)
            await until(lambda: call.cleared)
            self.assertLess(call.cleared[0] - cut_from, 0.6)
            await call.say(voiced_ms=100, silent_ms=700)
            await until(lambda: len(recorder.ended) == 2)

        call, agent, stt, tts = self.run_agent(
            scenario, reply=recorder, texts=["first", "mm-hm", "second"], on_turn_end=recorder.on_turn_end
        )
        levels = [level(pcm) for _, pcm, _ in call.frames]
        self.assertGreater(max(levels), 6_000)
        self.assertTrue(any(1_000 < value < 2_500 for value in levels), "never ducked")
        interrupted = [p for p in call.signals("caption") if p.get("interrupted")]
        self.assertEqual(len(interrupted), 1)
        self.assertTrue(interrupted[0]["text"].endswith("…"))
        (first_id, first_heard, first_cut), (second_id, _, second_cut) = recorder.ended
        self.assertEqual((first_id, first_cut, second_id, second_cut), (1, True, 2, False))
        self.assertTrue(first_heard.startswith("A long") and first_heard.endswith("…"), first_heard)
        self.assertLess(len(first_heard), len("A long one at 500 Hz for 4 s."))
        # The "mm-hm" was committed but never answered; the cut's words were the next turn.
        self.assertEqual([turn.text for turn in recorder.turns], ["first", "second"])
        self.assertEqual(recorder.turns[1].history[-1], CallLine("agent", first_heard, True, 1))
        # What was queued at the cut never played.
        self.assertTrue(any(dropped for _, _, dropped in call.frames))

    def test_talking_on_while_the_agent_thinks_makes_one_turn(self) -> None:
        release = asyncio.Event()

        async def script(turn: CallTurn) -> AsyncIterator[str]:
            if turn.text == "first part":
                await release.wait()
            yield "Answer at 500 Hz for 0.2 s."

        recorder = Recorder(script)

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: "thinking" in call.states())
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: len(recorder.ended) == 1)

        call, agent, stt, tts = self.run_agent(
            scenario, reply=recorder, texts=["first part", "second part"], on_turn_end=recorder.on_turn_end
        )
        self.assertEqual(
            [(turn.turn_id, turn.text) for turn in recorder.turns],
            [(1, "first part"), (1, "first part second part")],
        )
        self.assertEqual(recorder.ended, [(1, "Answer at 500 Hz for 0.2 s.", False)])
        self.assertEqual([p["text"] for p in call.signals("caption") if p["role"] == "user"],
                         ["first part", "first part second part"])

    def test_the_thinking_sound_fills_a_late_answer_and_stops_for_speech(self) -> None:
        sound = ThinkingSound(np.full(4_800, THINKING_LEVEL, "<i2").tobytes(), after_ms=900)

        async def script(turn: CallTurn) -> AsyncIterator[str]:
            yield "Late at 500 Hz for 0.3 s."

        spoke: list[float] = []

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300)
            spoke.append(time.monotonic())
            await call.say(silent_ms=700)
            await until(lambda: "speaking" in call.states(), 6)
            await asyncio.sleep(0.5)

        call, agent, stt, tts = self.run_agent(
            scenario,
            reply=Recorder(script),
            texts=["question"],
            tts=ToneTTS(sample_rate=48_000, delay_s=1.2),
            settings=settings(thinking_sound=sound),
        )
        kinds = ["think" if thinking(pcm) else "speech" for _, pcm, _ in call.frames]
        self.assertIn("think", kinds)
        first_speech = kinds.index("speech")
        self.assertEqual(set(kinds[:first_speech]), {"think"})
        self.assertNotIn("think", kinds[first_speech:])
        # It started about 0.9 s after the end of speech, and what was queued of it went for speech.
        self.assertAlmostEqual(call.frames[0][0] - spoke[0], 0.9, delta=0.15)
        self.assertTrue(call.cleared)
        self.assertLessEqual(call.cleared[0], call.frames[first_speech][0] + 0.001)

    def test_the_ambient_sound_plays_under_the_whole_call(self) -> None:
        bed_level = 200
        bed = AmbientSound(np.full(4_800, bed_level, "<i2").tobytes(), fade_in_ms=0)

        async def script(turn: CallTurn) -> AsyncIterator[str]:
            yield "Answer at 500 Hz for 0.4 s."

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await asyncio.sleep(0.3)
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: "speaking" in call.states(), 6)
            await asyncio.sleep(0.9)

        call, agent, stt, tts = self.run_agent(
            scenario, reply=Recorder(script), texts=["question"], settings=settings(ambience=bed)
        )

        def bed_only(pcm: bytes) -> bool:
            return bool(np.all(np.frombuffer(pcm, dtype="<i2") == bed_level))

        heard = call.heard()
        # Before anything was said, after the answer, and under the speech itself.
        self.assertTrue(bed_only(heard[0]))
        self.assertTrue(bed_only(heard[-1]))
        speech = [pcm for pcm in heard if not bed_only(pcm)]
        self.assertTrue(speech)
        mean = float(np.mean(np.frombuffer(b"".join(speech), dtype="<i2").astype(np.float64)))
        self.assertAlmostEqual(mean, bed_level, delta=40)
        # A flush before speech drops only queued ambience, never speech.
        self.assertTrue(all(bed_only(pcm) for _, pcm, dropped in call.frames if dropped))
        # The bed never stops for long: no gap of more than 100 ms between frames that played.
        played = sorted(at for at, _, dropped in call.frames if not dropped)
        self.assertLess(max(b - a for a, b in zip(played, played[1:])), 0.1)

    def test_a_random_start_thinking_sound_fades_in_somewhere_in_its_loop(self) -> None:
        sound = ThinkingSound(
            np.full(48_000, 3_000, "<i2").tobytes(), sample_rate=48_000, after_ms=300, random_start=True
        )

        async def script(turn: CallTurn) -> AsyncIterator[str]:
            yield "Late at 500 Hz for 0.2 s."

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: "speaking" in call.states(), 6)
            await asyncio.sleep(0.3)

        call, agent, stt, tts = self.run_agent(
            scenario,
            reply=Recorder(script),
            texts=["question"],
            tts=ToneTTS(sample_rate=48_000, delay_s=0.8),
            settings=settings(thinking_sound=sound),
        )
        first = np.frombuffer(call.frames[0][1], dtype="<i2").astype(np.float64)
        later = np.frombuffer(call.frames[20][1], dtype="<i2").astype(np.float64)
        # The first frame is a fifteenth of the loop's level: it fades in over 150 ms.
        self.assertAlmostEqual(float(np.mean(first)), 200, delta=5)
        self.assertEqual(float(np.mean(later)), 3_000)

    def test_the_thinking_sound_stops_when_the_caller_talks(self) -> None:
        sound = ThinkingSound(np.full(4_800, THINKING_LEVEL, "<i2").tobytes(), after_ms=300)
        release = asyncio.Event()

        async def script(turn: CallTurn) -> AsyncIterator[str]:
            if turn.text == "one":
                await release.wait()
            yield "Done at 500 Hz for 0.2 s."

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: any(thinking(pcm) for _, pcm, _ in call.frames))
            await asyncio.sleep(0.2)
            await call.say(voiced_ms=150)
            stopped = time.monotonic()
            await until(lambda: call.cleared)
            await asyncio.sleep(0.2)
            self.assertFalse(any(thinking(pcm) for at, pcm, dropped in call.frames if at > stopped and not dropped))
            await call.say(voiced_ms=150, silent_ms=700)
            await until(lambda: "speaking" in call.states())

        call, agent, stt, tts = self.run_agent(
            scenario, reply=Recorder(script), texts=["one", "two"], settings=settings(thinking_sound=sound)
        )
        self.assertEqual(tts.spoken, ["Done at 500 Hz for 0.2 s."])

    def test_a_tap_interrupts_the_agent(self) -> None:
        async def script(turn: CallTurn) -> AsyncIterator[str]:
            yield "A long one at 500 Hz for 4 s."

        recorder = Recorder(script)

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: "speaking" in call.states())
            await asyncio.sleep(0.4)
            call.tap(turn=7)  # another turn's tap: stale
            await asyncio.sleep(0.1)
            self.assertEqual(call.cleared, [])
            call.tap(turn=1)
            await until(lambda: recorder.ended)

        call, agent, stt, tts = self.run_agent(
            scenario, reply=recorder, texts=["go"], on_turn_end=recorder.on_turn_end
        )
        self.assertTrue(call.cleared)
        self.assertTrue(recorder.ended[0][2])
        self.assertEqual(call.states()[-1], "listening")

    def test_idle_the_agent_asks_then_says_goodbye_and_hangs_up(self) -> None:
        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.hung_up, 6)

        call, agent, stt, tts = self.run_agent(
            scenario,
            reply=Recorder(lambda turn: _empty()),
            settings=settings(
                idle_prompt_after_s=0.3,
                idle_hangup_after_s=0.3,
                idle_prompt="Hello at 300 Hz for 0.1 s?",
                idle_goodbye="Bye at 350 Hz for 0.1 s.",
            ),
        )
        self.assertEqual(tts.spoken, ["Hello at 300 Hz for 0.1 s?", "Bye at 350 Hz for 0.1 s."])
        self.assertEqual(call.messages, [])

    def test_at_the_limit_the_sentence_finishes_then_goodbye(self) -> None:
        async def greeting(call: Any) -> str:
            return "Hello at 700 Hz for 0.8 s. Never said at 800 Hz."

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.hung_up, 6)

        call, agent, stt, tts = self.run_agent(
            scenario,
            reply=Recorder(lambda turn: _empty()),
            greeting=greeting,
            settings=settings(max_call_s=0.3, limit_goodbye="Time at 300 Hz for 0.1 s."),
        )
        self.assertEqual(tts.spoken[0], "Hello at 700 Hz for 0.8 s.")
        self.assertEqual(tts.spoken[-1], "Time at 300 Hz for 0.1 s.")
        # The second sentence was synthesized ahead but never played: 0.8 s, then 0.1 s.
        self.assertEqual(len(call.heard()), 80 + 10)

    def test_a_slow_greeting_gives_way_to_the_fallback(self) -> None:
        async def greeting(call: Any) -> str:
            await asyncio.sleep(5)
            return "Too late"

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: "speaking" in call.states())

        call, agent, stt, tts = self.run_agent(
            scenario,
            reply=Recorder(lambda turn: _empty()),
            greeting=greeting,
            settings=settings(greeting_timeout_s=0.2, fallback_greeting="Hi at 400 Hz for 0.1 s."),
        )
        self.assertEqual(tts.spoken, ["Hi at 400 Hz for 0.1 s."])

    def greet(self, scenario: Callable[[FakeCall, CallAgent], Any], **fields: Any) -> tuple[FakeCall, ToneTTS]:
        """An agent with a greeting and a caller that is not in the room when the agent answers."""

        async def greeting(call: Any) -> str:
            return "Hello at 700 Hz for 0.1 s."

        call, _, _, tts = self.run_agent(scenario, reply=Recorder(lambda turn: _empty()), greeting=greeting,
                                         call=FakeCall(peer_ready=False), texts=["me first"], settings=settings(**fields))
        return call, tts

    def test_the_greeting_waits_for_a_slow_caller(self) -> None:
        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.answered)
            await asyncio.sleep(0.5)
            self.assertEqual((call.states(), call.frames, call.signals("caption")), (["listening"], [], []))
            call.data_sent.clear()  # nobody was there to get it
            call.peer_joins()
            await until(lambda: call.states()[-1:] == ["listening"] and "speaking" in call.states())

        call, tts = self.greet(scenario)
        self.assertEqual(tts.spoken, ["Hello at 700 Hz for 0.1 s."])
        self.assertEqual(
            [(p["type"], p.get("state") or p.get("text")) for p in call.data_sent],
            [
                ("hello", None),
                ("state", "listening"),
                ("state", "speaking"),
                ("caption", "Hello at 700 Hz for 0.1 s."),
                ("state", "listening"),
            ],
        )

    def test_a_caller_who_never_shows_is_greeted_after_the_limit(self) -> None:
        answered: list[float] = []

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.answered)
            answered.append(time.monotonic())
            await until(lambda: call.frames)

        call, tts = self.greet(scenario, greeting_peer_timeout_s=0.4)
        self.assertEqual(tts.spoken, ["Hello at 700 Hz for 0.1 s."])
        self.assertGreaterEqual(call.frames[0][0] - answered[0], 0.35)

    def test_a_caller_who_leaves_before_the_greeting_gets_none(self) -> None:
        async def leaves_the_room(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.answered)
            call.peer_leaves()
            await asyncio.sleep(0.5)

        async def hangs_up(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.answered)
            await asyncio.sleep(0.1)
            call.end()
            await asyncio.sleep(0.4)

        for scenario in (leaves_the_room, hangs_up):
            with self.subTest(scenario.__name__):
                call, tts = self.greet(scenario, greeting_peer_timeout_s=0.3)
                self.assertEqual((tts.spoken, call.frames, call.signals("caption"), call.messages), ([], [], [], []))

    def test_a_caller_who_talks_before_the_greeting_gets_none(self) -> None:
        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: call.answered)
            await call.say(voiced_ms=300)
            call.peer_joins()
            await call.say(silent_ms=700)
            await until(lambda: call.signals("caption"))

        call, tts = self.greet(scenario)
        self.assertEqual(tts.spoken, [])
        self.assertEqual(call.signals("caption")[0]["text"], "me first")

    def test_no_summary_without_words_or_artifacts_and_nothing_for_an_unanswered_call(self) -> None:
        summaries: list[Any] = []

        async def summarize(transcript: CallTranscript) -> str:
            summaries.append(transcript)
            return "summary"

        async def greeting(call: Any) -> str:
            return "Hello at 700 Hz for 0.1 s."

        async def short(call: FakeCall, agent: CallAgent) -> None:
            await until(lambda: "speaking" in call.states())

        call, *_ = self.run_agent(short, reply=Recorder(lambda turn: _empty()), greeting=greeting, summarize=summarize)
        self.assertEqual((summaries, call.messages), ([], []))

        unanswered = FakeCall(fail_answer=True)
        stt = ScriptedSTT([])
        agent = CallAgent(stt=stt, reply=Recorder(lambda turn: _empty()), tts=ToneTTS(), vad=MarkedVAD,
                          greeting=greeting, summarize=summarize, settings=settings())
        with self.assertRaises(CallEnded):
            asyncio.run(agent(unanswered))  # type: ignore[arg-type]
        self.assertEqual((stt.opened, unanswered.data_sent, unanswered.messages, summaries), (0, [], [], []))

    def test_a_big_attachment_is_uploaded_and_show_returns_the_id(self) -> None:
        big = Attachment(kind="file", filename="map.pdf", mime_type="application/pdf", data=b"x" * 300_000)
        shown: list[str] = []

        async def script(turn: CallTurn) -> AsyncIterator[str]:
            shown.append(await turn.session.show(Artifact("The map", (big,))))
            yield "Sent at 500 Hz for 0.1 s."

        async def scenario(call: FakeCall, agent: CallAgent) -> None:
            await call.say(voiced_ms=300, silent_ms=700)
            await until(lambda: call.messages)

        call, *_ = self.run_agent(scenario, reply=Recorder(script), texts=["send it"])
        message = call.messages[0][0]
        self.assertEqual(shown, [message["client_message_id"]])
        self.assertEqual(message["attachments"][0]["data"], "")
        self.assertEqual(message["attachments"][0]["blob"]["size_bytes"], 300_000)


class DemoTests(unittest.TestCase):
    def test_the_parrot_plays_back_what_it_heard_and_sums_up(self) -> None:
        from tao_bot.call_agent_demo import parrot_agent

        agent = parrot_agent()
        agent.vad = MarkedVAD
        call = FakeCall()

        async def run() -> None:
            task = asyncio.create_task(agent(call))  # type: ignore[arg-type]
            await until(lambda: call.states()[-1:] == ["listening"] and "speaking" in call.states())
            await call.say(silent_ms=300)
            await call.say(voiced_ms=500, silent_ms=700)
            await until(lambda: call.states()[-1:] == ["listening"] and len(call.signals("caption")) >= 4, 8)
            call.end()
            await asyncio.wait_for(task, 10)

        asyncio.run(run())
        heard = [p["text"] for p in call.signals("caption") if p["role"] == "user"]
        self.assertEqual(heard, ["0.9 seconds of speech"])
        # The caller's own frames came back.
        self.assertGreaterEqual(sum(1 for pcm in call.heard() if pcm == VOICED), 40)
        artifact, summary = (message for message, _ in call.messages)
        self.assertEqual(artifact["attachments"][0]["filename"], "parrot.png")
        self.assertIn("You spoke 1 times, 0.9 seconds in all.", summary["text"])
        self.assertEqual(summary["call_summary"]["artifacts"], [artifact["client_message_id"]])


async def _empty() -> AsyncIterator[str]:
    return
    yield ""


if __name__ == "__main__":
    unittest.main()
