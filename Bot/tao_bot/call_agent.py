"""A voice agent for calls to a bot (docs/python-bot-library.md "Call Agents").

``CallAgent`` answers a call and talks: a local VAD decides when the caller starts and stops
talking, a streaming speech-to-text hook transcribes each utterance, a reply hook answers it
(speech text and artifacts) and a text-to-speech hook speaks the answer, a sentence at a time
while the next one is synthesized. The caller can talk over it (barge-in); the agent sends its
turn signals to the caller's client as sealed data packets, shows artifacts on the call screen
as ``in_call`` messages, and after the call sends a ``call_summary`` message.

The library ships no speech vendor: only the hooks, the adapters (``BatchSpeechToText``) and the
fakes for tests (``ScriptedSTT``, ``ToneTTS``). It needs the calls extra (``livekit``, ``numpy``,
``webrtcvad-wheels``)."""

from __future__ import annotations

import asyncio
import inspect
import io
import math
import random
import re
import time
import traceback
import uuid
import wave
from collections import deque
from collections.abc import AsyncIterator, Awaitable, Callable, Iterable, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any, Protocol
from urllib.parse import urlparse

from .calls import (
    CHANNELS,
    FRAME_SAMPLES,
    MAX_SUMMARY_ARTIFACTS,
    SAMPLE_RATE,
    Call,
    CallEnded,
    CallSummary,
    _log,
)

if TYPE_CHECKING:
    from .app import Attachment

AGENT_NAME = "tao_bot/call_agent v1"
AGENT_FEATURES = ("state", "caption", "interrupt")
FRAME_MS = 10
FRAME_BYTES = FRAME_SAMPLES * 2
# A thinking sound with ``random_start`` fades in over this long at each pause.
THINKING_FADE_MS = 150
# A caption carries at most this many characters (docs/protocol.md "Call data packets").
CAPTION_MAX_CHARS = 500
# An artifact's attachment bigger than this goes through the broker's encrypted file store.
INLINE_ARTIFACT_BYTES = 256 * 1024
# The window in which voiced frames add up to a cut (§4.4).
CUT_WINDOW_MS = 600
# A restored gain ramps back to 1.0 over this long.
GAIN_RAMP_MS = 50
# How long the end of a call waits for artifacts still being sent and for on_turn_end hooks.
WIND_DOWN_SECONDS = 30.0
# Speech the agent guesses a sentence takes when its length is not known yet.
SPEECH_MS_PER_CHAR = 65
TICK_SECONDS = 0.1


# What flows between the library and the hooks.


@dataclass(frozen=True)
class Transcript:
    """The final text of one utterance; ``language`` when the STT knows it."""

    text: str
    language: str | None = None


@dataclass(frozen=True)
class Artifact:
    """Something the bot shows on the call screen: a message with ``text`` (markdown; buttons in
    the usual ``:::[Label|Label=>reply]`` syntax) and ``attachments`` (the library's
    ``Attachment``s). It is sent at once as an ``in_call`` message, and stays in the chat."""

    text: str = ""
    attachments: Sequence[Attachment] = ()


@dataclass(frozen=True)
class CallLine:
    """One line of a call: what the caller said (``user``) or what the caller heard of the agent
    (``agent``); ``interrupted`` when the caller cut the agent off."""

    role: str
    text: str
    interrupted: bool = False
    turn: int = 0


@dataclass(frozen=True)
class ArtifactRef:
    """An artifact sent during the call: its message's ``client_message_id`` and a label (the
    filename, a link's host or the first line of its text)."""

    client_message_id: str
    label: str


@dataclass
class TurnTimings:
    """The stages of one turn, in seconds (§4.6): ``eou`` from the end of speech to the commit,
    ``stt`` from the commit to the final text, ``first_text`` from the final text to the reply's
    first words, ``first_audio`` from the first sentence to its first audio, ``total`` from the
    end of speech to the first audio. None for a stage the turn never reached."""

    eou: float | None = None
    stt: float | None = None
    first_text: float | None = None
    first_audio: float | None = None
    total: float | None = None

    def line(self) -> str:
        def show(value: float | None) -> str:
            return "-" if value is None else f"{value:.2f}"

        return (
            f"eou {show(self.eou)} stt {show(self.stt)} first_text {show(self.first_text)} "
            f"first_audio {show(self.first_audio)} total {show(self.total)}"
        )


@dataclass
class CallTurn:
    """One utterance of the caller to answer. ``history`` is the call so far (before this turn),
    ``artifacts`` the ids of the artifacts sent so far; ``timings`` fill in as the turn runs."""

    call: Call
    turn_id: int
    text: str
    language: str | None
    history: tuple[CallLine, ...]
    artifacts: tuple[str, ...]
    started_at: float
    timings: TurnTimings
    session: CallSession


@dataclass(frozen=True)
class CallTranscript:
    """What the summary hook gets after a call: its lines and the artifacts sent during it."""

    call_id: str
    peer_account_id: str
    answered_at: float | None
    duration_ms: int | None
    lines: tuple[CallLine, ...]
    artifacts: tuple[ArtifactRef, ...]


@dataclass(frozen=True)
class ThinkingSound:
    """A sound the agent loops while the caller waits for it (§4.3): 16-bit little-endian mono
    ``pcm`` at ``sample_rate``. It starts ``after_ms`` after the caller stopped talking (or after
    the agent's last words, between sentences) when no speech is ready yet, and is cut the moment
    speech starts or the caller talks. ``volume`` scales it."""

    pcm: bytes
    sample_rate: int = SAMPLE_RATE
    after_ms: int = 800
    volume: float = 1.0
    # Each pause starts somewhere else in the loop, fading in over ``THINKING_FADE_MS`` — for a long,
    # uneven loop (a breathing) whose start should not be heard again at every pause.
    random_start: bool = False

    @classmethod
    def from_wav(
        cls, path: str | Path, *, after_ms: int = 800, volume: float = 1.0
    ) -> ThinkingSound:
        """A 16-bit PCM WAV file (mono or stereo, any rate), such as a soft breathing loop."""
        with wave.open(str(path), "rb") as reader:
            if reader.getsampwidth() != 2:
                raise ValueError("a thinking sound is a 16-bit PCM WAV file")
            channels, rate = reader.getnchannels(), reader.getframerate()
            pcm = reader.readframes(reader.getnframes())
        return cls(pcm=_mono(pcm, channels), sample_rate=rate, after_ms=after_ms, volume=volume)


@dataclass(frozen=True)
class AmbientSound:
    """A background the agent plays under the whole call (§4.3): 16-bit little-endian mono ``pcm`` at
    ``sample_rate``, looped from a random place, under the agent's speech and its thinking sound alike, so
    the caller hears it as the place the agent talks from (a café, a forest, rain). It fades in over
    ``fade_in_ms`` once the call is answered. ``volume`` scales it; a barge-in's ducking leaves it."""

    pcm: bytes
    sample_rate: int = SAMPLE_RATE
    volume: float = 1.0
    fade_in_ms: int = 2000

    @classmethod
    def from_wav(cls, path: str | Path, *, volume: float = 1.0, fade_in_ms: int = 2000) -> AmbientSound:
        """A 16-bit PCM WAV file (mono or stereo, any rate)."""
        with wave.open(str(path), "rb") as reader:
            if reader.getsampwidth() != 2:
                raise ValueError("an ambient sound is a 16-bit PCM WAV file")
            channels, rate = reader.getnchannels(), reader.getframerate()
            pcm = reader.readframes(reader.getnframes())
        return cls(pcm=_mono(pcm, channels), sample_rate=rate, volume=volume, fade_in_ms=fade_in_ms)


def guqin_cue() -> ThinkingSound:
    """The default thinking sound: G5 then C6 (the ringback's guqin notes), 120 ms each, plucked,
    at 8 % volume, every 1.5 s, starting 1.5 s into the thinking (2.1 s after the end of speech)."""
    import numpy as np

    def pluck(frequency: float, seconds: float) -> Any:
        count = int(SAMPLE_RATE * seconds)
        t = np.arange(count) / SAMPLE_RATE
        tone = np.sin(2 * np.pi * frequency * t) + 0.3 * np.sin(4 * np.pi * frequency * t)
        envelope = np.exp(-t * 18.0) * np.minimum(1.0, t / 0.004)
        return tone * envelope / 1.3

    notes = np.concatenate([pluck(783.99, 0.12), pluck(1046.5, 0.12)])
    clip = np.zeros(int(SAMPLE_RATE * 1.5))
    clip[: len(notes)] = notes
    pcm = (0.08 * 32767 * clip).astype("<i2").tobytes()
    return ThinkingSound(pcm=pcm, sample_rate=SAMPLE_RATE, after_ms=2100)


@dataclass(frozen=True)
class CallAgentSettings:
    """The agent's knobs (§4.9); the defaults are the design's."""

    speech_start_ms: int = 120
    end_of_turn_silence_ms: int = 600
    min_utterance_ms: int = 250
    max_utterance_s: float = 60.0
    preroll_ms: int = 300
    tail_ms: int = 200
    stt_timeout_s: float = 3.0
    barge_in_duck_ms: int = 150
    duck_gain: float = 0.25
    duck_release_ms: int = 300
    barge_in_cut_ms: int = 400
    source_queue_ms: int = 200
    thinking_sound: ThinkingSound | None = field(default_factory=guqin_cue)
    ambience: AmbientSound | None = None
    greeting_timeout_s: float = 2.5
    # How long after the answer the greeting waits for the caller to be in the room and hear it.
    greeting_peer_timeout_s: float = 4.0
    fallback_greeting: str | None = None
    idle_prompt_after_s: float = 60.0
    idle_hangup_after_s: float = 30.0
    idle_prompt: str | None = None
    idle_goodbye: str | None = None
    limit_goodbye: str | None = None
    max_call_s: float = 1800.0
    summary_timeout_s: float = 60.0
    signals: bool = True


# The hooks.


class VoiceActivityDetector(Protocol):
    def is_speech(self, frame: bytes, sample_rate: int) -> bool: ...


class STTStream(Protocol):
    async def push(self, pcm: bytes) -> None: ...

    def commit(self) -> Awaitable[Transcript]: ...

    async def aclose(self) -> None: ...


class SpeechToText(Protocol):
    sample_rate: int

    async def open(self, call: Call) -> STTStream: ...


class TextToSpeech(Protocol):
    sample_rate: int

    def synthesize(self, text: str) -> AsyncIterator[bytes]: ...


ReplyHook = Callable[[CallTurn], Any]
GreetingHook = Callable[[Call], Awaitable[str | None]]
SummaryHook = Callable[[CallTranscript], Awaitable[str | None]]
TurnEndHook = Callable[[CallTurn, str, bool], Any]


# Voice activity.


class EnergyVAD:
    """A frame is speech when it is louder than the line's noise floor: the 20th percentile of
    the last 3 s, plus 9 dB, and never below ``floor_dbfs``. On its own it is the fallback VAD
    (and the one for tones in tests); in front of ``WebRtcVAD`` it keeps line noise and the comfort
    noise of a muted microphone out."""

    def __init__(
        self,
        *,
        window_s: float = 3.0,
        percentile: float = 20.0,
        margin_db: float = 9.0,
        floor_dbfs: float = -50.0,
    ) -> None:
        self.percentile = percentile
        self.margin_db = margin_db
        self.floor_dbfs = floor_dbfs
        self.levels: deque[float] = deque(maxlen=max(1, int(window_s * 1000 / FRAME_MS)))

    def is_speech(self, frame: bytes, sample_rate: int) -> bool:
        import numpy as np

        level = _dbfs(frame)
        threshold = self.floor_dbfs
        if len(self.levels) >= 10:
            threshold = max(
                threshold, float(np.percentile(np.fromiter(self.levels, float), self.percentile))
                + self.margin_db
            )
        self.levels.append(level)
        return level > threshold


class WebRtcVAD:
    """WebRTC's VAD (``webrtcvad-wheels``) on 10 ms frames at 48 kHz, gated by ``EnergyVAD``."""

    def __init__(self, aggressiveness: int = 2, *, gate: EnergyVAD | None = None) -> None:
        import webrtcvad

        self._vad = webrtcvad.Vad(aggressiveness)
        self.gate = gate or EnergyVAD()

    def is_speech(self, frame: bytes, sample_rate: int) -> bool:
        if not self.gate.is_speech(frame, sample_rate):
            return False
        try:
            return bool(self._vad.is_speech(frame, sample_rate))
        except Exception:  # noqa: BLE001 — a frame webrtcvad does not take: trust the gate
            return True


def default_vad() -> VoiceActivityDetector:
    """``WebRtcVAD(2)`` when ``webrtcvad`` is installed, ``EnergyVAD`` otherwise."""
    try:
        return WebRtcVAD()
    except ImportError:
        return EnergyVAD()


# Adapters and fakes.


class BatchSpeechToText:
    """STT for a provider without streaming: the utterance is collected, wrapped as a WAV file and
    handed to ``transcribe(wav_bytes)`` (sync or async, returning ``str`` or ``Transcript``) on
    commit. About 0.5 to 1 s slower per turn than a streaming STT."""

    def __init__(self, transcribe: Callable[[bytes], Any], *, sample_rate: int = 16_000) -> None:
        self.transcribe = transcribe
        self.sample_rate = sample_rate

    async def open(self, call: Call) -> _BatchStream:
        return _BatchStream(self)


class _BatchStream:
    def __init__(self, owner: BatchSpeechToText) -> None:
        self._owner = owner
        self._buffer = bytearray()

    async def push(self, pcm: bytes) -> None:
        self._buffer += pcm

    def commit(self) -> Awaitable[Transcript]:
        # The utterance is taken now, not when the transcription runs: audio pushed after this
        # call belongs to the next one.
        pcm = bytes(self._buffer)
        self._buffer.clear()
        return self._transcribe(pcm)

    async def _transcribe(self, pcm: bytes) -> Transcript:
        if not pcm:
            return Transcript("")
        result = self._owner.transcribe(wav_bytes(pcm, self._owner.sample_rate))
        if inspect.isawaitable(result):
            result = await result
        if isinstance(result, Transcript):
            return result
        return Transcript(str(result or ""))

    async def aclose(self) -> None:
        self._buffer.clear()


class ScriptedSTT:
    """A fake STT for tests: each commit returns the next of ``texts`` ("" once they run out).
    ``utterances`` keeps how many bytes of audio each committed utterance had."""

    def __init__(
        self,
        texts: Iterable[str],
        *,
        sample_rate: int = 16_000,
        language: str | None = None,
        delay_s: float = 0.0,
    ) -> None:
        self.texts = list(texts)
        self.sample_rate = sample_rate
        self.language = language
        self.delay_s = delay_s
        self.utterances: list[int] = []
        self.opened = 0
        self.closed = 0

    async def open(self, call: Call) -> _ScriptedStream:
        self.opened += 1
        return _ScriptedStream(self)


class _ScriptedStream:
    def __init__(self, owner: ScriptedSTT) -> None:
        self._owner = owner
        self._bytes = 0

    async def push(self, pcm: bytes) -> None:
        self._bytes += len(pcm)

    def commit(self) -> Awaitable[Transcript]:
        self._owner.utterances.append(self._bytes)
        self._bytes = 0
        text = self._owner.texts.pop(0) if self._owner.texts else ""
        return self._result(text)

    async def _result(self, text: str) -> Transcript:
        if self._owner.delay_s:
            await asyncio.sleep(self._owner.delay_s)
        return Transcript(text, self._owner.language)

    async def aclose(self) -> None:
        self._owner.closed += 1


TONE_HZ_RE = re.compile(r"(\d+(?:\.\d+)?)\s*hz\b", re.IGNORECASE)
TONE_SECONDS_RE = re.compile(r"(\d+(?:\.\d+)?)\s*(?:s|sec|seconds?)\b", re.IGNORECASE)


def tone_of(text: str, *, default_hz: float = 440.0) -> tuple[float, float]:
    """``(frequency, seconds)`` that ``ToneTTS`` speaks ``text`` as: the first "<n> Hz" and
    "<n> s" in it, or ``default_hz`` and 60 ms a character (0.3 to 6 s)."""
    hz = TONE_HZ_RE.search(text)
    seconds = TONE_SECONDS_RE.search(text)
    return (
        float(hz.group(1)) if hz else default_hz,
        float(seconds.group(1)) if seconds else min(6.0, max(0.3, 0.06 * len(text))),
    )


def tone_pcm(frequency: float, seconds: float, sample_rate: int, volume: float = 0.3) -> bytes:
    """A sine tone as 16-bit mono PCM, with 5 ms ramps."""
    import numpy as np

    count = int(sample_rate * seconds)
    signal = np.sin(2 * np.pi * frequency * np.arange(count) / sample_rate)
    ramp = min(count // 2, sample_rate // 200)
    if ramp:
        envelope = np.linspace(0.0, 1.0, ramp)
        signal[:ramp] *= envelope
        signal[-ramp:] *= envelope[::-1]
    return (max(0.0, min(1.0, volume)) * 32767 * signal).astype("<i2").tobytes()


class ToneTTS:
    """A fake TTS for tests and demos: each sentence becomes a tone of the frequency named in it
    (``tone_of``), streamed in ``chunk_ms`` chunks after ``delay_s``. ``spoken`` keeps every
    sentence it was asked for."""

    def __init__(
        self,
        *,
        sample_rate: int = 24_000,
        volume: float = 0.3,
        chunk_ms: int = 100,
        delay_s: float = 0.0,
        default_hz: float = 440.0,
    ) -> None:
        self.sample_rate = sample_rate
        self.volume = volume
        self.chunk_ms = chunk_ms
        self.delay_s = delay_s
        self.default_hz = default_hz
        self.spoken: list[str] = []

    async def synthesize(self, text: str) -> AsyncIterator[bytes]:
        self.spoken.append(text)
        frequency, seconds = tone_of(text, default_hz=self.default_hz)
        pcm = tone_pcm(frequency, seconds, self.sample_rate, self.volume)
        if self.delay_s:
            await asyncio.sleep(self.delay_s)
        step = self.sample_rate * self.chunk_ms // 1000 * 2
        for offset in range(0, len(pcm), step):
            yield pcm[offset : offset + step]
            await asyncio.sleep(0)


# Sentences.


class SentenceChunker:
    """Cuts the reply's text deltas into sentences to speak (§4.5): at ``.!?…。！？`` followed by
    whitespace, or a newline, once the chunk has ``min_chars``; the first chunk of a turn also at
    ``,;:—`` once it has ``first_clause_chars``; hard at the last space before ``max_chars``."""

    END_MARKS = ".!?…。！？"
    CLAUSE_MARKS = ",;:—"

    def __init__(
        self, *, min_chars: int = 12, first_clause_chars: int = 40, max_chars: int = 300
    ) -> None:
        self.min_chars = min_chars
        self.first_clause_chars = first_clause_chars
        self.max_chars = max_chars
        self.buffer = ""
        self.first = True

    def feed(self, text: str) -> list[str]:
        self.buffer += text
        chunks: list[str] = []
        while (cut := self._cut(final=False)) is not None:
            chunk, self.buffer = self.buffer[:cut].strip(), self.buffer[cut:].lstrip()
            if chunk:
                chunks.append(chunk)
                self.first = False
        return chunks

    def flush(self) -> list[str]:
        chunks = self.feed("")
        while (cut := self._cut(final=True)) is not None:
            chunk, self.buffer = self.buffer[:cut].strip(), self.buffer[cut:].lstrip()
            if chunk:
                chunks.append(chunk)
                self.first = False
        rest, self.buffer = self.buffer.strip(), ""
        if rest:
            chunks.append(rest)
            self.first = False
        return chunks

    def _cut(self, *, final: bool) -> int | None:
        text = self.buffer
        for index, mark in enumerate(text):
            end = index + 1
            followed = end < len(text) and text[end].isspace()
            at_end = end == len(text) and final
            if mark == "\n":
                if len(text[:end].strip()) >= self.min_chars:
                    return end
                continue
            if mark in self.END_MARKS:
                if (followed or at_end) and len(text[:end].strip()) >= self.min_chars:
                    return end
            elif mark in self.CLAUSE_MARKS and self.first:
                if (followed or at_end) and len(text[:end].strip()) >= self.first_clause_chars:
                    return end
        if len(text) >= self.max_chars:
            space = text.rfind(" ", 0, self.max_chars)
            return space if space > 0 else self.max_chars
        return None


# The agent.


class CallAgent:
    """A call handler that talks: ``bot.call(agent)``, or ``await agent(call)`` from a handler of
    one's own (to vet the caller first). It answers, runs the call until it ends, sends the
    summary and returns. Each call gets its own ``CallSession``."""

    def __init__(
        self,
        *,
        stt: SpeechToText,
        reply: ReplyHook,
        tts: TextToSpeech,
        vad: Callable[[], VoiceActivityDetector] = default_vad,
        greeting: GreetingHook | None = None,
        summarize: SummaryHook | None = None,
        on_turn_end: TurnEndHook | None = None,
        settings: CallAgentSettings | None = None,
    ) -> None:
        self.stt = stt
        self.reply = reply
        self.tts = tts
        self.vad = vad
        self.greeting = greeting
        self.summarize = summarize
        self.on_turn_end = on_turn_end
        self.settings = settings or CallAgentSettings()
        self._sessions: dict[str, CallSession] = {}
        self._thinking_frames: tuple[ThinkingSound, list[bytes]] | None = None
        self._ambience_frames: tuple[AmbientSound, list[bytes]] | None = None

    async def __call__(self, call: Call) -> None:
        session = CallSession(self, call)
        self._sessions[call.call_id] = session
        try:
            await session.run()
        finally:
            self._sessions.pop(call.call_id, None)

    def session(self, call: Call | str) -> CallSession | None:
        """The live session of a call (or call id), or None."""
        return self._sessions.get(call if isinstance(call, str) else call.call_id)

    @property
    def sessions(self) -> tuple[CallSession, ...]:
        return tuple(self._sessions.values())

    def thinking_frames(self) -> list[bytes]:
        """The thinking sound as 10 ms frames at 48 kHz, made once."""
        sound = self.settings.thinking_sound
        if sound is None:
            return []
        if self._thinking_frames is None or self._thinking_frames[0] is not sound:
            self._thinking_frames = (sound, _frames(sound.pcm, sound.sample_rate, sound.volume))
        return self._thinking_frames[1]

    def ambience_frames(self) -> list[bytes]:
        """The ambient sound as 10 ms frames at 48 kHz, made once."""
        sound = self.settings.ambience
        if sound is None:
            return []
        if self._ambience_frames is None or self._ambience_frames[0] is not sound:
            self._ambience_frames = (sound, _frames(sound.pcm, sound.sample_rate, sound.volume))
        return self._ambience_frames[1]


@dataclass
class _Utterance:
    started_at: float
    during_speech: bool
    voiced_ms: int = 0
    streamed_ms: int = 0
    last_voiced_at: float = 0.0
    cut: bool = False
    continues: bool = False
    discard: bool = False


@dataclass
class _Commit:
    utterance: _Utterance
    requested_at: float


_START = object()


class _Sentence:
    def __init__(self, text: str, index: int) -> None:
        self.text = text
        self.index = index
        self.chunks: asyncio.Queue[bytes | None] = asyncio.Queue()
        self.arrived = asyncio.Event()
        self.task: asyncio.Task[None] | None = None
        self.received_bytes = 0
        self.played_frames = 0
        self.total_frames: int | None = None
        self.started = False


class _Turn:
    def __init__(
        self,
        turn_id: int,
        text: str,
        language: str | None,
        *,
        kind: str,
        end_of_speech: float,
    ) -> None:
        self.turn_id = turn_id
        self.text = text
        self.language = language
        self.kind = kind  # "reply", "greeting" or "prompt"
        self.end_of_speech = end_of_speech
        self.timings = TurnTimings()
        self.chunker = SentenceChunker()
        self.sentences: list[_Sentence] = []
        self.changed = asyncio.Event()
        self.done = asyncio.Event()
        self.reply_done = False
        self.playing = 0
        self.spoken: list[str] = []
        self.audible = False
        self.finished = False
        self.stop_after_sentence = False
        self.no_barge_in = False
        self.first_text_at: float | None = None
        self.first_sentence_at: float | None = None
        self.first_audio_at: float | None = None
        self.call_turn: CallTurn | None = None
        self.transcribed_at: float | None = None
        self.tasks: set[asyncio.Task[Any]] = set()


class CallSession:
    """One call of a ``CallAgent``: its state, its history and its artifacts. ``show(artifact)``
    sends an artifact from anywhere; ``note_artifact`` counts a message other code sent with
    ``in_call``."""

    def __init__(self, agent: CallAgent, call: Call) -> None:
        self.agent = agent
        self.call = call
        self.settings = agent.settings
        self.turn_id = 0
        self.turns = 0
        self.history: list[CallLine] = []
        self.artifacts: list[ArtifactRef] = []
        self.timings: list[TurnTimings] = []
        self.answered_at: float | None = None
        self._loop = asyncio.get_running_loop()
        self._vad = agent.vad()
        self._tasks: set[asyncio.Task[Any]] = set()
        self._hooks: set[asyncio.Task[Any]] = set()
        self._turn: _Turn | None = None
        self._utterance: _Utterance | None = None
        self._prefix = ""
        self._prefix_turn_id: int | None = None
        self._prefix_language: str | None = None
        self._pending_commits = 0
        self._preroll: deque[bytes] = deque(maxlen=max(1, self.settings.preroll_ms // FRAME_MS))
        self._recent: deque[bool] = deque(maxlen=CUT_WINDOW_MS // FRAME_MS)
        self._voiced_run = 0
        self._unvoiced_run = 0
        self._gain = 1.0
        self._gain_target = 1.0
        self._ducked = False
        self._thinking_playing = False
        self._thinking_index = 0
        self._thinking_offset = 0
        # The ambient sound (§4.3): where in its loop the call is, how far its fade-in got, and who wrote
        # the last frame — the filler (nothing else to play) or speech and the thinking sound.
        self._ambience = agent.ambience_frames()
        self._ambience_index = random.randrange(len(self._ambience)) if self._ambience else 0
        self._ambience_played = 0
        self._filler_wrote = False
        self._output = asyncio.Lock()
        now = time.monotonic()
        self._last_activity = now
        self._last_audio_at = 0.0
        self._idle_prompted_at: float | None = None
        self._closing = False
        self._reported: tuple[str, int] | None = None
        self._stt_items: asyncio.Queue[Any] = asyncio.Queue()
        self._signals: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
        self._artifact_items: asyncio.Queue[tuple[Artifact, asyncio.Future[str] | None]] = (
            asyncio.Queue()
        )
        self._stt_stream: asyncio.Task[Any] | None = None
        self._over = False

    def __repr__(self) -> str:
        return f"<CallSession {self.call.call_id} {self.state} turn {self.turn_id}>"

    @property
    def state(self) -> str:
        """What the caller's client is told: ``listening``, ``thinking`` or ``speaking``."""
        turn = self._turn
        if turn is not None and not turn.finished:
            if turn.audible:
                return "speaking"
            if turn.kind == "reply":
                return "thinking"
        return "listening"

    # Running the call.

    async def run(self) -> None:
        call, settings = self.call, self.settings
        call.audio_queue_ms = settings.source_queue_ms
        greeting: asyncio.Task[Any] | None = None
        if self.agent.greeting is not None:
            greeting = asyncio.ensure_future(_call_hook(self.agent.greeting, call))
        try:
            await call.answer()
        except BaseException:
            if greeting is not None:
                greeting.cancel()
            raise
        self.answered_at = time.monotonic()
        self._last_activity = self.answered_at
        self._stt_stream = self._spawn(_call_hook(self.agent.stt.open, call))
        for work in (
            self._send_signals(),
            self._send_artifacts(),
            self._listen(),
            self._feed_stt(),
            self._read_data(),
            self._tick(),
        ):
            self._spawn(work)
        if self._ambience:
            self._spawn(self._fill_ambience())
        call.on_peer_joined(self._peer_joined)
        self._hello()
        self._spawn(self._greet(greeting))
        cancelled = False
        try:
            await call.wait_ended()
        except asyncio.CancelledError:
            cancelled = True
            raise
        finally:
            await self._wind_down(cancelled)
        await self._send_summary()

    async def show(self, artifact: Artifact) -> str:
        """Send ``artifact`` into the call now (an ``in_call`` message with ``suppress``) and
        return its ``client_message_id``; artifacts go out in order."""
        if self._over:
            raise CallEnded(self.call)
        future: asyncio.Future[str] = self._loop.create_future()
        self._artifact_items.put_nowait((artifact, future))
        return await future

    def note_artifact(self, client_message_id: str, label: str) -> None:
        """Count a message sent into the call by other code (with ``in_call``) as an artifact, so
        the summary lists it."""
        self.artifacts.append(ArtifactRef(client_message_id, label))

    def interrupt(self) -> None:
        """Stop the agent as a barge-in does: what it says or thinks is cut off."""
        self._cut()

    # The caller's side: VAD, utterances, STT.

    async def _listen(self) -> None:
        carry = b""
        async for frame in self.call.audio():
            data = carry + bytes(frame.data)
            offset = 0
            while len(data) - offset >= FRAME_BYTES:
                self._on_frame(data[offset : offset + FRAME_BYTES])
                offset += FRAME_BYTES
            carry = data[offset:]

    def _on_frame(self, pcm: bytes) -> None:
        settings = self.settings
        now = time.monotonic()
        try:
            voiced = bool(self._vad.is_speech(pcm, SAMPLE_RATE))
        except Exception:  # noqa: BLE001 — a VAD that fails hears nothing
            voiced = False
        self._recent.append(voiced)
        if voiced:
            self._voiced_run += FRAME_MS
            self._unvoiced_run = 0
        else:
            self._unvoiced_run += FRAME_MS
            self._voiced_run = 0
        utterance = self._utterance
        if utterance is None:
            self._preroll.append(pcm)
            if voiced and self._voiced_run >= settings.speech_start_ms and not self._closing:
                self._begin_utterance(now)
        else:
            if voiced:
                utterance.voiced_ms += FRAME_MS
                utterance.last_voiced_at = now
            if self._unvoiced_run <= settings.tail_ms:
                self._stt_items.put_nowait(pcm)
                utterance.streamed_ms += FRAME_MS
            if self._unvoiced_run >= settings.end_of_turn_silence_ms:
                self._end_utterance(now)
            elif utterance.streamed_ms >= settings.max_utterance_s * 1000:
                self._end_utterance(now, forced=True)
        self._barge_in(voiced)

    def _begin_utterance(self, now: float) -> None:
        turn = self._turn
        speaking = turn is not None and turn.audible and not turn.finished
        utterance = _Utterance(started_at=now, during_speech=speaking)
        utterance.voiced_ms = self._voiced_run
        utterance.last_voiced_at = now
        self._utterance = utterance
        self._idle_prompted_at = None
        self._last_activity = now
        self._stt_items.put_nowait(_START)
        for pcm in self._preroll:
            self._stt_items.put_nowait(pcm)
            utterance.streamed_ms += FRAME_MS
        self._preroll.clear()
        if turn is not None and not turn.finished and not turn.audible:
            if turn.kind == "reply":
                # The caller goes on while the agent thinks: one turn, answered once.
                self._continuation(turn)
            else:
                # A greeting or a prompt that has not started: the caller talks first.
                self._drop_turn(turn)

    def _end_utterance(self, now: float, *, forced: bool = False) -> None:
        utterance = self._utterance
        assert utterance is not None
        turn = self._turn
        utterance.discard = (
            turn is not None and turn.audible and not turn.finished and not utterance.cut
        )
        self._last_activity = now
        self._pending_commits += 1
        self._stt_items.put_nowait(_Commit(utterance, now))
        if forced:
            utterance.continues = True
            self._utterance = _Utterance(
                started_at=now, during_speech=utterance.during_speech, last_voiced_at=now
            )
            self._utterance.cut = utterance.cut
        else:
            self._utterance = None
            self._preroll.clear()

    async def _feed_stt(self) -> None:
        assert self._stt_stream is not None
        try:
            stream = await self._stt_stream
        except Exception as error:  # noqa: BLE001 — the call goes on, deaf
            _log(f"call {self.call.call_id}: the STT did not open: {type(error).__name__}: {error}")
            stream = None
        rate = self.agent.stt.sample_rate
        resampler = Resampler(SAMPLE_RATE, rate)
        while True:
            item = await self._stt_items.get()
            if item is _START:
                resampler = Resampler(SAMPLE_RATE, rate)
                continue
            if isinstance(item, bytes):
                pcm = resampler.push(item)
                if pcm and stream is not None:
                    await _quietly_push(stream, pcm)
                continue
            assert isinstance(item, _Commit)
            tail = resampler.flush()
            resampler = Resampler(SAMPLE_RATE, rate)
            transcript: Transcript | None = None
            if stream is not None:
                if tail:
                    await _quietly_push(stream, tail)
                try:
                    transcript = await asyncio.wait_for(
                        _maybe_await(stream.commit()), self.settings.stt_timeout_s
                    )
                except TimeoutError:
                    _log(f"call {self.call.call_id}: an utterance was dropped: the STT took too long")
                except Exception as error:  # noqa: BLE001 — one lost utterance, not the call
                    _log(f"call {self.call.call_id}: the STT failed: {type(error).__name__}: {error}")
            self._pending_commits -= 1
            self._on_transcript(item, transcript, time.monotonic())

    def _on_transcript(
        self, commit: _Commit, transcript: Transcript | None, transcribed_at: float
    ) -> None:
        utterance = commit.utterance
        text = (transcript.text if transcript is not None else "").strip()
        if utterance.discard:
            if text:
                _log(f"call {self.call.call_id}: heard over the agent, not a turn: {text!r}")
            return
        if utterance.voiced_ms < self.settings.min_utterance_ms and not utterance.continues:
            text = ""
        combined = _join(self._prefix, text)
        language = (transcript.language if transcript is not None else None) or self._prefix_language
        if utterance.continues or self._utterance is not None:
            # The caller is still talking: this is the beginning of the turn.
            self._prefix, self._prefix_language = combined, language
            return
        turn_id = self._prefix_turn_id
        self._prefix, self._prefix_turn_id, self._prefix_language = "", None, None
        if self._closing:
            return
        if not combined:
            self._send_state()
            return
        if self._turn is not None and not self._turn.finished:
            # A greeting or prompt began meanwhile; the caller's words come first.
            self._cut(force=True)
        self._start_reply(
            combined,
            language,
            turn_id,
            end_of_speech=utterance.last_voiced_at,
            committed_at=commit.requested_at,
            transcribed_at=transcribed_at,
        )

    # The agent's side: turns, playback, barge-in.

    def _start_reply(
        self,
        text: str,
        language: str | None,
        turn_id: int | None,
        *,
        end_of_speech: float,
        committed_at: float,
        transcribed_at: float,
    ) -> None:
        if turn_id is None:
            self.turn_id += 1
            self.turns += 1
            turn_id = self.turn_id
        turn = _Turn(turn_id, text, language, kind="reply", end_of_speech=end_of_speech)
        turn.timings.eou = max(0.0, committed_at - end_of_speech)
        turn.timings.stt = max(0.0, transcribed_at - committed_at)
        turn.transcribed_at = transcribed_at
        call_turn = CallTurn(
            call=self.call,
            turn_id=turn_id,
            text=text,
            language=language,
            history=tuple(self.history),
            artifacts=tuple(ref.client_message_id for ref in self.artifacts),
            started_at=time.time(),
            timings=turn.timings,
            session=self,
        )
        turn.call_turn = call_turn
        self._signal({"type": "caption", "role": "user", "turn": turn_id, "text": _caption(text)})
        self._launch(turn, lambda: self.agent.reply(call_turn))

    def _speak(self, text: str, *, kind: str, no_barge_in: bool = False) -> _Turn:
        turn = _Turn(
            0 if kind == "greeting" else self.turn_id,
            "",
            None,
            kind=kind,
            end_of_speech=time.monotonic(),
        )
        turn.no_barge_in = no_barge_in

        async def line() -> AsyncIterator[str]:
            yield text

        self._launch(turn, line)
        return turn

    def _launch(self, turn: _Turn, source: Callable[[], Any]) -> None:
        self._turn = turn
        self._turn_task(turn, self._run_reply(turn, source))
        self._turn_task(turn, self._play(turn))
        self._send_state()

    def _turn_task(self, turn: _Turn, work: Awaitable[Any]) -> asyncio.Task[Any]:
        task = self._spawn(work)
        turn.tasks.add(task)
        task.add_done_callback(turn.tasks.discard)
        return task

    async def _run_reply(self, turn: _Turn, source: Callable[[], Any]) -> None:
        items: Any = None
        try:
            items = source()
            if inspect.isawaitable(items):
                items = await items
            if isinstance(items, (str, Artifact)) or items is None:
                items = _once(items)
            async for item in items:
                if isinstance(item, Artifact):
                    self._artifact_items.put_nowait((item, None))
                    continue
                if not isinstance(item, str):
                    _log(f"call {self.call.call_id}: the reply yielded a {type(item).__name__}")
                    continue
                if item.strip() and turn.first_text_at is None:
                    turn.first_text_at = time.monotonic()
                    if turn.transcribed_at is not None:
                        turn.timings.first_text = turn.first_text_at - turn.transcribed_at
                for sentence in turn.chunker.feed(item):
                    self._add_sentence(turn, sentence)
                if turn.stop_after_sentence:
                    break
            if not turn.stop_after_sentence:
                for sentence in turn.chunker.flush():
                    self._add_sentence(turn, sentence)
        except asyncio.CancelledError:
            raise
        except CallEnded:
            pass
        except Exception as error:  # noqa: BLE001 — a failed reply ends its turn, not the call
            _log(f"call {self.call.call_id} turn {turn.turn_id}: the reply failed: "
                 f"{type(error).__name__}: {error}")
            traceback.print_exc()
        finally:
            aclose = getattr(items, "aclose", None)
            if aclose is not None:
                try:
                    await aclose()
                except BaseException:  # noqa: BLE001 — closing what is already done
                    pass
            turn.reply_done = True
            turn.changed.set()

    def _add_sentence(self, turn: _Turn, text: str) -> None:
        sentence = _Sentence(text, len(turn.sentences))
        turn.sentences.append(sentence)
        if turn.first_sentence_at is None:
            turn.first_sentence_at = time.monotonic()
        if sentence.index <= turn.playing + 1:
            self._synthesize(turn, sentence)
        turn.changed.set()

    def _synthesize(self, turn: _Turn, sentence: _Sentence) -> None:
        if sentence.task is None:
            sentence.task = self._turn_task(turn, self._synth(sentence))

    async def _synth(self, sentence: _Sentence) -> None:
        try:
            async for chunk in self.agent.tts.synthesize(sentence.text):
                if chunk:
                    sentence.received_bytes += len(chunk)
                    sentence.chunks.put_nowait(bytes(chunk))
                    sentence.arrived.set()
        except asyncio.CancelledError:
            raise
        except Exception as error:  # noqa: BLE001 — a sentence that does not synthesize is skipped
            _log(f"call {self.call.call_id}: a sentence did not synthesize "
                 f"({type(error).__name__}: {error}): {sentence.text!r}")
        finally:
            sentence.chunks.put_nowait(None)
            sentence.arrived.set()

    async def _play(self, turn: _Turn) -> None:
        index = 0
        while True:
            await self._wait(
                turn,
                lambda: index < len(turn.sentences) or turn.reply_done or turn.stop_after_sentence,
                turn.changed,
                thinking=True,
            )
            if index >= len(turn.sentences) or (turn.stop_after_sentence and index > 0):
                break
            turn.playing = index
            for ahead in turn.sentences[index : index + 2]:
                self._synthesize(turn, ahead)
            await self._play_sentence(turn, turn.sentences[index])
            index += 1
            if turn.stop_after_sentence:
                break
        await self._playout()
        self._end_turn(turn, interrupted=False)

    async def _play_sentence(self, turn: _Turn, sentence: _Sentence) -> None:
        resampler = Resampler(self.agent.tts.sample_rate, SAMPLE_RATE)
        pending = bytearray()
        while True:
            await self._wait(turn, lambda: not sentence.chunks.empty(), sentence.arrived,
                             thinking=not sentence.started)
            chunk = sentence.chunks.get_nowait()
            if chunk is None:
                break
            pending += resampler.push(chunk)
            while len(pending) >= FRAME_BYTES:
                frame = bytes(pending[:FRAME_BYTES])
                del pending[:FRAME_BYTES]
                await self._emit_speech(turn, sentence, frame)
        pending += resampler.flush()
        if pending:
            pending += b"\0" * (-len(pending) % FRAME_BYTES)
            for offset in range(0, len(pending), FRAME_BYTES):
                await self._emit_speech(turn, sentence, bytes(pending[offset : offset + FRAME_BYTES]))
        sentence.total_frames = sentence.played_frames
        if not sentence.started:
            self._sentence_started(turn, sentence)
        turn.spoken.append(sentence.text)

    async def _wait(
        self, turn: _Turn, ready: Callable[[], bool], event: asyncio.Event, *, thinking: bool
    ) -> None:
        """Until ``ready()``; meanwhile the thinking sound plays once it is due."""
        while not ready():
            due = self._thinking_due(turn) if thinking else None
            if due is not None and due <= 0:
                frames = self.agent.thinking_frames()
                if frames:
                    sound = self.settings.thinking_sound
                    random_start = sound is not None and sound.random_start
                    if self._thinking_index == 0:
                        self._thinking_offset = random.randrange(len(frames)) if random_start else 0
                    frame = frames[(self._thinking_offset + self._thinking_index) % len(frames)]
                    if random_start and self._thinking_index < THINKING_FADE_MS // FRAME_MS:
                        frame = _scaled(frame, (self._thinking_index + 1) * FRAME_MS / THINKING_FADE_MS)
                    self._thinking_index += 1
                    self._thinking_playing = True
                    await self._capture(frame)
                    continue
                due = None
            event.clear()
            if ready():
                return
            try:
                await asyncio.wait_for(event.wait(), due)
            except TimeoutError:
                pass

    def _thinking_due(self, turn: _Turn) -> float | None:
        """Seconds until the thinking sound is due (≤ 0: now), or None when it never is."""
        sound = self.settings.thinking_sound
        if (
            sound is None
            or turn.kind != "reply"
            or self._closing
            or turn.finished
            or turn.stop_after_sentence
        ):
            return None
        since = max(turn.end_of_speech, self._last_audio_at)
        return since + sound.after_ms / 1000 - time.monotonic()

    async def _emit_speech(self, turn: _Turn, sentence: _Sentence, frame: bytes) -> None:
        if not sentence.started:
            self._sentence_started(turn, sentence)
        await self._capture(frame)
        sentence.played_frames += 1
        self._last_audio_at = time.monotonic() + self.settings.source_queue_ms / 1000

    def _sentence_started(self, turn: _Turn, sentence: _Sentence) -> None:
        sentence.started = True
        now = time.monotonic()
        if self._thinking_playing:
            # Speech starts: the queued thinking sound goes at once.
            self.call.stop_playback()
            self._thinking_playing = False
            self._thinking_index = 0
        if sentence.played_frames == 0 and sentence.received_bytes and not turn.audible:
            turn.audible = True
            turn.first_audio_at = now
            self._recent.clear()
            if turn.first_sentence_at is not None:
                turn.timings.first_audio = now - turn.first_sentence_at
            if turn.kind == "reply":
                turn.timings.total = now - turn.end_of_speech
            self._send_state()
        self._signal(
            {"type": "caption", "role": "agent", "turn": turn.turn_id, "text": _caption(sentence.text)}
        )

    async def _capture(self, frame: bytes) -> None:
        async with self._output:
            if self._filler_wrote:
                # What the filler queued of the ambient sound goes, so speech starts at once.
                self._filler_wrote = False
                self.call.stop_playback()
            await self.call.play_frame(_audio_frame(self._with_ambience(self._apply_gain(frame))))

    def _with_ambience(self, frame: bytes) -> bytes:
        """``frame`` with the next 10 ms of the ambient sound mixed in (fading in at the start)."""
        if not self._ambience:
            return frame
        import numpy as np

        bed = self._ambience[self._ambience_index % len(self._ambience)]
        self._ambience_index += 1
        fade = self._ambient_fade()
        mixed = np.frombuffer(frame, dtype="<i2").astype(np.int32)
        mixed = mixed + (np.frombuffer(bed, dtype="<i2").astype(np.float32) * fade).astype(np.int32)
        return np.clip(mixed, -32768, 32767).astype("<i2").tobytes()

    def _output_idle(self) -> bool:
        """Nothing but the ambient sound to play: no speech in a turn and none still queued, and no thinking
        sound — so what the filler queues, and the flush before the next speech, is the ambient sound alone."""
        turn = self._turn
        speaking = turn is not None and not turn.finished and turn.audible
        return not speaking and not self._thinking_playing and time.monotonic() >= self._last_audio_at

    def _ambient_fade(self) -> float:
        sound = self.settings.ambience
        self._ambience_played += 1
        if sound is None or sound.fade_in_ms <= 0:
            return 1.0
        return min(1.0, self._ambience_played * FRAME_MS / sound.fade_in_ms)

    async def _fill_ambience(self) -> None:
        """The ambient sound alone while the agent neither speaks nor thinks: one frame at a time, paced
        by the source's queue, behind whatever else writes."""
        silence = bytes(FRAME_BYTES)
        while not self._over and not self.call.ended:
            if self._output.locked() or not self._output_idle():
                await asyncio.sleep(FRAME_MS / 1000)
                continue
            async with self._output:
                try:
                    await self.call.play_frame(_audio_frame(self._with_ambience(silence)))
                except CallEnded:
                    return
                self._filler_wrote = True
            # Speech and the thinking sound take the lock between two frames of the filler.
            await asyncio.sleep(0)

    def _apply_gain(self, frame: bytes) -> bytes:
        start, target = self._gain, self._gain_target
        if target < start:
            start = target
        end = target if target <= start else min(target, start + FRAME_MS / GAIN_RAMP_MS)
        self._gain = end
        if start == end == 1.0:
            return frame
        import numpy as np

        samples = np.frombuffer(frame, dtype="<i2").astype(np.float32)
        samples *= np.linspace(start, end, len(samples), endpoint=False, dtype=np.float32)
        return np.clip(samples, -32768, 32767).astype("<i2").tobytes()

    async def _playout(self) -> None:
        source = getattr(self.call, "source", None)
        wait = getattr(source, "wait_for_playout", None)
        if wait is not None:
            try:
                await wait()
            except Exception:  # noqa: BLE001 — the turn is over either way
                pass

    def _barge_in(self, voiced: bool) -> None:
        turn = self._turn
        settings = self.settings
        if turn is None or turn.finished or not turn.audible or turn.no_barge_in:
            self._gain_target, self._ducked = 1.0, False
            return
        if voiced and self._voiced_run >= settings.barge_in_duck_ms and not self._ducked:
            self._ducked, self._gain_target = True, settings.duck_gain
        elif self._ducked and self._unvoiced_run >= settings.duck_release_ms:
            self._ducked, self._gain_target = False, 1.0
        if sum(self._recent) * FRAME_MS >= settings.barge_in_cut_ms:
            self._cut()

    def _cut(self, *, force: bool = False) -> None:
        """Barge-in (§4.4): the playback stops at once, the reply is cancelled, and the agent's
        line is what the caller heard."""
        turn = self._turn
        if turn is None or turn.finished or (turn.no_barge_in and not force):
            return
        queued_ms = self._queued_ms()
        current = next(
            (sentence for sentence in turn.sentences if sentence.started and sentence.total_frames is None),
            None,
        )
        partial = self._heard_part(current, queued_ms) if current is not None else ""
        heard = " ".join([*turn.spoken, partial]).strip()
        self._stop_turn(turn)
        if self._utterance is not None:
            self._utterance.cut = True
        caption = partial or (turn.spoken[-1] if turn.spoken else "")
        if turn.audible or turn.kind == "reply":
            self._signal(
                {
                    "type": "caption",
                    "role": "agent",
                    "turn": turn.turn_id,
                    "text": _caption(_ellipsis(caption)),
                    "interrupted": True,
                }
            )
        self._end_turn(turn, interrupted=True, heard=_ellipsis(heard))

    def _continuation(self, turn: _Turn) -> None:
        self._prefix = turn.text
        self._prefix_turn_id = turn.turn_id
        self._prefix_language = turn.language
        self._drop_turn(turn)
        _log(f"call {self.call.call_id} turn {turn.turn_id}: the caller goes on")

    def _drop_turn(self, turn: _Turn) -> None:
        """A turn that ends without a trace: a reply the caller talked into while it was thought
        out (it becomes part of the next one), or a greeting the caller talked before."""
        self._stop_turn(turn)
        turn.finished = True
        if self._turn is turn:
            self._turn = None
        turn.done.set()
        self._send_state()

    def _stop_turn(self, turn: _Turn) -> None:
        current = asyncio.current_task()
        for task in tuple(turn.tasks):
            if task is not current:
                task.cancel()
        if turn.audible or self._thinking_playing:
            self.call.stop_playback()
        self._thinking_playing = False
        self._thinking_index = 0
        self._gain, self._gain_target, self._ducked = 1.0, 1.0, False

    def _end_turn(self, turn: _Turn, *, interrupted: bool, heard: str | None = None) -> None:
        if turn.finished:
            return
        turn.finished = True
        current = asyncio.current_task()
        for task in tuple(turn.tasks):
            if task is not current:
                task.cancel()
        if self._turn is turn:
            self._turn = None
        spoken = heard if heard is not None else " ".join(turn.spoken).strip()
        if turn.kind == "reply":
            self.history.append(CallLine("user", turn.text, turn=turn.turn_id))
        if spoken or turn.kind == "reply":
            self.history.append(
                CallLine("agent", spoken, interrupted=interrupted, turn=turn.turn_id)
            )
        if turn.kind == "reply":
            self.timings.append(turn.timings)
            _log(
                f"call {self.call.call_id} turn {turn.turn_id}: {turn.timings.line()} "
                f"(interrupted {'yes' if interrupted else 'no'})"
            )
            hook = self.agent.on_turn_end
            if hook is not None and turn.call_turn is not None:
                self._hook(hook(turn.call_turn, spoken, interrupted))
        if turn.audible:
            self._last_audio_at = max(self._last_audio_at, time.monotonic())
        self._gain, self._gain_target, self._ducked = 1.0, 1.0, False
        turn.done.set()
        self._send_state()

    def _queued_ms(self) -> float:
        source = getattr(self.call, "source", None)
        queued = getattr(source, "queued_duration", None)
        return float(queued) * 1000 if isinstance(queued, (int, float)) else 0.0

    def _heard_part(self, sentence: _Sentence, queued_ms: float) -> str:
        """The part of ``sentence`` the caller heard: cut at the word nearest to how much of it
        has played."""
        heard_ms = max(0.0, sentence.played_frames * FRAME_MS - queued_ms)
        received_ms = sentence.received_bytes / 2 / self.agent.tts.sample_rate * 1000
        total_ms = max(received_ms, len(sentence.text) * SPEECH_MS_PER_CHAR, 1.0)
        return cut_at_word(sentence.text, heard_ms / total_ms)

    # Greeting, idle, limit.

    async def _greet(self, greeting: asyncio.Task[Any] | None) -> None:
        text: str | None = None
        if greeting is not None:
            try:
                text = await asyncio.wait_for(
                    asyncio.shield(greeting), self.settings.greeting_timeout_s
                )
            except TimeoutError:
                greeting.cancel()
                _log(f"call {self.call.call_id}: the greeting took too long")
            except Exception as error:  # noqa: BLE001 — no greeting then
                _log(f"call {self.call.call_id}: the greeting failed: {type(error).__name__}: {error}")
        text = (text or "").strip() or (self.settings.fallback_greeting or "").strip()
        if text and not await self._caller_listens():
            text = ""
        if (
            not text
            or self._closing
            or self._turn is not None
            or self._utterance is not None
            or self._pending_commits
            or self.turns
        ):
            self._send_state()
            return
        self._speak(text, kind="greeting")

    async def _caller_listens(self) -> bool:
        """Before the greeting: until the caller hears and takes captions, so none of it is lost.
        One that does not show in time is greeted anyway; one that came and left is not."""
        assert self.answered_at is not None
        waited = time.monotonic() - self.answered_at
        try:
            if await self.call.wait_peer_ready(self.settings.greeting_peer_timeout_s - waited):
                return True
        except CallEnded:
            return False
        if self.call.peer_left:
            _log(f"call {self.call.call_id}: the caller left before the greeting")
            return False
        _log(f"call {self.call.call_id}: the caller does not show in the room; greeting anyway")
        return True

    async def _tick(self) -> None:
        settings = self.settings
        while True:
            await asyncio.sleep(TICK_SECONDS)
            if self._closing or self.answered_at is None:
                continue
            now = time.monotonic()
            if now - self.answered_at >= settings.max_call_s:
                self._closing = True
                self._spawn(self._goodbye(settings.limit_goodbye, finish_sentence=True))
                continue
            if (
                self._turn is not None
                or self._utterance is not None
                or self._pending_commits
                or self._prefix
            ):
                continue
            quiet_since = max(self._last_activity, self._last_audio_at)
            if self._idle_prompted_at is None:
                if now - quiet_since >= settings.idle_prompt_after_s:
                    self._idle_prompted_at = now
                    if settings.idle_prompt:
                        self._speak(settings.idle_prompt, kind="prompt")
            elif now - max(self._idle_prompted_at, quiet_since) >= settings.idle_hangup_after_s:
                self._closing = True
                self._spawn(self._goodbye(settings.idle_goodbye))

    async def _goodbye(self, text: str | None, *, finish_sentence: bool = False) -> None:
        """The agent ends the call: the current sentence finishes (at the limit), ``text`` plays
        without barge-in, and the agent hangs up."""
        turn = self._turn
        if turn is not None and not turn.finished:
            if finish_sentence and turn.audible:
                turn.stop_after_sentence = True
                turn.changed.set()
                for sentence in turn.sentences[turn.playing + 1 :]:
                    if sentence.task is not None:
                        sentence.task.cancel()
                await turn.done.wait()
            else:
                self._cut(force=True)
        self._utterance = None
        if text:
            goodbye = self._speak(text, kind="prompt", no_barge_in=True)
            await goodbye.done.wait()
        _log(f"call {self.call.call_id}: the agent hangs up")
        await self.call.hangup()

    # Signals.

    def _hello(self) -> None:
        self._signal({"type": "hello", "agent": AGENT_NAME, "features": list(AGENT_FEATURES)})
        self._send_state(force=True)

    def _peer_joined(self) -> None:
        self._hello()

    def _send_state(self, *, force: bool = False) -> None:
        turn = self._turn
        reported = (self.state, turn.turn_id if turn is not None else self.turn_id)
        if not force and reported == self._reported:
            return
        self._reported = reported
        self._signal({"type": "state", "state": reported[0], "turn": reported[1]})

    def _signal(self, payload: dict[str, Any]) -> None:
        if self.settings.signals:
            self._signals.put_nowait(payload)

    async def _send_signals(self) -> None:
        while True:
            payload = await self._signals.get()
            await self.call.send_data(payload)

    async def _read_data(self) -> None:
        async for packet in self.call.data():
            if packet.get("type") != "interrupt":
                continue
            turn = self._turn
            named = packet.get("turn")
            if turn is None or (type(named) is int and named != turn.turn_id):
                continue
            _log(f"call {self.call.call_id} turn {turn.turn_id}: interrupted by a tap")
            self._cut()

    # Artifacts and the summary.

    async def _send_artifacts(self) -> None:
        while True:
            artifact, future = await self._artifact_items.get()
            try:
                client_message_id = await self._send_artifact(artifact)
            except Exception as error:  # noqa: BLE001 — one lost artifact, not the call
                _log(f"call {self.call.call_id}: an artifact was not sent: "
                     f"{type(error).__name__}: {error}")
                if future is not None and not future.done():
                    future.set_exception(error)
            else:
                if future is not None and not future.done():
                    future.set_result(client_message_id)
            finally:
                self._artifact_items.task_done()

    async def _send_artifact(self, artifact: Artifact) -> str:
        from .app import message_plaintext_with_attachments

        attachments = []
        for attachment in artifact.attachments:
            if (
                attachment.blob is None
                and attachment.data is not None
                and len(attachment.data) > INLINE_ARTIFACT_BYTES
            ):
                attachment = await self.call.publish_attachment(attachment)
            attachments.append(attachment)
        client_message_id = str(uuid.uuid4())
        await self.call.send_message(
            message_plaintext_with_attachments(
                artifact.text,
                tuple(attachments),
                client_message_id=client_message_id,
                in_call=self.call.call_id,
            ),
            push_behavior="suppress",
        )
        self.artifacts.append(ArtifactRef(client_message_id, artifact_label(artifact)))
        return client_message_id

    async def _send_summary(self) -> None:
        summarize = self.agent.summarize
        if summarize is None or self.answered_at is None:
            return
        if not self.turns and not self.artifacts:
            return
        call = self.call
        answered_at_ms = call.info.answered_at_ms
        transcript = CallTranscript(
            call_id=call.call_id,
            peer_account_id=call.peer_account_id,
            answered_at=answered_at_ms / 1000 if answered_at_ms is not None else None,
            duration_ms=call.duration_ms,
            lines=tuple(self.history),
            artifacts=tuple(self.artifacts),
        )
        try:
            text = await asyncio.wait_for(
                _maybe_await(summarize(transcript)), self.settings.summary_timeout_s
            )
        except TimeoutError:
            _log(f"call {call.call_id}: the summary took too long")
            return
        except Exception as error:  # noqa: BLE001 — no summary then
            _log(f"call {call.call_id}: the summary failed: {type(error).__name__}: {error}")
            return
        if not isinstance(text, str) or not text.strip():
            return
        from .app import message_plaintext

        await call.send_message(
            message_plaintext(
                text.strip(),
                client_message_id=str(uuid.uuid4()),
                call_summary=CallSummary(
                    call_id=call.call_id,
                    duration_ms=call.duration_ms,
                    artifacts=tuple(
                        ref.client_message_id for ref in self.artifacts[:MAX_SUMMARY_ARTIFACTS]
                    ),
                ),
            ),
            push_behavior="suppress",
        )
        _log(f"call {call.call_id}: the summary is sent")

    # Housekeeping.

    async def _wind_down(self, cancelled: bool) -> None:
        turn = self._turn
        if turn is not None and not turn.finished:
            if turn.audible or turn.kind == "reply":
                self._cut(force=True)
            else:
                self._drop_turn(turn)
        if not cancelled:
            try:
                await asyncio.wait_for(self._artifact_items.join(), WIND_DOWN_SECONDS)
            except TimeoutError:
                _log(f"call {self.call.call_id}: artifacts still unsent at the end are dropped")
        self._over = True
        for task in tuple(self._tasks):
            task.cancel()
        await asyncio.gather(*self._tasks, return_exceptions=True)
        while not self._artifact_items.empty():
            _, future = self._artifact_items.get_nowait()
            if future is not None and not future.done():
                future.set_exception(CallEnded(self.call))
        if self._hooks and not cancelled:
            await asyncio.wait(self._hooks, timeout=WIND_DOWN_SECONDS)
        if self._stt_stream is not None and self._stt_stream.done() and not self._stt_stream.cancelled():
            stream = self._stt_stream.result() if self._stt_stream.exception() is None else None
            if stream is not None:
                try:
                    await stream.aclose()
                except Exception:  # noqa: BLE001 — closing what is over
                    pass
        totals = sorted(t.total for t in self.timings if t.total is not None)
        if totals:
            _log(
                f"call {self.call.call_id}: {len(totals)} turns, total p50 {_percentile(totals, 50):.2f} "
                f"p90 {_percentile(totals, 90):.2f}"
            )

    def _spawn(self, work: Awaitable[Any]) -> asyncio.Task[Any]:
        task = asyncio.ensure_future(work)
        self._tasks.add(task)
        task.add_done_callback(self._task_done)
        return task

    def _hook(self, result: Any) -> None:
        if not inspect.isawaitable(result):
            return
        task = asyncio.ensure_future(result)
        self._hooks.add(task)
        task.add_done_callback(self._hook_done)

    def _hook_done(self, task: asyncio.Task[Any]) -> None:
        self._hooks.discard(task)
        if not task.cancelled() and (error := task.exception()) is not None:
            _log(f"call {self.call.call_id}: on_turn_end failed: {type(error).__name__}: {error}")

    def _task_done(self, task: asyncio.Task[Any]) -> None:
        self._tasks.discard(task)
        if task.cancelled():
            return
        error = task.exception()
        if error is not None and not isinstance(error, CallEnded):
            _log(f"call {self.call.call_id}: an agent task failed: {type(error).__name__}: {error}")
            traceback.print_exception(error)


# Audio helpers.


class Resampler:
    """16-bit mono PCM from one rate to another, chunk by chunk: LiveKit's resampler when the SDK
    is there, linear interpolation otherwise."""

    def __init__(self, input_rate: int, output_rate: int) -> None:
        self.input_rate, self.output_rate = input_rate, output_rate
        self._carry = b""
        self._rtc: Any = None
        self._native: Any = None
        self._position = 0.0
        self._last: float | None = None
        if input_rate != output_rate:
            try:
                from livekit import rtc
            except ImportError:
                return
            self._rtc = rtc
            self._native = rtc.AudioResampler(input_rate, output_rate, num_channels=CHANNELS)

    def push(self, pcm: bytes) -> bytes:
        data = self._carry + pcm
        usable = len(data) - len(data) % 2
        self._carry = data[usable:]
        data = data[:usable]
        if self.input_rate == self.output_rate or not data:
            return data
        if self._native is not None:
            frames = self._native.push(
                self._rtc.AudioFrame(data, self.input_rate, CHANNELS, len(data) // 2)
            )
            return b"".join(bytes(frame.data) for frame in frames)
        return self._interpolate(data)

    def flush(self) -> bytes:
        if self.input_rate == self.output_rate:
            data, self._carry = self._carry[: len(self._carry) // 2 * 2], b""
            return data
        if self._native is not None:
            return b"".join(bytes(frame.data) for frame in self._native.flush())
        return b""

    def _interpolate(self, data: bytes) -> bytes:
        import numpy as np

        samples = np.frombuffer(data, dtype="<i2").astype(np.float64)
        # The chunk goes on from the last sample of the one before, where ``_position`` points.
        start = 0.0
        if self._last is not None:
            samples = np.concatenate([[self._last], samples])
            start = self._position
        step = self.input_rate / self.output_rate
        positions = np.arange(start, len(samples) - 1 + 1e-9, step)
        out = np.interp(positions, np.arange(len(samples)), samples)
        following = positions[-1] + step if len(positions) else start
        self._position = following - (len(samples) - 1)
        self._last = float(samples[-1])
        return np.clip(out, -32768, 32767).astype("<i2").tobytes()


def wav_bytes(pcm: bytes, sample_rate: int) -> bytes:
    """16-bit mono PCM as a WAV file."""
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as writer:
        writer.setnchannels(1)
        writer.setsampwidth(2)
        writer.setframerate(sample_rate)
        writer.writeframes(pcm)
    return buffer.getvalue()


def cut_at_word(text: str, fraction: float) -> str:
    """``text`` up to the word boundary nearest to ``fraction`` of its length ("" for nothing)."""
    if fraction <= 0 or not text:
        return ""
    if fraction >= 0.98:
        return text
    target = fraction * len(text)
    boundaries = [index for index, char in enumerate(text) if char.isspace()] + [len(text)]
    cut = min(boundaries, key=lambda index: abs(index - target))
    return text[:cut].rstrip(" ,;:—-")


def artifact_label(artifact: Artifact) -> str:
    """How an artifact is named in a summary: the first attachment's filename, the first link's
    host, or the first line of the text."""
    for attachment in artifact.attachments:
        if attachment.filename:
            return attachment.filename
    link = re.search(r"https?://[^\s)\]>]+", artifact.text)
    if link:
        host = urlparse(link.group(0)).hostname
        if host:
            return host
    for line in artifact.text.splitlines():
        line = re.sub(r"[*_`#>!\[\]]", "", line).strip()
        if line:
            return line[:80]
    return "artifact"


def _audio_frame(pcm: bytes) -> Any:
    from livekit import rtc

    return rtc.AudioFrame(pcm, SAMPLE_RATE, CHANNELS, len(pcm) // 2)


def _dbfs(frame: bytes) -> float:
    import numpy as np

    samples = np.frombuffer(frame[: len(frame) // 2 * 2], dtype="<i2").astype(np.float64)
    if not len(samples):
        return -120.0
    rms = math.sqrt(float(np.mean(samples * samples)))
    return 20 * math.log10(rms / 32768) if rms > 0 else -120.0


def _mono(pcm: bytes, channels: int) -> bytes:
    if channels == 1:
        return pcm
    import numpy as np

    samples = np.frombuffer(pcm[: len(pcm) // (2 * channels) * 2 * channels], dtype="<i2")
    return samples.reshape(-1, channels).mean(axis=1).astype("<i2").tobytes()


def _frames(pcm: bytes, sample_rate: int, volume: float) -> list[bytes]:
    """``pcm`` at 48 kHz, scaled by ``volume``, as 10 ms frames (the last one padded with silence)."""
    resampler = Resampler(sample_rate, SAMPLE_RATE)
    pcm = _scaled(resampler.push(pcm) + resampler.flush(), volume)
    pcm += b"\0" * (-len(pcm) % FRAME_BYTES)
    return [pcm[i : i + FRAME_BYTES] for i in range(0, len(pcm), FRAME_BYTES)]


def _scaled(pcm: bytes, volume: float) -> bytes:
    if volume == 1.0:
        return pcm
    import numpy as np

    samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) * volume
    return np.clip(samples, -32768, 32767).astype("<i2").tobytes()


def _caption(text: str) -> str:
    return text if len(text) <= CAPTION_MAX_CHARS else text[: CAPTION_MAX_CHARS - 1] + "…"


def _ellipsis(text: str) -> str:
    text = text.rstrip()
    return f"{text}…" if text else "…"


def _join(prefix: str, text: str) -> str:
    return " ".join(part for part in (prefix.strip(), text.strip()) if part)


def _percentile(values: Sequence[float], percent: float) -> float:
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, math.ceil(percent / 100 * len(ordered)) - 1))
    return ordered[index]


async def _once(item: Any) -> AsyncIterator[Any]:
    if item is not None:
        yield item


async def _call_hook(hook: Callable[..., Any], *args: Any) -> Any:
    return await _maybe_await(hook(*args))


async def _maybe_await(value: Any) -> Any:
    if inspect.isawaitable(value):
        return await value
    return value


async def _quietly_push(stream: STTStream, pcm: bytes) -> None:
    try:
        await stream.push(pcm)
    except Exception as error:  # noqa: BLE001 — the commit will say what is missing
        _log(f"STT push failed: {type(error).__name__}: {error}")


__all__ = [
    "Artifact",
    "ArtifactRef",
    "BatchSpeechToText",
    "CallAgent",
    "CallAgentSettings",
    "CallLine",
    "CallSession",
    "CallTranscript",
    "CallTurn",
    "EnergyVAD",
    "Resampler",
    "STTStream",
    "ScriptedSTT",
    "SentenceChunker",
    "SpeechToText",
    "TextToSpeech",
    "ThinkingSound",
    "ToneTTS",
    "Transcript",
    "TurnTimings",
    "VoiceActivityDetector",
    "WebRtcVAD",
    "artifact_label",
    "cut_at_word",
    "default_vad",
    "guqin_cue",
    "tone_of",
    "tone_pcm",
    "wav_bytes",
]
