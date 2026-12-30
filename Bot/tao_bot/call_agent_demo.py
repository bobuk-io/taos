"""A call agent to try on a phone, with no speech providers: the parrot. Call it, say something,
and when you stop it plays back what it heard; talk over it and it stops. It shows its picture on
the call screen on the first turn and a card every third turn, and sends a summary after the
call. Its "speech" is a short chime the length of the sentence, and the captions show the text.

It exercises everything of ``tao_bot.call_agent`` but the speech vendors: the VAD and
turn-taking, barge-in, the thinking sound, the turn signals, artifacts and the summary. Needs
the calls extra (``uv sync --extra calls``)::

    uv run python -m tao_bot.call_agent_demo --base-url https://taos.example
"""

from __future__ import annotations

import asyncio
import re
from collections.abc import AsyncIterator
from typing import Any

from .app import Attachment, Bot, Chat
from .bundled import asset
from .call_agent import (
    Artifact,
    CallAgent,
    CallAgentSettings,
    CallTranscript,
    CallTurn,
    Transcript,
    tone_pcm,
)
from .calls import SAMPLE_RATE, Call

AVATAR = asset("echo-ear-avatar.png")
CHIME_NOTES = (659.25, 783.99, 987.77)


class ParrotSTT:
    """Keeps each utterance's audio and "transcribes" it as its length."""

    sample_rate = SAMPLE_RATE

    def __init__(self) -> None:
        self.recordings: list[bytes] = []

    async def open(self, call: Call) -> _ParrotStream:
        return _ParrotStream(self)


class _ParrotStream:
    def __init__(self, owner: ParrotSTT) -> None:
        self._owner = owner
        self._buffer = bytearray()

    async def push(self, pcm: bytes) -> None:
        self._buffer += pcm

    def commit(self) -> asyncio.Future[Transcript]:
        pcm = bytes(self._buffer)
        self._buffer.clear()
        self._owner.recordings.append(pcm)
        seconds = len(pcm) / 2 / SAMPLE_RATE
        future: asyncio.Future[Transcript] = asyncio.get_running_loop().create_future()
        future.set_result(Transcript(f"{seconds:.1f} seconds of speech"))
        return future

    async def aclose(self) -> None:
        self._buffer.clear()


class ParrotTTS:
    """A sentence that names a recording plays it back after a chime; any other is a chime."""

    sample_rate = SAMPLE_RATE

    def __init__(self, stt: ParrotSTT) -> None:
        self.stt = stt

    async def synthesize(self, text: str) -> AsyncIterator[bytes]:
        notes = max(1, min(6, len(text) // 12))
        for index in range(notes):
            yield tone_pcm(CHIME_NOTES[index % len(CHIME_NOTES)], 0.12, SAMPLE_RATE, 0.15)
        if text.startswith("Playing back"):
            recording = self.stt.recordings[-1] if self.stt.recordings else b""
            step = SAMPLE_RATE // 10 * 2
            for offset in range(0, len(recording), step):
                yield recording[offset : offset + step]
                await asyncio.sleep(0)


def parrot_agent() -> CallAgent:
    stt = ParrotSTT()

    async def greeting(call: Call) -> str:
        return "Hi, I am the parrot. Say something, and I will play it back."

    async def reply(turn: CallTurn) -> AsyncIterator[Any]:
        if turn.turn_id == 1 and AVATAR.exists():
            yield Artifact(
                "This is me, listening.",
                (Attachment(kind="image", filename="parrot.png", mime_type="image/png",
                            data=AVATAR.read_bytes()),),
            )
        if turn.turn_id % 3 == 0:
            heard = sum(1 for line in turn.history if line.role == "user") + 1
            yield Artifact(f"**Turn {turn.turn_id}**\nYou have spoken {heard} times so far.")
        yield f"Playing back {turn.text}."

    async def summarize(transcript: CallTranscript) -> str:
        said = [line for line in transcript.lines if line.role == "user"]
        cut = sum(1 for line in transcript.lines if line.role == "agent" and line.interrupted)
        seconds = sum(
            float(value) for line in said for value in re.findall(r"(\d+(?:\.\d+)?) seconds", line.text)
        )
        lines = [
            "**The parrot's call**",
            f"- You spoke {len(said)} times, {seconds:.1f} seconds in all.",
            f"- You cut me off {cut} times." if cut else "- I played everything back.",
        ]
        if transcript.artifacts:
            lines.append(f"- I showed you {len(transcript.artifacts)} things.")
        return "\n".join(lines)

    return CallAgent(
        stt=stt,
        reply=reply,
        tts=ParrotTTS(stt),
        greeting=greeting,
        summarize=summarize,
        settings=CallAgentSettings(
            idle_prompt="Are you still there?",
            idle_goodbye="I will hang up now. Bye!",
            limit_goodbye="That is all the time we have. Bye!",
            max_call_s=600,
        ),
    )


bot = Bot(
    description="Run the parrot: a call agent that plays back what it hears.",
    device_id="call-agent-demo-device",
    label="Parrot",
    state_file="/private/tmp/tao-call-agent-demo.json",
    avatar_file=str(AVATAR) if AVATAR.exists() else None,
    env_prefix="TAO_PARROT",
)
bot.call(parrot_agent(), max_calls=1)


@bot.message
def explain(chat: Chat) -> str | None:
    if chat.in_call or chat.call_summary:
        return None
    return "Call me: say something, and I will play it back. Talk over me to stop me."


def main() -> None:
    bot.run()


if __name__ == "__main__":
    main()
