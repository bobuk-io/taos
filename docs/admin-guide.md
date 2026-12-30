# Running your own TaoS server

This guide takes you from an empty machine to a server your people use, and then through its upkeep.
Every setting is described in [settings.md](settings.md); push notifications have a page of their own,
[push.md](push.md). Read its first section before you invite anybody: **a server of your own does not
wake the published apps while they are closed.**

- [What you need](#what-you-need)
- [Install](#install)
- [HTTPS](#https)
- [The first admin](#the-first-admin)
- [Inviting people](#inviting-people)
- [Everyday administration](#everyday-administration)
- [Bots](#bots)
- [Calls](#calls)
- [Maps and AI](#maps-and-ai)
- [Files and disk space](#files-and-disk-space)
- [Backup and restore](#backup-and-restore)
- [Updating](#updating)
- [Moving to another name](#moving-to-another-name)
- [Watching over it](#watching-over-it)
- [Security checklist](#security-checklist)
- [When something does not work](#when-something-does-not-work)

## What you need

- A Linux machine with Docker and its Compose plugin. The broker is one process with one SQLite
  file; a household fits on the smallest virtual server.
- A **host name of its own**, for example `chat.example.org`. TaoS runs at the root of a host, not
  under a path such as `example.org/taos`.
- A reverse proxy with a certificate for that name. The apps take only `https://` servers.
- Disk space for the files people send. The broker does not delete files by age.

One server is one process: do not start two on the same database, and do not put several behind a
load balancer.

## Install

```bash
git clone https://github.com/bobuk-io/taos.git
cd taos
cp .env.example .env
chmod 600 .env
```

Fill in the three values at the top of `.env`:

```bash
# TAO_PUBLIC_BASE_URL is your address: https://chat.example.org
openssl rand -hex 32                                  # TAO_ADMIN_TOKEN
openssl rand -base64 32 | tr '+/' '-_' | tr -d '='    # TAO_BOT_MASTER_KEY
```

- `TAO_ADMIN_TOKEN` is the operator's password for the server. Whoever has it can make invitations,
  delete accounts and download the whole database. It must be at least 32 characters; a shorter one,
  or the example's placeholder, counts as unset.
- `TAO_BOT_MASTER_KEY` encrypts the keys of [token bots](#bots) in the database. **Keep a copy of it
  apart from the backups**: a restored server cannot run those bots without it.

Then start it:

```bash
docker compose up -d --build
docker compose logs
curl http://127.0.0.1:1033/health
```

The log says `TaoS server listening on http://0.0.0.0:1033`. The port is published on `127.0.0.1`
only: people come in through the proxy.

<details>
<summary>Without Docker</summary>

Build it with a current stable Rust and a C compiler, and run the one binary:

```bash
cd Server
cargo build --release --locked
sudo install target/release/tao-silence-server /usr/local/bin/
sudo useradd --system --home-dir /var/lib/taos --create-home taos
```

```ini
# /etc/systemd/system/taos.service
[Unit]
Description=TaoS broker
After=network-online.target
Wants=network-online.target

[Service]
User=taos
EnvironmentFile=/etc/taos.env
Environment=TAO_BIND=127.0.0.1:1033
Environment=TAO_DB=/var/lib/taos/tao-silence.sqlite3
ExecStart=/usr/local/bin/tao-silence-server
Restart=on-failure
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/taos

[Install]
WantedBy=multi-user.target
```

`/etc/taos.env` is your `.env`, readable by root only. The web pages and SQL are inside the binary.

</details>

## HTTPS

**Caddy** gets and renews the certificate by itself, and passes WebSockets without being told:

```text
chat.example.org {
    reverse_proxy 127.0.0.1:1033
}
```

**nginx**:

```nginx
server {
    listen 443 ssl;
    server_name chat.example.org;
    ssl_certificate     /etc/letsencrypt/live/chat.example.org/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/chat.example.org/privkey.pem;

    # The broker has its own limits; files go up in parts of up to 64 MiB, base64 for some clients.
    client_max_body_size 100m;

    location / {
        proxy_pass http://127.0.0.1:1033;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        # The live socket.
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        # Long polls wait up to 60 s, which is nginx's default limit too.
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        # Uploads and the backup are streamed, not collected on the proxy's disk first.
        proxy_request_buffering off;
        proxy_buffering off;
    }
}

# In the http block:
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
```

What any proxy must do:

- pass WebSocket upgrades (`GET /v1/live/...`). The broker pings each socket every 20 seconds, so an
  idle limit of a minute is enough;
- pass the path and the query unchanged: requests are signed over both;
- add the caller's address as the **last** entry of `X-Forwarded-For`. The broker limits guessing of
  transfer codes by that address; without the header everybody looks like one caller, the proxy.

Check from another machine:

```bash
curl https://chat.example.org/v1/server-info
```

The answer must carry `"public_url":"https://chat.example.org"`. If the field is missing, the broker
did not accept `TAO_PUBLIC_BASE_URL`; the log says why.

## The first admin

A TaoS server is always invitation-only, so the first account needs an invitation too. You make it
with the operator's token. On the server, in the directory with `.env`:

```bash
setting() { sed -n "s/^$1=//p" .env; }
TAO_PUBLIC_BASE_URL=$(setting TAO_PUBLIC_BASE_URL) TAO_ADMIN_TOKEN=$(setting TAO_ADMIN_TOKEN)

curl -sS -X POST "$TAO_PUBLIC_BASE_URL/v1/server-admin/invites" \
  -H "x-tao-admin-token: $TAO_ADMIN_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"label": "First admin", "circle": "member", "expires_in_hours": 24}'
```

1. Open the `https_link` of the answer on your phone or computer. The page tells how to install TaoS
   and opens it with the invitation. If the app is installed already, choose **I Have an Invitation**
   on its first screen and paste the link, or the `token` that starts with `taos1:`.
2. Pick a name. You now have an account.
3. Copy its id from **Settings › Account**. It is about 43 letters and digits, and is not a secret.
4. Put it into `.env` as `TAO_ADMIN_ACCOUNT_ID=...` and restart: `docker compose up -d`.

**Server Admin** appears in your app, pinned under Apps. A server has one admin; to hand it to someone
else, change the variable and restart.

Your account's keys live only on your devices. Add a second device (**Transfer to Another Device** in
Settings) as soon as you can: nobody, the server included, can restore an account whose last device is lost.

## Inviting people

In **Server Admin › Invitations** you make an invitation and send the ready message with it. Somebody next to
you who already has TaoS can scan it instead: under the message is its Baukode, TaoS's own code of colored
shapes, read inside the app (**I Have an Invitation**) and not by the phone's ordinary camera. Each invitation
has:

- a **circle**: `member` for your own people, `outer` for guests. An outer account is never in the
  shared chat **We**, gets no file vault, and may use AI only as far as `TAO_AI_DAILY_LIMIT_OUTER`
  allows. You can change an account's circle later;
- a number of uses (1 to 50) and a lifetime (1 hour to 30 days, a week by default).

Whoever registers with your invitation becomes your contact at once. Revoking an invitation does not
touch the accounts already made with it. The `curl` command above does the same without the app.

For the invitation page to offer the apps, tell it where they are:

- `TAO_INSTALL_URL_IOS`: the TestFlight or App Store link;
- `TAO_INSTALL_URL`: a page with the other builds;
- or `TAO_DOWNLOADS_DIR`: a directory of builds this server hands out itself to people with a valid
  invitation ([its layout](protocol.md#downloads)).

The pages `/privacy`, `/terms` and `/support` are served by your server and speak for you. Read them,
and set `TAO_SUPPORT_EMAIL` to the address they should name.

## Everyday administration

Server Admin shows the version, statistics and settings (secrets only as "set") and lets you:

- choose who is in **We**, the shared chat of the server, and make groups;
- see each account's devices and what the server keeps for it, remove a device, delete an account;
- **wipe** a lost device, which erases TaoS on it when it next connects;
- **freeze** an account and unfreeze it;
- read reports that people sent about messages;
- exempt a device from the app lock.

There is also a small panel at `https://chat.example.org/admin`, which asks for the operator's token.
It shows accounts, chats and encrypted envelopes. **Nobody can read messages there**: the server does
not have the keys. The exact API is in [protocol.md](protocol.md#server-admin).

What you can see as the operator: who has an account and which devices, who writes to whom and when,
the sizes of messages and files, public names and avatars, and everything in chats with
[token bots](#bots). What you cannot see: the text, the files and the calls between people.

## Bots

There are two kinds, and the difference is who holds the keys.

**A bot with its own keys** is an ordinary, end-to-end encrypted account. It registers with an
invitation, as a person does:

```python
from tao_bot import Bot, Chat

bot = Bot(label="Echo Bot", base_url="https://chat.example.org", state_file="echo-bot.json")


@bot.message
def echo(chat: Chat):
    return chat.reply(chat.text)


bot.run()
```

```bash
TAO_INVITE_CODE=<the invitation's code> python echo_bot.py
```

The code is needed only for the first start. `echo-bot.json` holds the bot's keys: keep it private and
back it up. Never give a bot the operator's token. One such bot may be the bot of groups:
`TAO_GROUP_BOT_ACCOUNT_ID`.

A bot on the same machine or in the same Compose project often reaches the broker by an internal
address such as `http://taos:1033`. Requests are signed for the address they are sent to, so the broker
must know that name, or it answers `401 wrong_host`:

```bash
TAO_REQUEST_HOST_ALIASES=http://taos:1033
```

**A token bot** lets the server hold its keys and gives the author a bearer token and plain text.
**The server can read chats with such a bot.** You create it with the operator's token:

```bash
curl -sS -X POST "$TAO_PUBLIC_BASE_URL/v1/bot-api/bots" \
  -H "x-tao-admin-token: $TAO_ADMIN_TOKEN" -H 'content-type: application/json' \
  -d '{"display_name": "Reminder"}'
```

The token is shown once. Both kinds are described in
[python-bot-library.md](python-bot-library.md) and [protocol.md](protocol.md#bot-api-server-trusted-bots).

## Calls

Voice and video calls go through [LiveKit](https://docs.livekit.io/home/self-hosting/deployment/), a
media server you run beside the broker. The media is end-to-end encrypted: LiveKit sees addresses and
times, not the conversation. A minimal `livekit.yaml`:

```yaml
port: 7880
rtc:
  tcp_port: 7881
  udp_port: 7882
  use_external_ip: true
keys:
  taos: <a secret of at least 32 characters>
```

- Put port 7880 behind your proxy under a name of its own, for example `rtc.chat.example.org`.
- Open TCP 7881 and UDP 7882 in the firewall; media does not go through the proxy.
- Give the broker the same key and secret:

```bash
TAO_LIVEKIT_URL=wss://rtc.chat.example.org
TAO_LIVEKIT_API_KEY=taos
TAO_LIVEKIT_API_SECRET=<the same secret>
```

All three must be set. After a restart `GET /v1/server-info` lists `calls` and `calls-video`, and the
apps show the call buttons. The broker itself also connects to that address, so it must be reachable
from inside the container. Ringing a closed app needs [push](push.md).

## Maps and AI

Both are off until you set them up, and both send data to somebody else:

- **Maps**: `TAO_MAP_STYLE_URL` is a MapLibre style URL from a tile provider. The provider sees which
  area a person looks at; the broker does not.
- **AI**: `TAO_AI_PROVIDER` (`openrouter` or `openai`) and `TAO_AI_API_KEY`. The text a person sends
  to it is readable by your server and the provider, and you pay for it: set `TAO_AI_DAILY_LIMIT`,
  which counts completions per account a day and is unlimited when unset.

## Files and disk space

Files are stored encrypted in `files/` beside the database (`TAO_FILE_DIRECTORY` moves them). They are
not deleted by age. Limit an account's total with `TAO_FILE_OWNER_QUOTA_BYTES`; a server open to
strangers should have one. Server Admin can look for files no message points at any more. Message
history is kept whole unless `TAO_HISTORY_LIMIT` is set.

## Backup and restore

The broker makes a consistent copy of everything it keeps while it goes on serving:

```bash
#!/bin/sh
# /usr/local/bin/taos-backup, from cron every night
set -eu
umask 077
TAO_ADMIN_TOKEN=$(sed -n 's/^TAO_ADMIN_TOKEN=//p' /opt/taos/.env)
to=/var/backups/taos/taos-$(date +%Y%m%d).tar
curl -fsS -H "x-tao-admin-token: $TAO_ADMIN_TOKEN" -o "$to.part" http://127.0.0.1:1033/v1/admin/backup
mv "$to.part" "$to"
find /var/backups/taos -name 'taos-*.tar' -mtime +14 -delete
```

Copy the result to another machine. Keep `.env` too, separately: it holds `TAO_BOT_MASTER_KEY`, which
is not in the archive. Do not copy the `.sqlite3` file of a running server by hand: its latest changes
are in a second file beside it.

The archive has the manifest, the database and the files. The messages in it are still encrypted, but
who wrote to whom is not. Treat it as private.

To restore, stop the broker, put the contents in place and start it:

```bash
docker compose stop
mkdir restore && tar -xf taos-20270101.tar -C restore
docker compose run --rm --user root --entrypoint sh -v "$PWD/restore:/restore:ro" taos -c '
  mkdir -p /data/before-restore
  mv /data/tao-silence.sqlite3* /data/before-restore/
  if [ -d /data/files ]; then mv /data/files /data/before-restore/; fi
  cp /restore/tao-silence.sqlite3 /data/
  if [ -d /restore/files ]; then cp -R /restore/files /data/files; fi
  chown -R 1000:1000 /data'
docker compose up -d
```

What was there before is left in `/data/before-restore`; delete it once you are satisfied. Try a
restore before you need one.

People's devices keep their own history. Messages sent after the backup was made are missing on the
restored server, and an account made after it must be registered again.

## Updating

```bash
taos-backup                      # the script above
git pull
docker compose up -d --build
docker compose logs --tail 20
```

The database is brought to the new version at the first start; the apps reconnect by themselves. This
only goes forward: **an older broker refuses a newer database**. To go back, restore the backup made
before the update together with the older version.

Update the broker before the apps. New apps work with an older broker and hide what it lacks, but the
other order is the tested one.

## Moving to another name

The apps follow `public_url` when it changes, as long as they can still reach the old name:

1. Point the new name at the server and let the proxy serve both.
2. Set `TAO_PUBLIC_BASE_URL` to the new address and add the old one to `TAO_REQUEST_HOST_ALIASES`.
3. Restart. Keep the old name working until every device has connected at least once.

## Watching over it

- `GET /health` answers `200` while the broker runs. The container has a health check of its own.
- The log has a line for every write, every refusal and every ordinary read. Polls are counted in one
  summary line every five minutes. Lines name the kind of route (`GET /v1/invites/{code} 404`), never
  codes or account ids.
- Problems of the optional parts are said at start and do not stop the broker: `APNs disabled: ...`,
  `FCM disabled: ...`, `calls disabled: ...`, `AI gateway disabled: ...`.
- The admin gets a message from the server when the operator's token is guessed at.

## Security checklist

- Port 1033 is not reachable from outside, only the proxy is.
- `.env` is readable by you alone, and no bot or website has the operator's token.
- To change `TAO_ADMIN_TOKEN`, put a new one into `.env` and restart; nothing else depends on it.
  `TAO_BOT_MASTER_KEY` cannot be changed without losing the token bots.
- Backups are stored as carefully as the server.
- You read the announcements of new versions and update.
- Once Server Admin › Server › **Request Signatures** shows that no device has used v1 for a week, set
  `TAO_REQUEST_MIN_VERSION=v2`.

## When something does not work

| What you see | What it is |
| --- | --- |
| `503 admin API disabled` | `TAO_ADMIN_TOKEN` is unset, shorter than 32 characters or still the placeholder. The log says which. |
| `401 invalid admin token` | The token in the request is not the one the broker started with. Did it restart after you changed `.env`? |
| `429 too many admin token attempts` | More than ten wrong tokens in a minute. The right one is still taken. |
| `403 invite_required` or `invite_invalid` | No invitation, or it expired, was revoked or is used up. Make a new one. |
| `401 wrong_host` | The client reaches the broker by an address that is not `TAO_PUBLIC_BASE_URL`. Use that one, or add the address to `TAO_REQUEST_HOST_ALIASES`. |
| `400 clock_skew` | The clock of the device or of the server is wrong. |
| Invitations have no link, only a code | `TAO_PUBLIC_BASE_URL` is unset or was refused: it must be `https://` and a host, with no path. |
| Messages arrive only after a delay | The proxy does not pass WebSockets; the apps fall back to polling. |
| `413` when sending a file | The proxy's limit is too low (`client_max_body_size`). |
| Server Admin does not appear | `TAO_ADMIN_ACCOUNT_ID` is not the id of an existing person on this server, or the broker was not restarted. |
| No notifications while the app is closed | See [push.md](push.md). |
| `the database has schema N and this broker knows only M` | An older broker was started on a newer database. Start the newer one, or restore the backup. |
| Calls connect but there is no sound | TCP 7881 and UDP 7882 of LiveKit are closed in the firewall. |
