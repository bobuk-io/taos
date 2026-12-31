# Taps in TaoS

[`examples/taos/taps_bot.py`](../examples/taos/taps_bot.py) is a TaoS bot that

- writes the Telegram messages and SMS your rules match into the chats of the people you name;
- tells who is calling the old phone and, if the rule says so, **rings that person in TaoS**: they answer there and talk
  to the caller, wherever they are;
- after such a call asks whether to keep its recording, and sends a kept one into the chat;
- has a **Mini App with Taps' settings**: the passphrase, Telegram, the phone, the rules.

It is an example to run as it is or to change: one file of Python and one page.

## Two accounts, and why

| | Holds its own keys | Carries |
|---|---|---|
| **the bot** | yes: its chats and calls are end-to-end encrypted | the messages, the calls, the recordings, and everything secret you type |
| **the settings bot** | no: the TaoS server has them | the Mini App |

The TaoS server keeps a Mini App and can read it ([mini-apps.md](../../docs/mini-apps.md#privacy-boundary)). So the app shows
only how things stand, the phone's name, the names from `TAPS_BOT_PEOPLE` and the rules with their senders and words. What is secret is
asked for in the encrypted chat, in a field that does not stay there: the passphrase, Telegram's `api_id` and `api_hash`, its code and its password.

Whoever controls the server could also make up what the app sends. That can add a rule for one of the people you named, remove
rules, lock Taps, pair or forget a phone. It cannot send a match anywhere else, read one, or get a secret, and the bot
tells the owner in the encrypted chat about every rule and every such change. If that is still too much, leave the settings bot out: Taps' own page does the same.

## Setting it up

On the machine Taps runs on ([install.md](install.md)), with Python 3.12 or newer and [uv](https://docs.astral.sh/uv/). You need
an invitation to your TaoS server for the bot and, for the settings, the server's admin token once.

1. The settings bot (skip it to do without the Mini App). The answer holds its `token`, shown this once:

   ```sh
   curl -sX POST https://chat.example.org/v1/bot-api/bots -H "x-tao-admin-token: $TAO_ADMIN_TOKEN" \
     -H 'content-type: application/json' -d '{"display_name": "Taps settings"}'
   ```

2. `~/.config/taps/taos-bot.env`, readable only by you (`chmod 600`):

   ```sh
   TAO_SERVER=https://chat.example.org
   TAPS_BOT_INVITE_CODE=…            # the first start only
   TAPS_SETTINGS_BOT_TOKEN=…         # from step 1
   TAPS_BOT_LANGUAGE=en              # what the bot writes in: en, ru or uk
   TAPS_BOT_PEOPLE=
   ```

3. Start it by hand and look at what it prints: `TAPS_BOT_ACCOUNT_ID=…` is the bot.

   ```sh
   cd ~/taos/Taps
   set -a; . ~/.config/taps/taos-bot.env; set +a
   uv run --script examples/taos/taps_bot.py
   ```

4. Everybody who is to get something adds the bot in TaoS by that id and writes to it. It answers with their account id. Put
   the ids into the file, **yourself first**: the first one is the owner, the only one who gets the settings.

   ```sh
   TAPS_BOT_PEOPLE=Anna=5Kd3…,Mom=9fGh…
   ```

5. Start it again and write `/settings` to the bot. The first time it sends the settings bot's contact: add it, and write `/settings`
   once more. The app also stays among your Apps.

To have it start with the machine, `~/.config/systemd/user/taps-bot.service`:

```ini
[Unit]
Description=Taps in TaoS
After=taps.service

[Service]
WorkingDirectory=%h/taos/Taps
EnvironmentFile=%h/.config/taps/taos-bot.env
ExecStart=%h/.local/bin/uv run --script examples/taos/taps_bot.py
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload && systemctl --user enable --now taps-bot
```

After a start of the machine Taps is locked, and the bot asks the owner for the passphrase by itself.

## Calls

A call rule with "Ring in TaoS too" needs a server with calls ([admin-guide.md](../../docs/admin-guide.md)) and Taps installed with its `phone` extra,
as `install.sh` does. The phone keeps ringing until the person answers in TaoS; if nobody does, it rings on as if nothing had happened. One call
is carried at a time. A caller hears nothing about the recording: mind the law where you live.

## The rest of the settings

| | |
|---|---|
| `TAPS_URL`, `TAPS_TOKEN` | Taps' address and its page's token. Read from `~/.config/taps/config.toml` when not set. |
| `TAPS_BOT_LISTEN` | where Taps posts to; `127.0.0.1:8471`. Everything there needs a token the bot makes from Taps' own. |
| `TAPS_BOT_STATE` | the bot's keys and state; `~/.local/share/taps-bot`. Keep a copy: without it the bot is a new account. |
| `TAPS_BOT_NAME` | the bot's name; `Taps` |

Rules made in the app post to the address in `TAPS_BOT_LISTEN` with that token. After changing either, or `config.toml`'s token, make them again.
