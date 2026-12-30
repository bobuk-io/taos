"""A bot that talks, from the Bot library (`tao_bot.CallAgent` as its own end-to-end test has it), for `TaoCallAgentAppTest`.

    BOT_PYTHON agent_bot.py URL ADMIN_TOKEN WORKDIR

Real broker, real LiveKit, scripted ears and tones for a voice: it greets with 523 Hz, answers the first thing it hears
with what it shows and a long 660 Hz sentence, and sums the call up. Prints `PEER {json}` once it is ready, and what the
library logs. Needs a Python with the library's `calls` extra (`uv sync --extra calls` in Bot).
"""
from __future__ import annotations

import asyncio
import json
import sys
import urllib.request
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

BOT = Path(__file__).resolve().parents[4] / "Bot"
sys.path.insert(0, str(BOT))

from tao_bot import Bot, Call  # noqa: E402
from tao_bot.app import Attachment  # noqa: E402
from tao_bot.call_agent import Artifact, CallAgent, CallAgentSettings, CallTranscript, CallTurn, EnergyVAD, ScriptedSTT, ToneTTS  # noqa: E402

PHOTO = BOT / "assets" / "echo-ear-avatar.png"


async def greeting(call: Call) -> str:
    return "Hello at 523 Hz for 4 s."


shown: list[str] = []


async def reply(turn: CallTurn) -> AsyncIterator[Any]:
    # A sound cut in two by the network is two turns; what it shows comes once.
    if shown:
        yield "A long one at 660 Hz for 30 s."
        return
    shown.append(turn.text)
    yield Artifact("", (Attachment(kind="image", filename="route.png", mime_type="image/png", data=PHOTO.read_bytes()),))
    yield Artifact("**Tomorrow in Kyiv**\nSunny, 14°\nWind 3 m/s\n\n[Forecast](https://example.com/kyiv)\n\n:::[Remind me|Remind me, please=>/remind]")
    yield "A long one at 660 Hz for 30 s."


async def summarize(transcript: CallTranscript) -> str:
    return f"**What we covered**\n- Tomorrow's weather, {len(transcript.artifacts)} shown"


async def main(url: str, admin_token: str, workdir: str) -> None:
    request = urllib.request.Request(f"{url}/v1/bot-api/bots", data=json.dumps({"display_name": "Weather"}).encode(), method="POST",
                                     headers={"content-type": "application/json", "x-tao-admin-token": admin_token})
    with urllib.request.urlopen(request, timeout=10) as response:
        account = json.loads(response.read())
    bot = Bot(base_url=url, label="Weather", state_file=str(Path(workdir) / "agent.json"), token=account["token"], long_poll_wait=1.0)
    bot._parsed_args = True  # these arguments are not the library's
    bot.message(lambda chat: print(f"MESSAGE {chat.text}", flush=True))
    bot.call(CallAgent(stt=ScriptedSTT(["the weather"] * 8, sample_rate=16_000), reply=reply, tts=ToneTTS(sample_rate=24_000), vad=EnergyVAD,
                       greeting=greeting, summarize=summarize, settings=CallAgentSettings()))
    running = asyncio.create_task(bot.run_async())
    await asyncio.wait_for(bot.wait_ready(), 30)
    print("PEER " + json.dumps({"account_id": account["account_id"]}), flush=True)
    await running


asyncio.run(main(*sys.argv[1:4]))
