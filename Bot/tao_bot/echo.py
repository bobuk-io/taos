from __future__ import annotations

from .app import Bot, Chat

bot = Bot(
    description="Run a TaoS echo bot.",
    device_id="echo-bot-device",
    label="Echo Bot",
    state_file="/private/tmp/tao-echo-bot.json",
    env_prefix="TAO_ECHO",
)


@bot.message
def echo(chat: Chat) -> bytes:
    print(f"echoed {chat.message.envelope.message_id}: {chat.text}", flush=True)
    return chat.reply_raw()


@bot.buttons
def echo_button(chat: Chat) -> bytes:
    print(f"echoed button {chat.message.envelope.message_id}: {chat.text}", flush=True)
    return chat.reply_raw()


def main() -> None:
    bot.run()


if __name__ == "__main__":
    main()
