# The API

Everything the page does goes through this API, so a script or a controller can do it too. Every path under
`/api/` needs the config's `[web] token` as `Authorization: Bearer <token>` — or the page's session cookie,
which `POST /api/session` sets; a request authenticated by the cookie must also send `X-Taps: 1` to change
anything. Bodies are JSON; errors are `{"error": "…"}`. An action answers with the whole status (below), or
409 when it does not fit the state the service is in.

## Signing in to the page

| | |
|---|---|
| `POST /api/session` `{"token"}` | sets the session cookie (30 days, HttpOnly, SameSite=Strict); 401 for a wrong token |
| `DELETE /api/session` | forgets it |

## The service

`GET /api/status` →

```json
{
  "service": {"state": "unlocked", "page": "https://taps.example.org"},
  "telegram": {"state": "running", "error": "", "account": "Ann Example (id 7)", "prompt": null, "api_id": 1234567},
  "phone": {"address": "AA:BB:CC:DD:EE:FF", "name": "Old iPhone", "calls": true, "messages": true, "battery": 4, "reconnecting": false, "call": false, "error": "",
            "pairing": {"state": "idle", "error": "", "name": "", "passkey": null, "machine": "", "car_kit": true, "seconds_left": 0}},
  "link": {"url": "wss://controller.example.org/api/taps/link", "connected": true, "error": ""},
  "senders": {"a1b2c3": {"chat_id": 42, "title": "ACME Bank"}},
  "activity": [{"at": 1800000000, "source": "sms", "rule": "a1b2c3", "sender": "ACMEBANK", "outcome": "done"}]
}
```

`service.state` is `new` (no passphrase yet), `locked` or `unlocked`. `link` is `null` without a controller.
`phone.battery` is how full the phone says it is, 0 to 5; `null` while calls are not connected. `phone.call` is
true while a call is on the phone — ringing, being carried or made — or one is being placed (below).
`senders` says which chat each Telegram rule's sender turned out to be. `activity` is what the rules posted
since the service started, newest first — never the text; `outcome` is `done`, `retry` or `drop`.

| | |
|---|---|
| `POST /api/setup` `{"passphrase"}` | the first time: chooses it (8+ characters) and unlocks |
| `POST /api/unlock` `{"passphrase"}` | 403 for a wrong one |
| `POST /api/lock` | stops Telegram and forgets the keys |
| `GET /api/log?limit=100&skip=0` | `{"entries": [...]}`, newest first; 423 while locked |

A log entry is `{"at", "kind": "call", "id", "date", "number", "name", "forwarded": [rule ids]}` or `{"at",
"kind": "sms", "id", "date", "sender", "name", "text", "forwarded"}`. A carried call adds `"note"` (how it went) and
`"recording"`; one the phone made for a controller (`POST /api/phone/dial`) has `"direction": "out"`.

## Rules

| | |
|---|---|
| `GET /api/rules` | `{"rules": [...], "default_payload": "…"}` |
| `POST /api/rules` `{"source", "sender", "words", "pattern", "deliver"}` | 201 `{"rule"}`, or 400 saying what is wrong |
| `DELETE /api/rules/{id}` | 404 when there is no such rule |

`source` is `telegram`, `sms` or `call`. `sender`: for Telegram an `@username`, a t.me link or a numeric
chat id; for the phone a number (two of nine digits or more are the same when their last nine digits are),
the sender's name as the phone shows it, or `""` for anyone. A call rule takes no words and no pattern.
`deliver` is `{"url", "payload", "token"}`; the API shows `token` back only as `true` or `false`.

## Telegram

`telegram.state` is `unconfigured`, `locked` (the service is), `signed_out`, `stopped` (a session that is not
running: see `error`), `starting`, `asking` or `running`.

| | |
|---|---|
| `PUT /api/telegram` `{"api_id", "api_hash"}` | the application, from my.telegram.org |
| `DELETE /api/telegram` | forgets the application and the local session |
| `POST /api/telegram/sign-in` | signs in, or starts a stopped session |
| `POST /api/telegram/answer` `{"value"}` | answers `prompt` while `asking`; an empty value asks for the code again |
| `POST /api/telegram/logout` | ends the session on Telegram's side and deletes it |
| `GET /api/telegram/chats` | `{"chats": [{"id", "title", "username"}]}` while running |

While `asking`, `prompt` is `{"text", "secret", "notes", "resend"}`: what Telegram wants ("Phone number
(+…)", "Code", "Telegram password (hint: …)"), whether to hide it, what Telegram said (where it sent the
code, that a code was wrong), and whether it can send the code again.

## The phone

| | |
|---|---|
| `POST /api/phone/pair` | the machine becomes visible and pairable for five minutes |
| `POST /api/phone/pair/confirm` `{"accept"}` | while `pairing.state` is `confirm`: the codes match, or not |
| `POST /api/phone/pair/cancel` | stops pairing |
| `DELETE /api/phone` | disconnects the phone and forgets it, so another can be paired |
| `POST /api/phone/reconnect` | drops the phone's link and brings it back; 409 saying why during a call or pairing, or while one is under way |
| `POST /api/phone/dial` `{"number", "bridge", "token"}` | has the phone call `number` for whoever answers in the room `bridge` names ([Calls](#calls)); 202 `{"call": {"id", "number", "name"}}`, 400 for a number or a bridge that will not do, 409 saying why when the phone is not connected for calls or a call is on it |

`pairing.state` is `idle`, `waiting` (pick `machine` on the phone), `confirm` (compare `passkey`) or
`failed` (`error`). `car_kit` is false when the machine's Bluetooth is not set up as a car kit.

A reconnect answers at once with the status; `phone.reconnecting` stays `true` until the phone is back for
calls and messages, or for 30 s if it does not come back.

## The link to a controller

| | |
|---|---|
| `PUT /api/link` `{"url", "token"}` | connect to a controller: `wss://…` and the token it gave |
| `DELETE /api/link` | disconnect |

The service opens a WebSocket to `url` with `Authorization: Bearer <token>`, says
`{"type": "hello", "page", "version"}`, and answers every `{"type": "request", "id", "method", "path",
"body"}` with `{"type": "response", "id", "status", "body"}` from this API, as if the controller held the
page's token (except `/api/session`). A dropped link is opened again after a pause that grows to a minute.

## Backup

`GET /api/backup` hands over the config and the data directory as one tar.gz, for a controller to keep — while
the service is locked as well, since what is sealed stays sealed in it:

```json
{"format": 1, "version": "0.3", "created_at": "2026-11-07T12:00:00+00:00",
 "files": [{"path": "config/config.toml", "bytes": 123}, {"path": "state/rules.json", "bytes": 456}],
 "sha256": "…", "archive": "…"}
```

`archive` is the tar.gz in base64, `sha256` the hash of its bytes (hex), and `files` what is in it, in order:
`config/config.toml`, the config file, then `state/<path>` for every file in the data directory —
`settings.json`, `rules.json`, `delivered.json`, `vault.json`, `journal.jsonl`, `phone/state.json`,
`telegram/state.json`, `telegram/salt`, … — but the Telegram session (`telegram/tdlib`, `telegram/files`:
signing in again is cheap, and the session is the whole account), the recordings and temporary files. Each
file is read once; a log line being appended meanwhile is left for the next backup. `version` is the one the
link's hello says: a service before 0.3 has no backups.

413 when the archive is more than 2 MB: it travels over the link as one message, a third bigger in base64
(a controller has to take messages of up to 4 MB), and it is some 20 KB. The tokens in it — the page's, the webhooks', the controller's — are as they are on
disk. `taps restore` puts a backup back, the tar.gz or this JSON ([install.md](install.md#backing-up)).

## Webhooks

A match is posted to its rule's `url` with the rendered payload: JSON whose strings had placeholders filled
in — `{{text}}`, `{{sender}}`, `{{name}}` (the contact's name), `{{title}}` (a Telegram chat's), `{{source}}`
(`telegram`, `sms`, `call`), `{{kind}}` (`text`, `photo`, …, `sms`, `call`), `{{date}}` (Unix seconds),
`{{time}}` (ISO 8601, local), `{{id}}` and `{{rule}}`. A string that is nothing but one placeholder becomes
its value, so `"{{date}}"` is a number. A template that is not JSON is sent as plain text. With a token,
`Authorization: Bearer <token>` goes along.

Any 2xx takes it. A 4xx other than 408 and 429 refuses it for good; anything else, or no answer, has it posted
again later — 5 s, 10 s, … up to 5 minutes apart, in order. A webhook that took a match never gets it again.

## Calls

A call rule's webhook may answer a ringing call with a room to carry it into — a
[LiveKit](https://livekit.io) room with frame encryption, as TaoS calls are:

```json
{"bridge": {"livekit": {"url": "wss://…", "token": "…"}, "key": "…",
            "status_url": "https://…", "end_url": "https://…"}}
```

The service joins the room at once as whoever the pass names, sends silence, and keeps the phone ringing
until someone else comes into the room; then it answers the phone and carries the audio both ways (8 kHz,
10 ms frames; the key is the shared key, UTF-8, AES-GCM). `status_url` is asked every two seconds with the
rule's token, and `{"state": "ended"}` (or 404) means the other call is over: before an answer the phone just
rings on, during the call the phone is hung up. When the phone call ends first, or could not be answered,
`end_url` gets `{"reason": "hangup"}` or `{"reason": "failed"}`. One call is carried at a time; the log notes
how each went.

The other way round, `POST /api/phone/dial` `{"number", "bridge", "token"}` has the phone call a number for
someone the controller is calling in TaoS: `bridge` is the same room (`status_url` and `end_url` are asked with
`token`). The service joins it at once and sends silence; once someone else comes into the room it dials, and the
ringing there is heard in the room. Nobody coming into the room within 75 s, or `status_url` saying the other call
ended first, dials nothing (`end_url` gets `{"reason": "unanswered"}` in the first case). A number that does not
answer — no answer, busy, refused — or the person in the room giving up first ends it with `{"reason":
"unanswered"}`; a phone that refuses to dial, with `{"reason": "failed"}`. Once it answers, it is carried as
above. The number is digits with an optional leading `+` (spaces, dashes, dots and brackets are dropped).

A call that was talked on is recorded from its answer (below), and `end_url` gets the recording too:
`{"reason": "hangup", "recording": {"id", "seconds", "expires_at"}}` — so whoever offered the room can ask
the people on the call whether to keep it.

## Recordings

A carried call's recording is two WAV tracks (8 kHz, 16-bit, mono) — `caller`, what came from the phone (for
a call it made: from whoever it called), and `answerer`, what came from the room — sealed with who called. A new one is `pending`: kept when someone
says so, erased when they say so or at `expires_at` (a day after the call) when nobody does.

| | |
|---|---|
| `GET /api/recordings` | `{"recordings": [{"id", "at", "seconds", "state": "pending"\|"kept", "expires_at", "number", "name"}]}`, newest first; `number` and `name` only while unlocked |
| `POST /api/recordings/{id}/keep` | keeps it: `{"recording": {...}}` |
| `DELETE /api/recordings/{id}` | erases it |
| `GET /api/recordings/{id}/audio?channel=caller\|answerer\|both` | the WAV (`both`: stereo, the caller on the left); 423 while locked |
| `GET /api/recordings/{id}/audio?channel=…&format=base64&part=0` | the same in parts a link can carry: `{"part", "parts", "content_type", "data"}` (base64, 512 KB of audio each) |
