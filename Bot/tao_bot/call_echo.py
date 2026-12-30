"""A bot to call: it answers and says back what it hears, and on "call me" it rings the person,
plays a short tune and hangs up. Needs the calls extra (``uv sync --extra calls``)."""

from __future__ import annotations

from .app import Bot, Chat
from .calls import Call

bot = Bot(
    description="Run a TaoS bot that takes calls and echoes the caller.",
    device_id="call-echo-bot-device",
    label="Call Echo Bot",
    state_file="/private/tmp/tao-call-echo-bot.json",
    env_prefix="TAO_CALL_ECHO",
)


@bot.call
async def echo(call: Call) -> None:
    await call.answer()
    async for frame in call.audio():
        await call.play_frame(frame)


@bot.message
async def ring_back(chat: Chat) -> str | None:
    if chat.text.strip().lower() != "call me":
        return 'Call me and I will say back what I hear, or write "call me" and I will ring you.'
    call = await chat.call()
    if call.answered:
        for frequency in (523.25, 659.25, 783.99):
            await call.play_tone(frequency, 0.3)
        await call.hangup()
    return None


def main() -> None:
    bot.run()


if __name__ == "__main__":
    main()
