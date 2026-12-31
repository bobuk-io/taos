# TaoS

TaoS is a small end-to-end encrypted messenger for people and bots, made for a household or a small
team that runs its own server.

![TaoS on a Mac with a family group open, and on an iPhone with a contact's Baukode](images/taos.webp)

The server is a delivery broker. It knows accounts, devices, who writes to whom and when, and it keeps
encrypted envelopes until they are delivered. It does not get private keys and cannot read messages,
files or calls between people. (Chats with [token bots](docs/admin-guide.md#bots) are the deliberate
exception.)

What it does: one-to-one chats, groups, files, voice messages, voice and video calls, threads, reactions,
edits, several devices per account, bots and small bot-made apps, invitations, and an admin app inside the
messenger.

## What is here

| | |
| --- | --- |
| `Server/` | The broker: Rust, axum and SQLite in one binary. |
| `Bot/` | `tao-silence-bot`, the Python library for bots, with a few example bots. |
| [`Taps/`](Taps/README.md) | A home service in Python that watches a Telegram account and an old phone, and posts what your rules match to webhooks. It works without TaoS. |
| [`Client/TaoS/`](Client/TaoS/README.md) | The apps for iPhone, iPad and Mac: Swift and SwiftUI. |
| [`Client/TaoAndroid/`](Client/TaoAndroid/README.md) | The Android app: Kotlin and Compose. |
| [`Client/TaoWindows/`](Client/TaoWindows/README.md) | The Windows app: C# and WinUI 3. |
| [`Client/tao-core/`](Client/tao-core/README.md) | Keys, signatures and encryption in Rust, for Android and Windows. |
| [`Baukode/`](Baukode/README.md) | The code of colored shapes the apps show and scan instead of a QR code: the format, a reference in JavaScript and test data. |
| `docs/` | The protocol and the guides. |

## Get the apps

- **iPhone and iPad:** the [public beta on TestFlight](https://testflight.apple.com/join/P6kbzzF3).
- **Mac, Android, Windows:** the newest build in [Releases](https://github.com/bobuk-io/taos/releases). Its notes say what each
  one needs. The Windows app has no calls yet.

They ask for an invitation to a server, and have none built in. Each app has a README that says how to build it yourself.

**Know this before you start:** a server of your own cannot send push notifications to the published
apps; your own builds of the apps, with your own keys, get them. [docs/push.md](docs/push.md) says what
that means on each platform.

## Run a server

You need Docker, a host name of its own and a reverse proxy with a certificate.

```bash
git clone https://github.com/bobuk-io/taos.git && cd taos
cp .env.example .env     # fill in the first three values
docker compose up -d --build
```

[docs/admin-guide.md](docs/admin-guide.md) goes on from here: the proxy, the first admin, invitations,
calls, backups and updates. Every setting is in [docs/settings.md](docs/settings.md).

## Write a bot

```python
from tao_bot import Bot, Chat

bot = Bot(label="Echo Bot", base_url="https://chat.example.org", state_file="echo-bot.json")


@bot.message
def echo(chat: Chat):
    return chat.reply(chat.text)


bot.run()
```

A bot is an ordinary encrypted account and registers with an invitation, like a person. See
[Bot/README.md](Bot/README.md) and [docs/python-bot-library.md](docs/python-bot-library.md).

## Watch a Telegram account or an old phone

[Taps](Taps/README.md) runs on a small Linux machine at home. It reads the messages of a Telegram account and the SMS and
calls of a phone paired over Bluetooth, and posts those your rules match, such as a bank's one-time codes, to any webhook.
With [its bot](Taps/docs/taos.md) they arrive in TaoS, the phone's calls ring there, and a Mini App has the settings.

## Work on it

```bash
cd Server && cargo test      # the broker
cd Bot && uv run pytest      # the bot library
cd Taps && uv run --all-extras pytest   # the home service
cd Client/tao-core && cargo test
node --test Baukode/test/*.test.js Server/web/test/*.test.js
```

[CONTRIBUTING.md](CONTRIBUTING.md) has the rest; [docs/protocol.md](docs/protocol.md) is the contract
between the broker, the apps and the bots. Report security problems as [SECURITY.md](SECURITY.md) says.

## Licence

[MIT](LICENSE): do what you like with it, and keep the notice. These came from others and keep their own
licence: `Client/TaoS/Vendor/textual` (MIT), the Gradle wrapper (Apache 2.0) and the fonts of the broker's pages in
`Server/web/fonts` (SIL Open Font License 1.1).
