# tao-silence-bot

A Python library for bots on a TaoS server: a bot is an ordinary client, and the library does the
keys, signatures, encryption, reconnects and acknowledgements.

```python
from tao_bot import Bot, Chat

bot = Bot(label="Echo Bot", base_url="http://127.0.0.1:1033", state_file="echo-bot.json")


@bot.message
def echo(chat: Chat):
    return chat.reply(chat.text)


bot.run()
```

The guide is `docs/python-bot-library.md` in the repository.

## Installing

Python 3.12 or newer. From a checkout, or straight from the repository:

```bash
pip install ./Bot
pip install "tao-silence-bot @ git+<repository URL>#subdirectory=Bot"
```

Voice calls need the native media libraries of the `calls` extra: `pip install "./Bot[calls]"`.

## Commands

Installing the library installs the bots and tools it comes with. Each takes `--help`.

| Command | What it is |
|---|---|
| `tao-bot-echo` | answers every message with itself |
| `tao-bot-riddle` | a riddle: guess the number |
| `tao-bot-llm` | a chat with a language model over OpenRouter (`OPENROUTER_API_KEY`) |
| `tao-bot-call-echo` | a voice call that plays back what it hears (`calls` extra) |
| `tao-bot-call-agent` | the demo call agent, a parrot (`calls` extra) |
| `tao-bot-moderation` | sends a message as an account through the admin API |

In a checkout the same run as modules: `uv run python -m tao_bot.echo`.

## Developing

```bash
uv sync
uv run pytest
uv build
```
