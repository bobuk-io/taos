"""A QA bot for a client on a local Tao server: streams, Markdown, buttons, secrets, reactions.

    cd Bot && PYTHONPATH=. uv run python ../Client/TaoAndroid/tools/qa_bot.py \
        --base-url http://127.0.0.1:18734 --state-file /tmp/tao-qa-bot.json

It prints its account id (TAO_QA_ACCOUNT_ID=…): add it in the app by that id, then write "hi".
"""
from __future__ import annotations

import asyncio

from tao_bot.app import Bot, Chat

bot = Bot(
    description="Run the Android QA bot.",
    device_id="android-qa-bot-device",
    label="QA Bot",
    state_file="/tmp/tao-qa-bot.json",
    env_prefix="TAO_QA",
)

MENU = (
    "Hi! I test the Android client. Pick something:\n"
    ":::[Stream|Stream it=>stream] [Markdown|Show Markdown=>markdown] [Secret|Ask me a secret=>secret]\n"
    ":::[👍|React=>react] [Long|A long one=>long] [Dice|⚀=>dice]"
)

MARKDOWN = """# Heading one
## Heading two
Some **bold**, some _italic_, some `inline code` and a [link](https://example.com).

- first item
- second item
  continued
1. numbered
2. list

> A quote with **bold** inside.

```python
def hello():
    return "world"
```

| Name | Value |
|------|-------|
| alpha | 1 |
| beta | 22 |
"""

STREAM = (
    "Streaming a reply **word by word**, so the bubble grows while I type. "
    "Here is a list as well:\n\n- one\n- two\n- three\n\nAnd a final line with `code`."
)


async def chunks(text: str):
    for word in text.split(" "):
        await asyncio.sleep(0.12)
        yield word + " "


@bot.message
def message(chat: Chat):
    text = (chat.text or "").strip()
    command = text.lower()
    print(f"QA bot got {chat.message.envelope.message_id}: {text!r} button={chat.button}", flush=True)
    if command in {"hi", "hello", "/start", "start", "menu", "привет"}:
        return chat.reply(MENU)
    if command == "stream":
        return chat.stream(chunks(STREAM))
    if command == "markdown":
        return chat.reply(MARKDOWN)
    if command == "secret":
        return chat.request_secret("Enter a test PIN (it never reaches the chat)", "0000")
    if command == "react":
        return chat.react("👍")
    if command == "read":
        return chat.mark_read()
    if command == "long":
        return chat.reply("\n\n".join(f"Paragraph {n}: " + "lorem ipsum dolor sit amet " * 12 for n in range(1, 9)))
    if command in {"dice", "⚀"}:
        return chat.reply("Roll:\n:::[⚀] [⚁] [⚂] [⚃] [⚄] [⚅]")
    return chat.reply(f"You said: {text}\n:::[Menu|Menu=>menu]")


@bot.buttons
def buttons(chat: Chat):
    return message(chat)


@bot.secret
def secret(chat: Chat, response):
    print(f"QA bot got a secret of {len(response.text)} characters", flush=True)
    return chat.reply(f"Got your secret: {len(response.text)} characters. I will not repeat it.")


if __name__ == "__main__":
    bot.run()
