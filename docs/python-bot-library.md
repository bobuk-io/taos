# Python Bot Library

The `Bot/` package lets a bot behave like a normal TaoS client without
making bot authors deal with signatures, WebSocket reconnects, subscriptions,
inbox acking, encryption, or profile messages.

The public API is intentionally small:

```python
from tao_bot import Bot, Chat

bot = Bot(label="Echo Bot")


@bot.message
def echo(chat: Chat):
    return chat.reply(chat.text)


bot.run()
```

## Message timestamps

New envelopes and reaction/edit/read payload clocks use **integer Unix
milliseconds**. For legacy incoming signed envelopes, keep `envelope.sent_at`
raw for verification and use **`envelope.sent_at_ms`** (or
`TaoBotMessage.sent_at_ms`) for display/sorting. `from tao_bot import timestamp_ms`
normalizes other epochs using `value < 100000000000 ? value * 1000 : value`.
For example: `sorted(messages, key=lambda m: m.envelope.sent_at_ms)`.
`edit_plaintext(..., edited_at=...)` and `read_plaintext(..., read_at=...)` also
normalize explicitly supplied legacy seconds before encrypting a new payload.

Broker send results and received envelopes expose unsigned `accepted_at_ms`;
this is transport acceptance time, not a replacement for author time. Plaintext
trusted-bot updates use ms `sent_at` and include `accepted_at_ms`. Broker metadata
(pins, summaries, Mini App events and creation dates) is ms from schema 15; use
`timestamp_ms` when interoperating with older brokers. Request signature clocks
and launch/live ticket expiry remain seconds; the SDK handles request signing.
Never overwrite the raw signed `sent_at` merely to display an old message.

## Runtime Model

`Bot.run()` does this work for you:

1. Reads or creates a durable state file.
2. Registers the account and device with the server.
3. Prints the bot account id and state file path.
4. Accepts pending subscriptions.
5. Drains the signed device inbox.
6. Opens a signed live-delivery WebSocket.
7. Checks each incoming envelope: the sender's signing key must be the key the
   sender's account id names, and the envelope signature must verify under it.
   The sender's keys are [pinned](#contact-keys) the first time the bot sees them
   and checked against the broker every ten minutes, not on every message. An
   envelope that fails, that comes from an account the broker does not know, or
   that does not open with the bot's key is acknowledged and dropped with a log
   line — it never reaches a handler. So a broker that is wrong or hostile cannot
   speak as a contact.
8. Decrypts the envelope.
9. Calls your handler.
10. Encrypts and sends the reply.
11. Acks the original envelope.

If the server restarts, the bot reconnects with exponential backoff, and reads
the inbox again after every reconnect: the broker replays nothing on connect, so
what arrived while the socket was down waits there. Pending subscription
polling runs in the background (once a second by default), so a user can add a
bot and then send the first message without a separate manual subscribe step.

The socket is read on its own, and envelopes (the inbox's first, then the live
ones) go into a **queue per chat** behind it. Each chat is answered in the order
its messages came, one at a time; different chats are answered at the same time,
at most `max_concurrency` of them (8 by default). One person's ten-second model
call holds up that person's next message, nobody else's. A token bot works the
same way. On a server with [calls](#calls) the same socket carries the bot's
calls, which are handled at once.

The ids of the last thousand messages answered are kept in the state file
(`handled_message_ids`): a message that comes back after its reply went out but
before its ack — the bot was stopped in between — is acknowledged again without
running the handler twice.

What a newer broker adds to its answers and to the live socket is passed over: a
frame of a type the library does not know is skipped, and so is a field. That goes
for [muted chats](protocol.md#muted-chats) (the `mutes` frame, which the library
never asks for, and the inbox's `mutes_revision`), since only a person mutes a chat,
and for [push tags](protocol.md#push-tags) (`push_tag`), since a bot registers for
no pushes. A bot is not told that somebody muted it.

Requests to the broker share kept-alive connections (`tao_bot/transport.py`): a few
idle ones are kept for 15 seconds, less than the 30 after which the broker closes
them (`TAO_HEADER_TIMEOUT_SECONDS`; a broker set below 15 only costs a few
connections more). When a kept connection turns out to be closed, a request that did
not leave whole goes out again on a new one, and so does a `GET` (a signed one with a
new signature), once. A `POST`, `PUT`, `PATCH` or `DELETE` that may have reached the
broker is never sent again by itself: it raises `ConnectionError`, as before.

The library logs through `logging`, under the logger `tao_bot`. `bot.run()` sends
those lines to stdout at the level `TAO_BOT_LOG_LEVEL` names (`INFO` by default)
unless the program configured logging itself; a bot embedded with `run_async()`
logs wherever its program's logging goes. The `{ENV_PREFIX}_ACCOUNT_ID=` and
`{ENV_PREFIX}_STATE_FILE=` lines are still printed to stdout as they were.

### Stopping

`bot.run()` stops gracefully on SIGTERM (systemd, Docker) and SIGINT (Ctrl-C): it
takes no more messages, finishes the ones in hand — the handler runs to the end,
the reply is sent, the message acknowledged — hangs up its calls and returns.
What is still running after `shutdown_timeout` seconds (20 by default) is
cancelled and left unacknowledged, so the broker gives it back at the next start;
messages that were queued but not started are left the same way. A second signal
stops at once. A bot embedded in a program of its own (`await bot.run_async()`)
stops the same way when the program calls `bot.stop()`; `run_async()` then
returns. Give systemd's `TimeoutStopSec` or Docker's `--stop-timeout` a few
seconds more than `shutdown_timeout`.

## Installing The Library

`Bot/` is a Python package, `tao-silence-bot` (module `tao_bot`, Python 3.12 or
newer): `pip install ./Bot`, or `pip install "./Bot[calls]"` for [calls](#calls).
Its dependencies are version ranges; `Bot/uv.lock` holds the exact versions the
tests run on. Installing it also installs the bots and tools it comes with as
commands: `tao-bot-echo`, `tao-bot-riddle`, `tao-bot-llm`, `tao-bot-call-echo`,
`tao-bot-call-agent` (these two need the `calls` extra) and `tao-bot-moderation`.
They take the same options as `uv run python -m tao_bot.echo` and the others below.

## Creating A Bot

```python
from tao_bot import Bot

bot = Bot(
    description="Run my bot.",
    base_url="http://127.0.0.1:1033",
    device_id="my-bot-device",
    label="My Bot",
    state_file="/private/tmp/my-bot.json",
    avatar_file="avatar.png",
    poll_interval=1.0,
    env_prefix="MY_BOT",
)
```

Constructor fields:

- `description` - command-line help text.
- `base_url` - TaoS server URL.
- `device_id` - device id registered for this bot.
- `label` - public display name used during account/profile registration.
- `state_file` - durable JSON file containing private keys and bot state. It is
  written readable by its owner only (`0600`), whole or not at all, and only when
  something changed. The default is `/private/tmp/tao-python-bot.json` on a Mac
  and `/tmp/tao-python-bot.json` elsewhere; a bot that must outlive a reboot
  names a file of its own. A state file that is there but cannot be read stops
  the bot with an error instead of minting a new account on top of it.
- `avatar_file` - optional profile avatar image stored on the server and sent
  to contacts.
- `avatar_video_file` - optional [video avatar](protocol.md#video-avatars): an
  MP4 of at most 4 MiB (square, silent, a few seconds), published after the
  image and named in the profile sent to contacts. It is uploaded only when the
  server holds another one. Key-holding bots only (`--avatar-video-file`); a
  token bot keeps its image.

  For both, `None` (the default) takes the file the state file remembers from the
  last start, and an empty string `""` means none: the bot removes the image or
  the clip the server holds (`DELETE /v1/accounts/me/avatar-video` for the clip),
  forgets it in the state file, and sends its contacts the profile again without
  it. So a bot whose clip is taken away starts with `avatar_video_file=""` (or
  `--avatar-video-file ""`).
- `poll_interval` - pending subscription polling interval in seconds (default
  1.0): how long someone who just added the bot waits, at most, before their
  first message is accepted.
- `env_prefix` - prefix for the printed account id/state file lines and the
  environment variables the bot reads (`{ENV_PREFIX}_TOKEN`, …).
- `max_concurrency` - how many chats are answered at the same time (default 8;
  `None` for no limit). Each chat stays in order whatever the number.
- `max_attempts`, `retry_delay` - how many times a handler that raises is run for
  one message (default 1: once), and how long before the first retry (1 second,
  each next one twice as long). See [Errors](#errors).
- `shutdown_timeout` - how long a stopping bot waits for the messages in hand
  (default 20 seconds). See [Stopping](#stopping).

All constructor values can be overridden from the command line:

```bash
uv run python -m tao_bot.echo \
  --base-url http://127.0.0.1:1033 \
  --device-id echo-bot-device \
  --label "Echo Bot" \
  --state-file /private/tmp/tao-echo-bot-1033.json \
  --avatar-file Bot/assets/echo-ear-avatar.png
```

On startup the bot prints:

```text
TAO_ECHO_ACCOUNT_ID=...
TAO_ECHO_STATE_FILE=/private/tmp/tao-echo-bot-1033.json
```

Give the account id to a client to add the bot to the roster.

### Key bundle v2 and the safety code

`AccountKeys.registration()` sends both key-bundle signatures: the v1 one every
broker takes and the v2 one (`docs/protocol.md` "Key bundle v2") a broker with the
`key-bundle-v2` capability stores and returns, so clients can check that the
bot's encryption key is the bot's. A bot whose account was registered before the
bundle existed sends it once at start (`ensure_key_bundle`, after the profile
update): a broker that answers 404 does not know the route and is left alone, any
other failure is logged and never fatal. `AccountKeys.key_bundle(issued_at=None)`
makes the bundle by hand, `verify_key_bundle_v2(account_id, signing, encryption,
bundle)` checks one, and `safety_code(a_signing, a_encryption, b_signing,
b_encryption)` gives the 60 digits two people compare (`docs/protocol.md` "Safety
code"); the shared vectors in `tests/envelope_vectors.json` pin all three.

### Transfer payloads and message keys

`AccountKeys.export_for_transfer(device_id=, label=, server_url=)` writes the
transfer QR's payload (`docs/protocol.md` "Account Transfer QR") with the server the
account lives on, normalized; an address that is not an `https://` origin
(`http://` only for `localhost`, `127.0.0.1`, `[::1]`) is a `ValueError`.
An account that reissued its keys passes its own chain, `key_chain=` (the records of
`GET /v1/accounts/{id}`, `rotation.key_chain_from_json`): the payload carries it, and
without one that ends at the account's keys there is no payload (`ValueError`).
`read_transfer_payload(payload)` gives the keys, `account_id`, `device_id`,
`label` and `server_url`, and refuses a payload without a usable `server_url` or —
for a reissued account — without its `key_chain` (`ACCOUNT_TRANSFER_NO_SERVER`,
"This transfer code is from an older TaoS…"), and one whose chain does not run from
the key `account_id` names to the keys carried;
`AccountKeys.import_transfer_payload` is the same, keys only.
`normalize_server_url(value)` is the broker's rule for an address. The moderation
tool's `--transfer-payload` posts to the payload's `server_url` when neither
`--base-url` nor `TAO_BASE_URL` names a broker.

Every envelope whose payload carries encrypted attachments (`blob.file_id`) sends
their ids as the unsigned `file_ids` hint (`docs/protocol.md` "Messages"), so the
broker's orphan report knows the bot's files are in use.

`AccountKeys.message_key(envelope)` is the 32-byte key that opens one envelope
addressed to the bot (`docs/protocol.md` "Reports", `message_key`), and
`open_with_message_key(key, envelope)` opens it. The shared vectors
(`transfer_payload`, `message_key`, and the clients' `local_store`) are checked in
`tests/test_security_vectors.py`.

### Envelope v2

Every envelope the library seals is v2 (`docs/protocol.md` "Envelope v2"): `"version":
"v2"` signed through the canon's first line, the header bound to the ciphertext as AAD,
the key bound to both public keys, the plaintext padded to 256 B / 1 KiB / 4 KiB /
multiples of 4 KiB. It opens v2 and the stored v1 envelopes from before the flag day
(no `version`), after their signature holds; an unknown version never verifies.
Opening needs the whole envelope, so `AccountKeys.decrypt_from_payload(envelope)`,
`message_key(envelope)` and `open_with_message_key(key, envelope)` take a
`MessageEnvelope` (`message_envelope_from_payload` reads the broker's JSON, `version`
included); `EncryptedPayload` and `AccountKeys.encrypt_for` are gone — an envelope is
sealed by `message_envelope` / `delegated_sync_envelope`, or field by field with
`seal_envelope_ciphertext`. A broker without `envelope-v2` refuses what this library
sends, and this library's v2 envelopes are refused by an older one: update both
together. The shared vectors (`envelope_v2`) are checked in `tests/test_envelope_v2.py`.

### Blocked by a reader

When a person blocks the bot (`docs/protocol.md` "Blocking"), whatever the bot
sends them — a reply, a banner, a file, a Mini App — is refused with
`403 {"error": "blocked"}`. The client raises `Blocked` (a `TaoBotRequestError`)
for it, and the bot loops treat it as final: the message that triggered the reply
is acknowledged, nothing is retried, and it is logged as one line ("reply to …
not sent: they block this bot"), not as an error of the bot. A broadcast skips
such readers and lists them under `blocked` in its answer.

### Its notification sound

A bot's messages knock on people's devices with a sound of its own
([protocol](protocol.md#notification-sounds)), one of `tao_bot.BOT_NOTIFICATION_SOUNDS`
(`rise`, `ladder`, `woodpecker`, …; `tao_bot.NOTIFICATION_SOUNDS` has their names in
English, Russian and Ukrainian). `Bot(notification_sound="ladder")` sends it with the
profile at start-up; `""` goes back to the default (`rise`), and `None` (the default)
leaves what the broker has. `await bot.set_notification_sound("swing")` changes it on a
running bot at once. A people sound (`family`, `friends`) or an unknown id is a
`ValueError`.

### Pushes carry no text

`push_preview` is retired (`docs/protocol.md` "Messages"): the receiving device
fetches and decrypts the message and writes its notification itself. The library
never sends it — `message_envelope(..., push_preview=…)`, `TaoBotTokenClient.send`
and `broadcast` still take the argument from older callers and drop it.

### Silent by default

Only a message announces itself (`docs/protocol.md` "Messages", `push_behavior`).
Whatever else the bot sends goes with `push_behavior: "suppress"` — stored and
delivered live like any envelope, but no push to an offline device: a reaction,
an edit, a read receipt, a deletion, the bot's profile, a file-key grant, a
stream's anchor and deltas (numbered by `seq` from 1, so a client applies them in order
and once; only its `done` announces it) and a
[quiet](#quiet-messages-and-origin) message. So `return chat.react("👍")`,
`await chat.send(chat.mark_read())` or `bot.send(account_id, edit_plaintext(...))`
never wakes anyone's phone. `default_push_behavior(plaintext)` tells which a
plaintext gets: `"suppress"`, or `None`, which leaves the field out and the
broker reads as `notify`.

`bot.send` and `chat.send` take a `push_behavior` of their own
([Sending at any time](#sending-at-any-time)): `"suppress"` delivers a message
without a push ("still working…", a note the person need not hear about now),
`"notify"` announces even a kind that is silent by default. A suppressed stream
does not announce its `done` either; unlike `quiet`, the message stays an
ordinary one. Both modes behave the same. The low-level senders —
`TaoBotApp.send_plaintext`, `TaoBotClient.send_message`, `TaoBotTokenClient.send`
and `broadcast` — send exactly the hint they are given.

### A wiped device

If the server admin (or the account, from another device) orders the bot's device
to erase itself (`docs/protocol.md` "Remote wipe"), the broker refuses everything
it signs with `403 {"error": "device_wiped", "by": …}` and sends `{"type": "wipe"}`
on its live socket. The client raises `DeviceWiped` (a `LockedOut`, so a `TaoBotRequestError`, with
`by`) for either, and the bot stops with it: no reconnect, nothing acknowledged,
the state file left as it is — it belongs to the operator. Running the bot again
needs a new device id. Server-trusted (token) bots cannot be wiped.

### Reissued keys

A bot keeps a single device and registers no device key, so it never takes part
in a rotation of its own account. Should someone reissue the keys of the account
the bot signs as (with its transfer payload, from another device), the broker
refuses the bot's keys with `401 {"error": "key_rotated", …}`; the client raises
`KeysReissued` (a `LockedOut`) and the bot stops, its state file left as it is.
A running bot learns it as the broker closes its live socket: the handshake that
follows is refused with `401`, which a websocket cannot read the body of, so the
client asks `GET /v1/devices` (signed) and raises what that says — `KeysReissued`,
as for any request it signs.

A broker with `signed-orders` sends the account's key chain with the refusal
(protocol.md "Signed orders"); `KeysReissued.key_chain` holds it (`[]` from an older
broker, and the message then says the broker sent no chain to prove it).
`error.proven_for(account_id, signing_public_key, key_generation)` says whether the
chain proves the rotation from the key the bot holds — a chain that holds for the
account, passes through the bot's key and is longer than its generation. The bot
stops either way: it never erases anything, so it needs no proof to stop, but an
operator reading the log can tell a real reissue from a broker that says so.

**Retired keys** (protocol.md "Retired keys", December 2026). A contact's envelope
from the inbox or the live socket under a retired key of its chain is taken only
for 7 days after the bot first saw the record that retired it: the pins keep a mark
per record (`chain_learned_at` in the state file, set once; a chain from an older
state file is marked when it is loaded), and `envelope_key_verdict` in
`tao_bot.rotation` gives `current`, `retired`, `retired_window_closed` or `invalid`.
A pinned chain is replaced only by its continuation (`chain_replacement` in
`tao_bot.orders`); another chain that holds is logged as "two chains for one account"
and the pin stays. Group revisions and hand-overs are applied as the latest only
under the signer's current key, and a new leave statement only under the leaver's
(`verify_group_leave_current`). Whatever the bot sends is signed again with its
current key at send time when its signature does not verify under it
(`AccountKeys.signed_by_current_key`).

A bot does not reissue its keys either. When a device of its account is erased or
the server admin removes one while the bot's stays (someone registered a device
with the bot's keys), the inbox says `"key_rotation_due": true`: the bot logs a
warning once and `TaoBotApp.key_rotation_due` is `True` until the inbox stops
saying so. Whoever holds the keys can still sign as the account; the cure is a new
account for the bot (a new state file).
`AccountKeys` itself can reissue and take keys (`rotate`, `install_key_package`,
`device_key_certificate`) — the shared vectors and tests use them.

### Request signatures and the clock

The library signs each request with the v2 canon, which covers the query too (docs/protocol.md
"Request canon v2"), once the broker lists `request-v2` in `GET /v1/server-info`; against an
older broker it keeps the v1 canon. Nothing changes for a bot's code: `AccountKeys.sign_request`
takes an optional `query` (the raw query, without `?`) for anyone signing by hand, and
`SignedRequestParts.headers()` then adds `x-tao-signature-version: v2`.

When the broker answers `400 {"error": "clock_skew", "server_time": …}` (docs/protocol.md "The
device's clock"), the library takes the broker's time from then on — `tao_bot.protocol.BROKER_CLOCK`,
one per process, also set from every `GET /v1/server-info` — logs a warning on the
`tao_bot.client` logger, and sends the request once more, signed afresh. Request timestamps,
envelope `sent_at` and transfer payloads use that clock. A second `clock_skew` in a row is raised
as a `TaoBotRequestError` like any other; fix the machine's clock (NTP) in that case.

### A frozen account

The server admin can switch an account off (`docs/protocol.md` "Frozen accounts"):
the broker then answers `403 {"error": "account_frozen", "account_id": …}`, naming
the frozen account. The client tells the two cases apart by that name — it compares
it with the account that signed the request:

- **The bot's own account** — the client raises `AccountFrozen`, also for the live
  socket's `{"type": "account_frozen"}` frame. Like `DeviceWiped`, it is a
  `LockedOut` (a `TaoBotRequestError`), and the bot stops with it: no reconnect,
  nothing acknowledged, the state file left as it is. Unlike a wipe, nothing is
  lost: start the bot again once the admin has unfrozen the account, with the same
  state file and device id, and it carries on — what was sent to it meanwhile was
  refused, not kept. Catch `LockedOut` to handle both the same way.
- **A reader the bot writes to** — the client raises `RecipientFrozen`, a subclass of
  `Blocked`, so it is [final the same way](#blocked-by-a-reader): not retried, the
  message that triggered it acknowledged, one line in the log ("reply to … not sent:
  the server's administrator switched their account off"). A broadcast skips frozen
  readers and lists them under `frozen` in its answer.

Server-trusted (token) bots cannot be frozen, so for them every `account_frozen` is
a reader's.

### Brokers that register only by invitation

A broker with `TAO_REGISTRATION=invite` takes a new account only with the operator's
token or an invitation code (protocol "Invites"). A key-file bot gets either:

- `admin_token` — the broker's `TAO_ADMIN_TOKEN`: `Bot(admin_token=...)`, `--admin-token`,
  `{ENV_PREFIX}_ADMIN_TOKEN` or `TAO_ADMIN_TOKEN`. It is sent only as the
  `x-tao-admin-token` header of `POST /v1/accounts`, so give it only to a bot that talks
  to that operator's own broker.
- `invite_code` — the code of an invitation the admin made: `Bot(invite_code=...)`,
  `--invite-code`, `{ENV_PREFIX}_INVITE_CODE` or `TAO_INVITE_CODE`. The account gets the
  invitation's circle (`member` or `outer`). An invitation is used up, so it matters only for
  the first start.

Both are harmless on an open broker and irrelevant once the account exists: the broker
answers `409` to every later start before it looks at either. Without them an invite-only
broker refuses the first start with `RegistrationRefused` (`403` `invite_required`, or
`invite_invalid` for a bad code); the bot stops instead of retrying, since only a new
configuration helps. Token-mode bots below are created with the operator's token anyway
and need neither.

## Token Mode (server-trusted bots)

The default runtime above is the legacy end-to-end path: the bot holds its own
keys and does all crypto locally. There is now a simpler **token mode** where the
server holds the bot's keys and does the crypto — the bot only sends and receives
plaintext over a bearer token. Bot chats in this mode are **not** end-to-end
encrypted (the server can read them, like a Telegram bot).

Provision a bot once with the admin token, then run any bot with `token=`, or the
`{ENV_PREFIX}_TOKEN` / `TAO_BOT_TOKEN` environment variable, or a file named by
`{ENV_PREFIX}_TOKEN_FILE` / `TAO_BOT_TOKEN_FILE` (a systemd credential, a Docker
secret). The `--token` flag works too, but a command line is visible to every user
of the machine (`ps`), so the bot warns when it gets a token (or `--admin-token`)
that way. `TAO_BOT_TOKEN` is shared by every bot on the host that has no
`{ENV_PREFIX}_TOKEN` of its own: give each bot its own prefix.

```bash
# provision (returns {account_id, token, ...}); the token is shown once
curl -sX POST http://127.0.0.1:1033/v1/bot-api/bots \
  -H "x-tao-admin-token: $TAO_ADMIN_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"display_name":"Echo Bot"}'

# run the shipped echo bot in token mode — no code change
TAO_ECHO_TOKEN=<token> uv run python -m tao_bot.echo --base-url http://127.0.0.1:1033
```

Token-authenticated server-trusted bots can publish a small interactive HTML
Mini App for an account that has subscribed to them using
`TaoBotTokenClient.publish_mini_app(recipient_account_id, title, html, pinned=False,
icon=None, icon_mime_type="image/png")`. It
returns `app_id`, `instance_id`, and a broker URL. Put an explicit
`mini_app_action: {type: "mini_app", title, instance_id}` in a
`tao-silence-message` to present a native launch button; the client exchanges a
user gesture for a short-lived, single-use ticket and opens the page in its
isolated WebView. Never put the broker URL in message text.

On brokers advertising `mini-apps-launchpad`, use `pinned=True` when publishing a
status board that should appear immediately under the client's **Apps** entry.
The recipient can unpin it; the initial pin never opens the page automatically.
Clean up a finished panel with `await client.delete_mini_app(instance_id)`, which
returns `{"deleted_instance_id": instance_id}` and deletes its state/events plus
unused HTML. Only the owning bot can delete; missing/already-deleted or foreign
instances return 404. Existing publication and state methods remain compatible.

```python
panel = await client.publish_mini_app(user_id, "Pi status", html, pinned=True)
# Later, when this job no longer needs a panel:
await client.delete_mini_app(panel["instance_id"])
```

Brokers advertising `mini-apps-icons` accept a square PNG/JPEG/WebP icon as
**bytes**, at most 64 KiB (256×256 recommended, maximum 1024×1024). MIME and magic
must match and decoding must succeed; SVG/URLs are rejected. Native launchpads
render the icon as a rounded square, or use a stable colored first-letter tile.

```python
from pathlib import Path

panel = await client.publish_mini_app(
    user_id, "Pi status", html, pinned=True,
    icon=Path("pi.png").read_bytes(),  # image/png by default
)
await client.update_mini_app(panel["instance_id"], title="Pi · Done")  # preserves icon
await client.update_mini_app(
    panel["instance_id"], icon=Path("done.webp").read_bytes(), icon_mime_type="image/webp"
)
await client.update_mini_app(panel["instance_id"], icon=None)  # explicitly clears
# Ship a new page without losing the posted button, pin, or state:
await client.update_mini_app(
    panel["instance_id"], html=Path("panel.html").read_text(encoding="utf-8")
)
```

`update_mini_app(instance_id, *, title=None, icon=<unset>, icon_mime_type="image/png",
html=None)` uses PATCH and returns the instance summary including nullable `icon_sha256`.
Omit `icon` to preserve it; pass `None` to clear it. `title=None` means omit title
(the wire API rejects explicit null titles). Only the owning bot can update;
missing or foreign instances return 404. Metadata-only changes leave HTML unchanged.
`html=None` (the SDK default) omits the field and preserves the page; a string
replaces the existing app's HTML using the same validation as publish (256 KiB
UTF-8 bytes and a case-insensitive `<html` or `<!doctype` document marker).
Explicit wire `html:null` is invalid, not a request to clear the page. HTML updates
keep the same instance ID, posted buttons, pin, state/version, and events; all
supplied fields update atomically. Clients fetch the new page on the next open;
an already-open Mini App must be closed and reopened. No messenger restart is
needed. Use an updated broker first: older PATCH implementations may ignore an
unknown `html` field. HTML, icons, and titles remain server-readable.

Mini App HTML is server-readable, self-contained (no network access), capped at
256 KiB, and must not contain secrets. Each published app creates an instance
scoped to that recipient. Read/write its shared JSON state with
`TaoBotTokenClient.mini_app_state(instance_id)` and
`TaoBotTokenClient.set_mini_app_state(instance_id, state, expected_version=version)`;
retry a `409` only after re-reading the current version. Mini App UI events are
read with `TaoBotTokenClient.mini_app_events(instance_id)` and acknowledged with
`ack_mini_app_events(instance_id, event_ids)`. A bot serving many instances reads
them all at once on brokers advertising `mini-apps-events`:
`mini_app_event_stream(wait=25, limit=100)` returns the pending events of every
instance it owns, oldest first, each with its `instance_id`, holding an empty read
for up to `wait` seconds (0–30) until one arrives; acknowledge them with
`ack_mini_app_event_stream([{"instance_id": ..., "event_id": ...}, ...])` (up to
100 pairs; an event is named by its instance and its id). In the Mini App WebView, the
allow-listed native bridge exposes shared state and event delivery without
exposing signing material or the bot token.

Everything in this document — `@bot.message`, `@bot.buttons`, `@bot.secret`,
`@bot.secret_request`, `@bot.deleted`, `@bot.location_update`, `@bot.startup`,
`@bot.persist`, the `Chat` object, `str`/`bytes` replies, `chat.reply()`,
`chat.reply_audio()`, `chat.reply_raw()`, `chat.react()`, `chat.mark_read()`,
`chat.request_secret()`, `chat.reply_secret()`, `chat.reply_contact()`,
`chat.reply_location()`, streaming (`chat.stream(...)` and async-generator
handlers), [calls](#calls) (`@bot.call`, `chat.call()`, `@bot.call_record`),
[sending at any time](#sending-at-any-time) (`bot.send`, `chat.send`),
[files](#files) (`chat.download`, `chat.reply_file()` and the rest),
[`@bot.error`](#errors), the queue per chat and [stopping](#stopping) —
works unchanged. The only differences in token mode:

- `Bot(token=...)` (or `--token` / `{ENV_PREFIX}_TOKEN`) selects it; the server
  requires `TAO_BOT_MASTER_KEY` to be set.
- No key file: the state file keeps only the resume cursor plus any `@bot.persist`
  extra state. Adding a bot is auto-accepted, so there is no subscription step.
- Receiving uses an HTTP long-poll (`--long-poll-wait`, default 25s) instead of a
  WebSocket. `chat.banner()` is not yet supported in
  token mode. Calls are long-polled too, next to the updates.
- A handler that raises is handled as on the key-file path ([Errors](#errors)).
  An update whose reply cannot be sent is logged with its traceback and
  acknowledged too: the broker returns a pending update on every poll until it is
  acknowledged, so left alone it would come back at once. (On the key-file path
  such an envelope stays unacknowledged and is tried again after the next
  reconnect.)
- There are no [contact keys](#contact-keys) to pin: the server holds the keys
  and does the crypto. `@bot.key_changed` is never called.
- [Calls](#calls) are not end-to-end encrypted against the server: the server makes
  and opens the call keys of a token bot.
- [Quiet messages](#quiet-messages-and-origin) work (`quiet`/`origin` plaintext,
  `stream_reply(..., quiet=True)`), but [delegated self-sync](#delegated-self-sync)
  does not: it needs the bot's own signing key, which only an end-to-end bot holds.
- [Deleting messages](#deleting-messages) is one call,
  `TaoBotTokenClient.delete_messages(...)`: the broker sends the tombstone itself.

The low-level transport is `TaoBotTokenClient` (exported from `tao_bot`) for bots
that want direct control.

## Message Handlers

Use `@bot.message` for normal messages:

```python
@bot.message
def handle(chat: Chat):
    return chat.reply(f"You said: {chat.text}")
```

Handlers may be sync or async:

```python
@bot.message
async def handle(chat: Chat):
    answer = await call_service(chat.text)
    return answer
```

Handler return values:

- `None` - send no reply.
- `str` - converted to a normal TaoS message.
- `bytes` - sent as already-encoded plaintext.
- `chat.reply(...)` - explicit normal message bytes.
- `chat.reply_audio(...)` - normal message with one audio attachment.
- `chat.reply_file(...)`, `chat.reply_image(...)`, `chat.reply_video(...)`,
  `chat.reply_files(...)` - a message with files, uploaded as it goes out
  ([Files](#files)).
- `chat.reply_raw()` - echo the original decrypted plaintext bytes.
- `chat.banner(...)` - replace the persistent top banner for this chat.

When a bot reply contains a Markdown image (`![caption](https://...)`) or a bare
image URL, the runtime downloads that image, sends it as an inline encrypted
`image` attachment, removes the URL from the visible text, and passes the first
`https://` one as `push_image_url` for rich iOS notification previews (the
broker refuses any other scheme there; since December 2026 it keeps the picture only
from its own server-trusted bots, so an end-to-end bot's push shows no picture). Only public http(s) hosts are fetched,
redirects included: a bot relays what people write, so a link in a reply cannot
make it read the machine it runs on or the network around it (a local broker, a
router, a cloud metadata service). A URL that is refused or cannot be fetched
stays a link in the text.

Returning `str` is usually enough:

```python
@bot.message
def hello(chat: Chat):
    return "Hello from the bot."
```

The library preserves thread context automatically. If a user writes inside a
thread, `chat.thread_root_id` is set and replies created by `str`,
`chat.reply()`, `chat.reply_audio()`, `chat.reply_file()` and the rest, or sent
with `chat.send()`, go back into the same thread.

A handler returns one reply. To send more — "one moment…" before a slow answer, a
second message after the first — use [`chat.send()`](#sending-at-any-time).

## The Chat Object

`Chat` is the high-level incoming message object.

Fields:

- `chat.text` - text/caption from the message.
- `chat.account_id` - sender account id.
- `chat.sender_display_name` - sender's server-profile display name (`""` if unset). Read from the
  account lookup the bot already does per message, so a bot can greet/record a contact by name.
- `chat.attachments` - tuple of decoded attachments.
- `chat.button` - button reply payload, if the message came from a button.
- `chat.secret_request` - incoming `SecretRequest` (`request_id`, `prompt`,
  `placeholder`), if the message asks this side to type a secret.
- `chat.secret_response` - incoming `SecretResponse` (`request_id`, `text`), if
  the message is the peer's answer to a secret request. Never rendered in the
  chat timeline.
- `chat.contact` - incoming `ContactCard`, if the message shares an account
  ([Contact Cards](#contact-cards)).
- `chat.location` - incoming `Location`, if the message shares a point on the
  map ([Locations](#locations)); `chat.text` is then its fallback line.
- `chat.location_update` - the `LocationUpdate` a `@bot.location_update`
  handler gets ([Live locations](#live-locations)).
- `chat.deleted` - the target ids of an incoming `tao-silence-delete` tombstone
  (empty otherwise); only `@bot.deleted` ever sees a non-empty one.
- `chat.call_record` - the incoming `CallRecord` of a call the sender placed
  ([Calls](#calls)); only `@bot.call_record` ever sees one.
- `chat.thread_root_id` - root transport message id for thread replies.
- `chat.reply_to` - a `ReplyTo` when the message quotes an earlier one
  ([protocol](protocol.md#replies)): `message_id` (the id reactions target),
  `author_account_id`, and a snapshot of it, `text` (at most 200 characters, `""`
  without text) and `media` (`image`, `video`, `audio`, `file`, `location`, `contact`
  or None); None for a message that quotes nothing. A bot quotes with
  `message_plaintext(text, reply_to=ReplyTo(message_id, author_account_id, text, media))`.
- `chat.client_message_id` - optional stable author-generated message id.
- `chat.target_message_id` - stable id of the incoming message, for reactions,
  read receipts and summaries. Falls back to the transport message id. It is
  not an edit target: clients apply an edit or a stream only to a message its
  sender wrote, so a bot edits or streams into its own messages (a stream's
  `client_message_id`, or the id its own send returned), never the user's.
- `chat.raw` - original decrypted plaintext bytes.
- `chat.message` - lower-level `TaoBotMessage` with the encrypted envelope.
- `chat.is_group`, `chat.chat_id`, `chat.group`, `chat.addressed_to`,
  `chat.addressed_to_me`, `chat.history` - a message in a group, its group and its
  history package ([Groups](#groups)); `chat.chat_id` is `None` in a direct chat.

Methods that build a reply to return: `chat.reply()`, `chat.reply_audio()`,
`chat.reply_file()`, `chat.reply_image()`, `chat.reply_video()`,
`chat.reply_files()`, `chat.reply_raw()`, `chat.reply_contact()`,
`chat.reply_location()`, `chat.react()`, `chat.mark_read()`,
`chat.request_secret()`, `chat.reply_secret()`, `chat.stream()`, `chat.banner()`.
Methods that act at once (`await` them):
`chat.send(reply)` ([Sending at any time](#sending-at-any-time)),
`chat.download(attachment)` ([Files](#files)) and `chat.call()` ([Calls](#calls)).

Attachments are instances of `Attachment`:

```python
@bot.message
def inspect_files(chat: Chat):
    names = ", ".join(attachment.filename for attachment in chat.attachments)
    return f"Attachments: {names or 'none'}"
```

Attachment fields:

- `kind` - `image`, `audio`, `video`, `file`, or another client-defined kind.
- `filename`
- `mime_type`
- `document_type` - optional Apple Uniform Type Identifier for file/video
  attachments, such as `com.adobe.pdf`.
- `data` - raw bytes of an inline attachment; `None` for a hosted one, whose
  `blob` names the encrypted file — `await chat.download(attachment)` gives the
  bytes of either.
- `blob` - the hosted file's `FileBlob`, or `None`.
- `description` - optional client-generated description, such as audio
  transcription.
- `poster`, `duration_ms`, `width`, `height` - a video's first frame (JPEG bytes),
  length and displayed size ([protocol](protocol.md) "Video attachments"), when it
  carries them.

For audio messages, the macOS client can attach a Speech.framework transcript as
`description`. LLM-style bots should use that description instead of sending the
audio bytes to a text LLM.

## Sending at any time

A handler's return value is one reply to one message. Two calls send more, and at
any time:

```python
@bot.message
async def research(chat: Chat):
    await chat.send("Looking it up — a minute.")
    answer = await slow_model(chat.text)
    return answer  # sent after the first one, as always


background: set[asyncio.Task] = set()


@bot.startup
def schedule(state):
    task = asyncio.get_running_loop().create_task(remind_every_morning())
    background.add(task)  # keep a reference, or the task may be collected


async def remind_every_morning():
    while True:
        await sleep_until_nine()
        for account_id in subscribers:
            await bot.send(account_id, "Good morning! Water the plants.")
```

- `await chat.send(reply, push_behavior=None)` sends to the person who wrote,
  from inside the handler, as many times as needed, into the incoming thread.
  `reply` is anything a handler may return: a `str`, `bytes`,
  `chat.reply_file(...)`, `chat.stream(...)` or an async iterator of text chunks,
  a banner. It does not replace the handler's return value, which is still sent
  after the handler ends.
- `await bot.send(account_id, reply, thread_root_id=None, push_behavior=None)`
  sends to any account that added the bot, from anywhere in the running program
  — a scheduler, a web hook, a job that finished. It waits until the bot is
  connected; once the bot has stopped it raises `RuntimeError`. On the key-file
  path the reply is sealed to the account's [pinned key](#contact-keys), and the
  bot's profile follows the first message to an account it never wrote to. An
  account the broker does not know is a `ValueError`.
- `push_behavior` is the push hint ([Silent by default](#silent-by-default)):
  `"suppress"` sends without a push, `"notify"` with one, and `None` decides by
  what is sent — a message notifies, a reaction, edit, read receipt or deletion
  does not. Any other value is a `ValueError`, raised before anything is sent.

  ```python
  await chat.send("Still working — the report needs a minute.", push_behavior="suppress")
  await bot.send(account_id, "Your report is ready.")  # announced
  ```

- `await bot.wait_ready()` returns once the running bot is connected and, on a
  broker that has calls, taking them — what `bot.send` and `bot.place_call` wait
  for themselves. It raises `RuntimeError` once the bot has stopped; give it a
  timeout with `asyncio.wait_for`, since a broker that cannot be reached keeps it
  waiting.

Both return a `SentMessage` (`recipient_account_id`, `client_message_id`,
`message_id`): a text gets a `client_message_id` of its own, so the bot can later
edit it (`edit_plaintext`), react to it, delete it or start a thread on it. A
banner returns `None`.

`bot.client` is the running bot's client — `TaoBotClient`, or `TaoBotTokenClient`
in token mode — for whatever the `Bot` API does not cover (`None` before the bot
has started).

## Files

```python
@bot.message
async def files(chat: Chat):
    if not chat.attachments:
        report = await build_pdf()
        return chat.reply_file(report, filename="report.pdf", text="This week")
    sizes = [len(await chat.download(attachment)) for attachment in chat.attachments]
    return f"Got {len(sizes)} file(s), {sum(sizes)} bytes"
```

- `await chat.download(attachment)` gives the bytes of one of `chat.attachments`.
  A hosted file (`attachment.blob`) is fetched now and checked — its encrypted
  digest, the AEAD tag and its size; one that fails raises. An inline attachment
  returns its `data`. Decoding a message never downloads anything by itself.
- `chat.reply_file(data, filename=…, mime_type=None, kind=None, text="",
  description=None, document_type=None)` is a message with one file. `mime_type`
  is guessed from the filename and `kind` (`image`, `audio`, `video`, `file`) from
  the MIME type.
- `chat.reply_image(data, filename="image.png", text="")` shows the image in the
  chat.
- `chat.reply_video(data, filename="video.mp4", text="", poster=None,
  duration_ms=None, width=None, height=None)` sends a video: an MP4 (H.264 and
  AAC) of at most 1280 px on its longer side. `poster` is its first frame as a JPEG
  of at most 320 px, shown before anything is downloaded; `duration_ms`, `width`
  and `height` size the bubble and show the length.
- `chat.reply_files([OutgoingFile(...), ...], text="")` sends several files in one
  message.

These return a `FileReply` (`files`, `text`, `thread_root_id`,
`client_message_id`), built from `OutgoingFile`s. Nothing is uploaded until the
reply is sent: then each file is encrypted with a fresh key and uploaded for that
recipient ([Saved Messages and E2E hosted files](#saved-messages-and-e2e-hosted-files)),
or sent inline on a broker without `encrypted-files`. A file bigger than 64 MiB less 28
bytes goes [in parts](protocol.md#big-files-in-parts) (`FileBlob.parts`), at most 500 of
them (`MAX_PARTS`, about 31.25 GiB): a bigger file is refused before anything goes up,
and a descriptor with more parts does not decode. Return the reply, pass it to `chat.send`, or build one yourself for
`bot.send`:

```python
from tao_bot import FileReply, OutgoingFile

await bot.send(account_id, FileReply(files=(OutgoingFile(data, "backup.zip"),), text="Tonight's backup"))
```

## Errors

A handler that raises is logged with its traceback, and the bot gives up on the
message: it is acknowledged, so it does not come back at the next reconnect or
start. `@bot.error` decides what the person hears:

```python
@bot.error
async def sorry(chat: Chat, error: Exception):
    if isinstance(error, TimeoutError):
        return "The model is slow today — try again in a minute."
    return "Something went wrong on my side."
```

The error handler gets the `Chat` and the exception, may be sync or async, and
returns a reply as a message handler would (`None` stays silent). If it raises
too, that is logged and nothing is sent. Without `@bot.error` the bot says nothing.

`Bot(max_attempts=3)` runs a failing handler up to three times for the same
message before it gives up — `retry_delay` seconds after the first failure (1 by
default), twice as long after the second. Keep the default of one attempt unless
the handler is safe to run twice: whatever it already sent with `chat.send` is
sent again. A handler that streams its reply is never run twice — the person has
seen part of it: the stream ends with what it had, and the `@bot.error` reply
follows as a message of its own.

Failing to *send* is different from failing to answer. When the broker cannot be
reached, the message stays unacknowledged and is handled again after the next
reconnect (on the key-file path). When the broker refuses the reply for good — a
`4xx` other than `401`, `408`, `425` and `429`, such as a reader who removed the
bot, or a message that is too large — that is logged and the message is
acknowledged. A reader who blocks the bot is [final too](#blocked-by-a-reader), and
so is a reader the server admin [switched off](#a-frozen-account); the bot's own
account switched off stops the bot.

## Contact keys

A key-holding bot keeps the keys of everyone it talks to in its state file
(`pinned_keys`), as the apps do (`docs/client.md` "Key pinning and the safety
code"):

- The first keys the broker gives for an account are pinned: trust on first use.
  A key bundle v2 that comes with them must verify, or the message is dropped.
- The pin is used for every message, and the broker is asked again only when the
  pin is ten minutes old — for a new display name, or a new key.
- An encryption key that differs from the pinned one is taken only when the
  account signed it: a key bundle v2 newer than the pinned one (a rotation).
- An account that reissued its keys (`docs/protocol.md` "Key rotation and device
  keys") comes with a `key_chain`: the new signing and encryption keys are taken
  silently when the chain holds and runs through the pinned signing key, and the
  chain is kept in the pin (`key_chain`), so a message signed before a rotation
  still verifies under the key it was signed with. A message that fails under a
  fresh pin makes the bot look the sender up once more before it drops it — the
  sender may have reissued its keys since.
- Any other new key is held aside and logged as a warning. The bot goes on
  sealing its replies — and `bot.send` — to the **pinned** key, which only the real
  contact can open; incoming messages are checked under the pinned signing key as
  before, which changes only along the account's own chain.

`@bot.key_changed` hears of both:

```python
from tao_bot import KeyChange


@bot.key_changed
async def key_changed(change: KeyChange):
    if change.signed:
        return  # a rotation the account signed: already taken
    await bot.send(ADMIN, f"{change.display_name}'s key changed without a signature")
    # return True to take the new key now
```

`KeyChange` carries `account_id`, `display_name`, `pinned_encryption_public_key`,
`offered_encryption_public_key` and `signed`. A handler that returns `True` takes
an unsigned key; `bot.accept_new_key(account_id)` does the same later (after the
two sides compared the safety code). Each held-aside key is reported once.
Token bots have no keys of their own to pin.

## Button Handlers

Use `@bot.buttons` when you want button replies handled separately:

```python
@bot.buttons
def button(chat: Chat):
    return f"Pressed: {chat.button.title}"
```

If no `@bot.buttons` handler is registered, button-originated messages fall back
to `@bot.message`.

Bots can send buttons by returning plain text that includes the client button
syntax:

```python
@bot.message
def choose(chat: Chat):
    return "Pick one:\n:::[One|One=>1] [Two|Two=>2]"
```

Button format:

```text
[visible title|text shown in chat=>message text sent to bot]
```

The client disables a button row after one button is pressed.

## Secret Requests

A bot can ask the user to type a secret (a card number, a PIN) without the value
ever appearing in the chat timeline or in a push notification:

```python
@bot.message
def ask_card(chat: Chat):
    return chat.request_secret("Введите номер карты", placeholder="0000 0000 0000 0000")
```

The request renders as a normal chat bubble with an input button, is self-synced
like a normal message (its push carries no text: the receiving device writes the
notification). The user's answer
arrives as a `tao-silence-secret-response` payload and is routed to `@bot.secret`:

```python
from tao_bot import SecretResponse


@bot.secret
def store_card(chat: Chat, response: SecretResponse):
    save_card(response.request_id, response.text)
    return "Спасибо, карта сохранена."  # a normal visible reply
```

Secret responses are addressed only to the requester, never self-synced by
clients, and never shown in the chat timeline. Their push carries no text — the
secret itself never leaves the encrypted payload. Without
a registered `@bot.secret` handler a secret response is dropped; it never falls
back to `@bot.message`.

Use `@bot.secret_request` to handle incoming secret requests explicitly:

```python
from tao_bot import SecretRequest


@bot.secret_request
def on_request(chat: Chat, request: SecretRequest):
    return chat.reply_secret(request.request_id, ask_user_for_secret())
```

Without a `@bot.secret_request` handler, secret requests fall back to
`@bot.message` with `chat.text` set to the prompt (the request itself is still
available as `chat.secret_request`).

## Deleting Messages

Deleting is always for both sides (protocol "Deleting Messages"): the messages
disappear from every device of the bot and the person and from the broker; there is
no "delete for me". Either side of a direct chat may delete any message of it.
Offer it only when `GET /v1/server-info` lists `message-delete`.

A key-holding bot deletes with `TaoBotApp.delete_messages`:

```python
answer = await app.delete_messages(
    person_account_id,
    ["<client_message_id>"],          # what reactions and edits target
    message_ids=["<transport id>"],   # messages that have no client_message_id
    file_ids=["<encrypted file id>"], # files those messages referenced
)
# {"deleted_message_ids": [...], "deleted_file_ids": [...], "refused_client_message_ids": [...]}
```

Deleting a thread's root deletes the whole thread, the root and every reply,
whoever wrote them; list the replies you know, the broker and every device find the
rest. It sends the person a `tao-silence-delete` tombstone (`push_behavior="suppress"`)
naming every client id and transport id, then calls signed
`POST /v1/messages/delete` and returns the broker's answer. The bot's own account
id deletes from its Saved Messages (the tombstone is then the self-sync copy). The
library never self-syncs its own sends, so there is no self-sync copy to add. The
pieces are public too:

- `delete_plaintext(target_client_message_ids, *, chat=None,
  sync_recipient_account_id=None)` builds the tombstone (1 to 500 targets,
  `deleted_at` in ms; `chat="we"` only in We).
- `TaoBotClient.delete_messages(*, peer_account_id=None, chat_id=None,
  client_message_ids=(), message_ids=(), file_ids=())` is the signed route. Name the
  chat with `peer_account_id` (your own id for Saved Messages) **or** `chat_id="we"`;
  empty lists are left out, each list holds at most 500 ids, at least one id is
  needed (`ValueError` otherwise).

A token bot calls `TaoBotTokenClient.delete_messages(peer_account_id,
client_message_ids, *, message_ids=(), file_ids=())`
(`POST /v1/bot-api/messages/delete`, same body and answer); the broker sends the
tombstone from the bot itself.

Every envelope the library builds carries the unsigned **deletion keys** the
broker finds the copies by: `AccountKeys.message_envelope` and
`delegated_sync_envelope` copy a `tao-silence-message`'s `client_message_id` into
`MessageEnvelope.client_message_id` (and a thread reply's `thread_root_id` into
`MessageEnvelope.thread_root_id`, so a deleted root takes the reply with it), and a
reaction's, edit's or stream chunk's `target_client_message_id` into
`MessageEnvelope.target_client_message_id` (`tao_bot.protocol.deletion_keys(plaintext)`
returns the `DeletionKeys` of a plaintext; an id outside
`[A-Za-z0-9._:-]{1,128}` is left out). Tombstones, read receipts, secret requests
and banners carry none. Token bots need nothing: the broker sets them. Give replies
a `client_message_id` (as streams and contact cards do) to delete them by it later;
a message without one is deleted by its transport id.

Incoming tombstones go to `@bot.deleted`, never to `@bot.message`:

```python
@bot.deleted
def forget(chat: Chat, target_ids: tuple[str, ...]):
    history.forget(chat.account_id, target_ids)  # client ids or transport ids
```

The ids name messages of the chat with `chat.account_id`, whoever wrote them. A
deleted thread root takes its whole thread: forget the messages whose
`thread_root_id` is one of the ids too. Without a handler a tombstone is
acknowledged and dropped.

## Contact Cards

A contact card shares an account in a chat (protocol "Contact Cards"); the
recipient adds it with one tap after checking its keys against the broker.

```python
@bot.message
async def share(chat: Chat):
    card = await client.account_contact_card(assistant_account_id)  # a TaoBotClient
    return chat.reply_contact(card, "Assistant answers calendar questions")
```

- `ContactCard(account_id, display_name, kind, signing_public_key,
  encryption_public_key)` is a frozen dataclass; `display_name` is `""` when
  unknown, `kind` is `"person"`, `"bot"` or `None`.
- `TaoBotClient.account_contact_card(account_id, *, display_name=None, kind=None)`
  builds one from `GET /v1/accounts/{id}` (profile name and kind unless given) and
  raises `ValueError` when the broker's signing key does not hash to the account id.
- `contact_plaintext(card, *, text="", client_message_id=None,
  thread_root_id=None)` builds the `tao-silence-message` (minting a
  `client_message_id`); `chat.reply_contact(card, text="")` keeps the incoming
  thread.
- An incoming card is `chat.contact`. A card without the account id or either key
  is ignored (the message still arrives); an unknown `kind` reads as `None`.

## Locations

A location shares one point on the map, or a named place (protocol "Locations").
It arrives in `@bot.message` like any message:

```python
@bot.message
def nearby(chat: Chat):
    if chat.location is None:
        return "Send me a location"
    place = nearest_pharmacy(chat.location.latitude, chat.location.longitude)  # yours
    return chat.reply_location(
        place.latitude, place.longitude, title=place.name, address=place.address
    )
```

- `Location(latitude, longitude, accuracy_m=None, captured_at_ms=None,
  title=None, address=None)` is a frozen dataclass: degrees, the accuracy in
  metres, when the fix was taken (ms since the epoch), and the place's name and
  address. An optional field is `None` when the message does not carry it.
- An incoming location is `chat.location`. A missing, non-numeric or out-of-range
  coordinate means no location (`None`; the message still arrives); an invalid
  optional field reads as `None`, and a title or address is cut to 200 characters.
- `chat.text` stays the fallback line, `📍 50.45010, 30.52410 (±12 m)` with the
  title and the address on lines of their own, so a bot that ignores
  `chat.location` still sees the coordinates.
- `location_plaintext(latitude, longitude, *, accuracy_m=None, title=None,
  address=None, thread_root_id=None, client_message_id=None)` builds the
  `tao-silence-message` (coordinates rounded to five decimals, the fallback
  `text`, a minted `client_message_id`) and raises `ValueError` for a coordinate
  out of range, a negative accuracy or a title or address over 200 characters;
  `chat.reply_location(latitude, longitude, *, accuracy_m=None, title=None,
  address=None)` keeps the incoming thread.
- In [token mode](#token-mode-server-trusted-bots) the server holds the bot's
  keys, so a location sent to a token bot is readable by the server.

### Live locations

A person can share a location for a while — 15 minutes to 24 hours — as it
moves (protocol "Live locations"). The start is a location message with
`chat.location.live_until_ms` set; it reaches `@bot.message` like any location,
with the fallback line `📍 Live location: 50.45010, 30.52410 (±8 m)` as
`chat.text`. Each move then arrives at `@bot.location_update`, never at
`@bot.message`, and a bot never answers one by itself:

```python
from tao_bot import Bot, Chat, LiveLocations, LocationUpdate

bot = Bot()
live = LiveLocations()

@bot.message
def handle(chat: Chat):
    if live.started(chat):  # a live location: remember it, say nothing
        return None
    if chat.text == "where am I?" and (share := live.current(chat.account_id)):
        return f"{share.location.latitude:.5f}, {share.location.longitude:.5f}"
    ...

@bot.location_update
def moved(chat: Chat, update: LocationUpdate):
    if share := live.apply(chat, update):
        check_reminders(chat.account_id, share.location)  # yours
```

- `Location` also carries `heading_deg` (0 ≤ h < 360), `speed_mps`,
  `stationary` and `live_until_ms` (the share's end, never more than 24 hours
  after the start); `location.is_live` says it has not reached that time.
- `LocationUpdate(target_message_id, seq, state, location)`: `state` is
  `"update"` (the new point in `location`) or `"stopped"` (`update.stopped`;
  `location` is the last point when the stopping device had one);
  `target_message_id` is the `client_message_id` of the live message. Updates a
  receiver cannot apply (no target, no point or `seq` on an update, another
  state) are dropped before any handler. Without `@bot.location_update` updates
  are acknowledged and dropped.
- An update counts only from the live message's author and in `seq` order, and
  nothing counts after a stop. `LiveLocations` does that in memory:
  `started(chat)` records a live message (`None` for anything else),
  `apply(chat, update)` returns the `LiveShare` (`account_id`, `message_id`,
  `location`, `live_until_ms`, `seq`, `stopped`, `is_live`) or `None` when the
  update does not count, `current(account_id)` the newest share of an account
  that is still live, `forget(account_id, message_id)` drops one (from
  `@bot.deleted`). Shares that ended over an hour ago are forgotten.
- The broker keeps only the newest update of a share (`supersede`), so a bot
  that was offline gets one fresh point, not the backlog.
- A bot does not send live locations; `chat.reply_location()` sends a point.

## Link Previews

People's apps draw a card under a link a bot sends, in a direct chat, fetching the page
themselves (protocol "Link Previews"); the bot does nothing for it. A message that
carries `"link_preview": false` reaches `@bot.message` like any other, with its text.
The library sends no such flag, and `tao-silence-settings` (an account's settings,
protocol "Account Settings") never reaches a handler: it is skipped like any kind the
library does not know.

## Groups

A key-holding bot can be the bot of a group (`docs/group-chats.md`, `docs/protocol.md`
"Groups"). The server admin signs every group's member list — the people, and at most
one bot: the broker's group bot, `TAO_GROUP_BOT_ACCOUNT_ID`. A token
bot is never in a group: the broker would read what is addressed to it. Nothing needs
switching on: on a broker that lists `groups`, the library reads the bot's groups when it
starts and follows them.

### What the bot receives

Only what is addressed to it. A member's client seals a copy for the bot when the
message is addressed to it — the member picked the bot in the `@` suggestions, or
replies in a thread the bot started or one that was addressed to it — and that copy
carries the **history package**: the group's messages since the previous message
addressed to the bot, as the member's device holds them (edits applied, deleted ones
left out). Reactions on the bot's messages or on ones addressed to it, edits of
messages addressed to it, and deletes reach it too; nothing else does. Until somebody
addresses the bot, it gets nothing from the group, not even ciphertext.

Every group copy is checked before a handler sees it, and acknowledged and dropped with
a log line otherwise:

- its signature, as every envelope's ([Contact keys](#contact-keys));
- the envelope's `chat_id` (signed) and the payload's `chat` name the same group, one
  whose signed document the bot checked ([The groups the bot holds](#the-groups-the-bot-holds));
- its author is let in by the revision its payload names (`chat_revision`,
  `chat_revision_verdict`, `docs/protocol.md` "The chat's revision in a payload"): a
  revision the bot holds with that hash, listing the author, who did not leave against it
  and is in the latest revision. One that names a revision the bot has not read makes it
  read the groups and judge again (still unknown: dropped). A copy without the field,
  signed before 2026-12-28, counts by the old rule — a member when the broker stored it,
  in the revision in force at the copy's `server_sequence`, with no leave statement
  against it before the copy (`docs/group-chats.md` §4.3); after that date it is dropped.
  Every copy the bot sends to a group names the revision it sealed under;
- a message is addressed to the bot (its account id in `addressed_to`) — a copy that is
  not is another client's mistake: acknowledged, not kept, no handler;
- it is a message, a reaction, an edit or a delete: streams, read receipts, secrets and
  live-location updates are not in groups.

In a group, `@bot.message` gets a `Chat` with:

- `chat.is_group` — `True`; `chat.chat_id` — the group's id (`grp_…`; `None` in a direct
  chat).
- `chat.group` — a `GroupInfo`: `group_id`, `title`, `revision`, `admin_account_id`,
  `archived`, `members` (each a `GroupMember` with `account_id`, `display_name`,
  `is_bot` and `name`), `people` (the members but the bot), `bot_account_id`, `member`
  (whether this bot is one now) and `name_of(account_id)`.
- `chat.account_id` and `chat.sender_display_name` — the member who wrote it.
- `chat.addressed_to` and `chat.addressed_to_me` (always `True` for `@bot.message`).
- `chat.history` — the history package, oldest first: `HistoryMessage`s with
  `client_message_id`, `author_account_id`, `author_name`, `sent_at_ms`, `text`,
  `thread_root_id` and `attachments` (group files, for `chat.download`). It is context:
  answer the message itself. Its authors and times are the asking member's word, not
  signatures the bot checked, and two members who ask at once both send the messages in
  between — keep the conversation by `client_message_id` and drop what you have.

Reactions and edits do not reach `@bot.message`, as in a direct chat; `@bot.deleted`
hears a tombstone with `chat.group` set — forget only messages `chat.account_id`
wrote, since a member deletes only their own. The raw handler of `TaoBotApp` gets every
checked copy as a `TaoBotMessage` with `chat_id`, `group`, `addressed_to`,
`addressed_to_me` and `history` (`GroupHistoryEntry`s).

```python
@bot.message
async def answer(chat: Chat):
    if not chat.is_group:
        return await private_answer(chat)
    context = [f"{item.author_name}: {item.text}" for item in chat.history]
    await chat.send(chat.react("👀"))
    reply = await model(context, f"{chat.sender_display_name}: {chat.text}")
    await chat.send(chat.react("👀", action="remove"))
    return reply
```

### Answering into the group

What a handler returns, and what it `chat.send`s, goes into the group:

- One copy for every person of the group's checked document, less those who left
  against its revision — none for the bot itself, and none for an account the document
  does not list, whatever the broker says. Copies go out through
  `POST /v1/groups/{id}/messages`, a thousand per request. When the broker names
  members without a copy, or refuses some because the bot's view of the group was old,
  the bot reads the group again, checks it and seals the copies its document calls for
  under the same `client_message_id`.
- The reply stays in the thread it was asked in, or in the main feed. Messages notify;
  reactions, edits and deletes go without a push.
- Files are uploaded **once** as group files (`POST /v1/files` with the group's
  `chat_id`), and every copy carries the same descriptor — its key is the member's own
  sealed copy. `chat.reply_file()` and the rest work as in a direct chat; an inline
  attachment (`chat.reply_audio()`, an image the reply links) is uploaded as a group file
  too. (Files over 64 MiB in parts are `#file-parts`, still to come.)
- A stream — an async generator handler, `chat.stream()` — is collected and goes as one
  message when it ends: in a group every delta would be a copy in every member's
  history.
- A reaction (`chat.react()`), an edit or a delete of the bot's own message goes to
  every member.

What groups do not have is an error with a plain message: `chat.banner()`,
`chat.request_secret()`, `chat.reply_secret()`, `chat.mark_read()` and `chat.call()`
raise `GroupFeatureError` in a group (the handler fails, `@bot.error` runs); a reply
with buttons (`:::[…]`), a Mini App button, a live location or a call fails the same
way as it goes out, logged, and the message is acknowledged without it.

`bot.send(group_id, reply)` writes into a group at any time, and
`TaoBotApp.delete_messages(group_id, ids)` deletes the bot's own messages there. A group
the bot cannot write to — one it does not know, is no longer a member of, that is
archived, or whose admin it has not accepted — raises `GroupUnavailable`; as the answer
to a message, that is logged and the message acknowledged.

### The groups the bot holds

The bot reads `GET /v1/groups` when it starts (before its inbox), when the inbox's
`groups_revision` grows or the live socket says the groups changed (`?groups=1`), on a
copy from a group it does not know or from an author it does not know as a member, and
when a send names missing members. Each document is checked with the shared group code
(`tao_bot.groups`, `docs/group-chats.md` §4.1):

- signed by its admin, under the key the bot pinned for that account (its key chain, if
  it reissued its keys);
- the group's admin is pinned by the first document checked: another admin's document of
  the same group is not applied;
- revisions only grow, and a revision right after the applied one names its hash in
  `previous`;
- a group whose revision the bot sees for the first time has its whole chain read
  (`GET /v1/groups/{id}/revisions`), each revision checked the same way and each leave
  statement under its leaver's key.

The admin of the first group the bot applies is pinned as the **server admin**. A new
group from another admin is held aside: logged with both admins, nothing in it
answered, until you check that admin and call `bot.accept_group_admin(group_id)` — a
bot has nobody to compare safety codes with.

**A new server admin.** After the operator changes `TAO_ADMIN_ACCOUNT_ID`, a group stays its
previous admin's until that admin's client hands it over (`docs/protocol.md` "Handing over to
a new admin"): the next revision, naming the new admin, signed by the previous one, changing
nothing else and moving nobody in. The bot applies it when the group's chain proves it — every
revision signed by its admin, a hand-over by the admin before it (`checked_chain`,
`chain_holds`); a document another admin signed over the group alone is not applied. The
group's admin follows the hand-over, and so does the server admin pin when the previous admin
held it; the earlier admin is kept in the state file (`former_server_admin_account_ids`), so
neither admin's groups are held aside. `tao_bot.groups` has the pure functions
(`is_group_hand_over`, `verify_group_hand_over`, `next_group_hand_over`,
`sign_group_hand_over`, and the `hand_over` decision of `group_document_decision` given
`previous_admin_signing_public_key`), and `we_member_at(account_id, server_sequence,
revisions)` — whether the author of a We copy was in We by the signed lists, the broker's word
standing before the first — for tools and the vectors.

`bot.groups` lists the groups the bot is a member of, `bot.group(group_id)` any group it
checked. The state file keeps them under `groups`: the server admin pin, for each group
its admin, every revision with its `after_sequence`, the leave statements and the
members' names, and the groups held aside. The members' keys are pinned with every other
account's in `pinned_keys` (from the group's member list the first time the bot sees an
account), so the pins outlive a restart and a broker cannot swap them.

**We's signed member list.** We's member list is a group document too, with the id `we`
(`docs/protocol.md` "We's signed member list"): titled `We`, never archived, without a
bot, possibly listing nobody. `tao_bot.groups` checks and signs it with the same functions
(`verify_group_document`, `group_document_decision`, `sign_group_document`), and
`next_we_document(admin_account_id, members, issued_at, applied=None)` builds the next
unsigned revision, chained to the applied one. Bots are never in We, so a bot neither
seals nor takes We copies; the functions are there for tools that act for the server admin
and for the vectors (`tests/group_vectors.json`) every client runs.

### Testing a bot in a group

`tao_bot.testing` has groups ([Testing a bot](#testing-a-bot)):

```python
async with BotTester(bot) as tester:
    alice, bob = tester.person("Alice"), tester.person("Bob")
    family = tester.group("Family", [alice, bob])  # signed by tester.admin, the bot its bot
    replies = await alice.say_in(family, "@Assistant what now?", history=[...])
    assert replies.texts == ["..."]
    assert bob.inbox.texts == ["..."]
```

- `tester.group(title, members, admin=…, bot=True)` is a group the admin
  (`tester.admin` unless given) signed; `group.update(members=…, title=…,
  archived=…, bot=…)` is the admin's next revision; `group.hand_over(person,
  members=…)` the admin's hand-over to `person`, who signs from then on;
  `person.leave(group)` a leave statement.
- `await person.say_in(group, text, addressed=True, history=[…], mentioned=[…],
  thread_root_id=…)` sends a group message and returns what the bot sent that person in
  the group; `await person.send_in(group, plaintext)` sends any group payload (a
  reaction, an edit, a delete).
- `tester.broker` has `group_sends` (each request with its copies and answer),
  `group_files`, and `extra_missing` — accounts the fake broker names as missing
  members, as a broker that tries to add a reader would.

## Chat Metadata Effects

Bots can update chat metadata by returning effect objects from a handler. These
effects do not create a normal visible reply bubble.

Use `chat.banner()` to replace the always-visible banner at the top of this bot
chat:

```python
@bot.message
def rates(chat: Chat):
    return chat.banner("USD: 91.20\nEUR: 98.40\n:::[USD|USD=>usd] [EUR|EUR=>eur]")
```

Banner buttons use the same button syntax as normal replies. When a user presses
a banner button, clients send a hidden encrypted button reply to the bot and do
not show that press in the chat timeline. The button reply still reaches
`@bot.buttons`, or `@bot.message` when no button handler is registered:

```python
@bot.buttons
def switch_currency(chat: Chat):
    currency = chat.button.message_text.upper()
    return chat.banner(f"{currency}: refreshed quote\n:::[USD|USD=>usd] [EUR|EUR=>eur]")
```

Use `chat.banner_raw()` when you already built the full plaintext payload.

Thread summaries are gone (`docs/protocol.md` "Thread Summaries", schema 30): the
broker kept them as plain text. `chat.thread_summary()`, `ThreadSummaryEffect` and the
client's `thread_summary`, `bot_thread_summary`, `set_thread_summary` and
`clear_thread_summary` were removed with them; say it in a message or in the banner.

## Calls

A bot can place and answer one-to-one voice calls ([protocol "Calls"](protocol.md#calls)),
in both modes, on a server that lists `calls` in `GET /v1/server-info`. The audio
goes through the operator's LiveKit server with LiveKit's frame encryption on:
AES-GCM with a key that only the two parties hold (but see
[server-trusted bots](#calls-and-server-trusted-bots)). The library does the
signalling, the encryption and the call record in the chat; your code deals in
PCM. For a bot that talks — speech recognition, its own answer, speech, barge-in —
use a [call agent](#call-agents).

A bot with a `@bot.call` handler (and the SDK installed) tells the broker at
start-up that it takes calls (`accepts_calls` in its profile, [protocol](protocol.md#accepts-calls)),
and clients show its call button; a bot without one says it does not, and has no
call button. Register the handler before `bot.run()`.

**Bots are audio only.** People can turn a call into a video call between
themselves ([protocol "Video"](protocol.md#video)); a call with a bot on either
side stays a voice call. The broker answers `media: "video"` with a bot with `400`
`a call with a bot is audio only` and gives the bot a token for a microphone and
nothing else. The library offers no camera: it always rings with `media: "audio"`,
never sends `video`, and takes only the other side's voice. `caller_video` and
`callee_video` of the call object, which say what a person's device can do, are not
in `CallInfo`.

### Installing

The media side is the official LiveKit SDK (`livekit`, module `livekit.rtc`), an
optional extra, so bots that never call do not need it:

```bash
cd Bot
uv sync --extra calls          # livekit 1.1.21 or newer, numpy, webrtcvad-wheels==2.0.14.post1
# or, in an environment of your own:
# pip install "livekit>=1.1.21,<2" numpy webrtcvad-wheels==2.0.14.post1
```

`numpy` is the audio arithmetic, and `webrtcvad-wheels` WebRTC's voice activity
detector for [call agents](#call-agents). Both are binary wheels too: `webrtcvad-wheels`
has them for Linux x86_64 and aarch64 (`manylinux_2_17` and musl), macOS and
Windows, on Python 3.12 and 3.13 (`uv pip compile --python-platform
{x86_64,aarch64}-manylinux_2_28 --only-binary :all:` resolves it). The test
dependencies of `Bot/` include the extra, so `uv run pytest` has it.

The SDK is a native library (`liblivekit_ffi`, LiveKit's Rust core with
libwebrtc) inside the wheel, so it needs no system packages, no compiler and no
sound card: a call's audio is plain PCM in Python. Wheels exist for:

- **Linux x86_64 and aarch64** (`manylinux_2_28`): any distribution with glibc
  2.28 or newer, such as Debian 10+, Ubuntu 20.04+, RHEL/Rocky/Alma 8+, Amazon
  Linux 2023 and 64-bit Raspberry Pi OS. Both resolve with binary wheels only
  (`uv pip compile --python-platform {x86_64,aarch64}-manylinux_2_28 --only-binary :all:`)
  and both carry `livekit/rtc/resources/liblivekit_ffi.so`, which links only
  against glibc (`libc`, `libm`, `libdl`, `libpthread`; newest symbol
  `GLIBC_2.28`) and `libgcc_s`;
- macOS (x86_64 and arm64) and Windows x86_64.

There are no wheels for musl (Alpine) or 32-bit ARM; use a glibc image there,
such as `python:3.12-slim`. The bot needs to reach the LiveKit server: its `wss://`
URL, and for the media UDP (port 7882 by default) or TCP 7881 as the fallback,
which works from behind NAT; the bot listens on no port itself.

Without the extra the rest of the library works as before, and a bot without a
`@bot.call` handler still declines calls. `chat.call()` and `call.answer()` raise
`RuntimeError` naming what to install, before anything rings or is answered (the
incoming call then ends as `failed`).

### Answering

```python
from tao_bot import Bot, Call

bot = Bot(label="Echo")


@bot.call
async def echo(call: Call):
    await call.answer()                 # joins the room, encrypted
    async for frame in call.audio():    # the caller's voice, 48 kHz mono
        await call.play_frame(frame)    # straight back


bot.run()
```

`@bot.call` handles each call that rings for the bot: `handler(call)`, sync or
async. It answers with `await call.answer()`, which returns once the caller can
hear the bot, or refuses with `await call.decline()` (`declined`) or
`await call.decline(busy=True)` (`busy`). When the handler returns the call is
over: one it answered is hung up, one it never answered is declined. A handler
that raises ends its call as `failed`. Without a `@bot.call` handler every call is
declined at once.

`call.answer()`, `play_*` and the other calls that need a live call raise
`CallEnded` once the call is over (the caller hung up, another device answered).
The runtime swallows `CallEnded` when it leaves the handler, so a handler can be
written straight through, and `call.audio()` simply ends with the call.

**Busy.** A bot in a call refuses the next one as `busy` before running the
handler. `@bot.call(max_calls=3)` takes up to three at once; `@bot.call(max_calls=None)`
runs the handler for every call, which can look at `bot.calls` (the calls in
progress) and decide itself.

### Placing

```python
@bot.message
async def ring_back(chat: Chat):
    if chat.text.strip().lower() != "call me":
        return 'Write "call me"'
    call = await chat.call()
    if not call.answered:
        return None                     # call.outcome: missed, declined, busy, ...
    await call.play_wav("greeting.wav")
    await call.hangup()
```

`await chat.call()` rings the sender of the message and returns the `Call` once
the person has answered and can hear the bot, or once the call has ended without
an answer: `call.answered` and `call.outcome` say which. It does not raise for
an unanswered call. `chat.call(ring_timeout=20)` gives up (as `cancelled`) before
the broker's 60 seconds. `await bot.place_call(account_id)` does the same from
anywhere in a running bot (a timer, a `@bot.startup` task), for any account with
an accepted subscription to the bot. A refused start, such as no subscription,
raises `TaoBotRequestError`. `await bot.wait_ready()` returns once the bot takes
calls: connected, and whatever rang before it started dealt with.

Each chat's messages are handled one at a time, so while a message handler holds a
call that person's next messages wait (other chats go on). For a long call, start
it in a task (`asyncio.create_task(...)`) and return.

### The Call object

- `call.call_id`, `call.peer_account_id`, `call.direction` (`"outgoing"` or
  `"incoming"`).
- `call.state` - `ringing`, `active` or `ended`; `call.answered`, `call.ended`.
- `call.outcome` - once ended: `answered`, `missed`, `cancelled`, `declined`,
  `busy` or `failed`, the vocabulary of the call record. `None` before that.
  `call.end_reason` is the broker's own (`hangup` for an answered call).
- `call.duration_ms` / `call.duration` - the talk time of an answered call that
  has ended (the broker's clock).
- `call.peer_microphone` - the other side's microphone as the room shows it: `"on"`,
  `"muted"` (it muted itself), `"off"` (in the room without a microphone track: its
  microphone access is off, or its device failed — it hears the bot, the bot hears
  nothing), or `None` while it is not in the room. A track is published a moment after
  the join, so read `"off"` only a few seconds in.
- `await call.answer()`, `await call.decline(busy=False)`, `await call.hangup()`,
  `await call.wait_ended()` (returns the outcome).
- `call.audio()` - async iterator of `rtc.AudioFrame`s: the other side, decrypted,
  48 kHz mono 16-bit in 10 ms frames.
- `await call.play_frame(frame)` - one `rtc.AudioFrame`; with what `audio()`
  yields, an echo.
- `await call.play_pcm(pcm, sample_rate=48000, channels=1)` - 16-bit
  little-endian PCM of any rate and channel count (mixed down, resampled), returning
  once it has been played. `await call.play_wav(path)` plays a 16-bit PCM WAV file,
  `await call.play_tone(frequency=440, seconds=1, volume=0.3)` a sine.
- `call.source` - the `rtc.AudioSource` (48 kHz mono) the bot publishes as its
  microphone, for audio of your own (`await call.source.capture_frame(frame)`, a
  TTS stream, a mixer); `call.room` - the `rtc.Room` for anything else.
- `call.info` - the broker's latest `CallInfo`; `call.key` - the call's key.
- `call.audio_queue_ms` - how much audio `call.source` holds before
  `capture_frame` waits (1000 by default, read when the room is joined; a call
  agent sets 200); `call.stop_playback()` drops what is queued and not yet played.
- `await call.send_data(payload)` - seals a JSON object with a `type` as the next
  [data packet](protocol.md#call-data-packets) to the peer (topic `tao.call`);
  `call.data()` - async iterator of the peer's packets, opened, replays and
  strangers dropped; `call.identity` / `call.peer_identity` - the LiveKit
  identities; `call.on_peer_joined(callback)` - called each time the peer has
  (re)joined and can be sent packets.
- `await call.wait_peer_ready(timeout)` - `True` once the peer hears the bot and
  takes its packets (it is in the room and subscribed to the bot's audio, or its
  microphone came), `False` after `timeout` seconds; raises `CallEnded` when the call
  ends first. An answer returns a moment earlier, so a handler of your own that
  speaks at once should wait for this first. `call.peer_left` - the peer was in the
  room and is not now.
- `await call.send_message(plaintext, push_behavior="suppress")` - a message to
  the peer, also after the call (with the self-sync copy for a signed bot);
  `await call.publish_attachment(attachment)` - an attachment's bytes into the
  broker's encrypted file store when it has one.

### What the library takes care of

- **Encryption.** Each side joins with
  `RoomOptions(encryption=E2EEOptions(key_provider_options=KeyProviderOptions(shared_key=key.encode())))`:
  the UTF-8 bytes of the invite's `key` string, LiveKit's defaults otherwise
  (AES-GCM, PBKDF2, the default ratchet salt), the same key the Swift SDK's
  `sharedKey(key)` derives. A signed bot makes a fresh 32-byte key per call and
  seals it in the invite to the callee; for an incoming call it accepts the invite
  only when it opens with its key, is signed by the caller's device (checked
  against the caller's signing key, which must hash to the caller's account id)
  and names this very call, so a broker cannot hand it a key of its own. A call
  whose invite does not open is ended as `failed`.
- **The room.** The caller joins at once and waits there while it rings; the
  callee joins after answering. A call counts as answered for the caller, and an
  answer returns, once the other side subscribes to the bot's audio (within 30
  seconds, or the call fails). LiveKit reports that a moment before the other side's
  connection is up: see `call.wait_peer_ready`. Only the other party's audio is heard: a
  participant whose identity is not `peer_account_id:…` is ignored.
- **Ending.** The broker's word ends a call wherever it comes from. If the other
  side leaves the room and does not come back within 15 seconds, or the bot's own
  room connection is lost for good, the call ends as `failed`. A caller that never
  hears how its ringing call ended gives up 5 seconds after the ring window. When
  the bot stops it hangs up its calls, and when it starts it ends the calls an
  earlier run left behind on its device (writing the record of one it placed).
- **The call in the chat.** When a call the bot placed ends, the bot writes it
  into the chat as the protocol says: a `tao-silence-message` with a `call` object
  (`call_id`, `media`, `outcome`, `duration_ms` for an answered call) and the
  fallback `text` (`📞 Call · 3:24`, `📞 Missed call`, `📞 Declined call`,
  `📞 Busy`, `📞 Call failed`). A missed or cancelled call goes with
  `push_behavior: "notify"`, any other with
  `suppress`. A signed bot also sends the self-sync copy (same `client_message_id`,
  `sync_recipient_account_id`, `suppress`); a token bot has no other device to
  sync. A call placed to the bot is written by the caller, not the bot.

### Call records in the chat

The records people's clients write after calling the bot arrive as messages with
a `call` object. They go to `@bot.call_record`, never to `@bot.message`, so a bot
does not take "📞 Missed call" for something the person said:

```python
from tao_bot import CallRecord


@bot.call_record
def missed(chat: Chat, record: CallRecord):
    if record.outcome in ("missed", "cancelled"):
        return "Sorry, I could not pick up. Write to me here."
```

`CallRecord(call_id, media, outcome, duration_ms)` is a frozen dataclass,
`duration_ms` only for `answered`; the message is also `chat.call_record`.
Without a handler records are acknowledged and dropped.

### The two modes

The same code runs in both; the transport differs.

- **A bot that signs its own requests** opens its live socket as
  `GET /v1/live/{device_id}?calls=1` and gets `{"type": "call", ...}` frames
  there, next to the envelopes; it starts with `GET /v1/calls`. It seals and opens
  invites itself and talks to `POST /v1/calls`, `/answer` and `/end`. The call is
  end-to-end encrypted: neither the broker nor LiveKit has the key.
- **A server-trusted bot** long-polls `GET /v1/bot-api/calls?after=&wait=` (at
  most 25 s) next to its updates, and uses `POST /v1/bot-api/calls`, `/answer` and
  `/end`. The server makes the key of a call the bot places, and opens the invite
  of a call placed to it.

#### Calls and server-trusted bots

A token bot's calls are **not end-to-end encrypted against the server**, just
like its messages: the broker knows every key, so whoever runs the broker, and
can see the media on the LiveKit server, can listen. LiveKit alone still cannot.
Calls between people, and calls with a bot that holds its own keys, are
unaffected. Run a bot with its own keys when that matters.

### Lower level

The runtime is built from public pieces in `tao_bot.calls`:

- `TaoBotClient.start_call(call_id, invite, *, media="audio")`,
  `answer_call(call_id)`, `end_call(call_id, reason)`, `calls()`; the call id goes
  into the signed path as it is, so it must be 1 to 128 characters of
  `[A-Za-z0-9._:-]` (`ValueError` otherwise).
- `TaoBotClient.live_deliveries(calls=True)` yields `MessageEnvelope`s and
  `CallInfo`s, skipping frames of types it does not know; `live_envelopes()`
  yields only envelopes, as before.
- `TaoBotTokenClient.start_call(recipient_account_id, *, media="audio")`,
  `answer_call(call_id)`, `end_call(call_id, reason)`,
  `calls(*, after=0, wait=0)` (returns `{calls, cursor}`).
- `CallInfo.from_payload(call_object)` (with `outcome` and `duration_ms`),
  `LiveKitJoin`, `new_call_key()`, `call_invite_plaintext(call_id, key)`,
  `open_call_invite(keys, call_info, caller_signing_public_key)`,
  `call_record_plaintext(record, *, client_message_id=None, sync_recipient_account_id=None)`,
  `call_record_text(outcome, duration_ms)`, `call_record_push(outcome)`.
- `CallManager(transport, handler=None, max_calls=1)` with `SignedCallTransport`
  or `TokenCallTransport` is what `Bot` runs: `start()` once, `apply(call_info)`
  for each word from the broker, `place(account_id)`, `close()`. Both transports
  have `send_message(peer_account_id, plaintext, *, push_behavior, push_preview)`
  and `publish_attachment(peer_account_id, attachment)`.
- `call_data_key(key, call_id)`, `seal_call_data(key, call_id, sender_identity, payload, seq)`
  and `open_call_data(key, call_id, sender_identity, packet, *, after_seq=0)`
  (`CallDataError` for anything that does not open, a replay or another version).
- `message_plaintext(..., in_call=call_id)` and
  `message_plaintext(..., call_summary=CallSummary(call_id, duration_ms, artifacts))`
  write the [messages of a call](protocol.md#messages-in-a-call); incoming ones
  arrive at `@bot.message` with `chat.in_call` (the call id) and
  `chat.call_summary` (a `CallSummary`) set.
- `TaoBotClient.update_account_profile(name, avatar, accepts_calls=..., notification_sound=...)` and
  `TaoBotTokenClient.update_profile(name, avatar, accepts_calls=..., notification_sound=...)`.

### Testing

`Bot/tests/test_calls.py` covers invites, frame routing, the call record and the
call lifecycle against a fake broker. `Bot/tests/test_calls_e2e.py` starts a
real broker (`../Server`) and a real `livekit-server` on free local ports and has a
signed bot and a token bot call each other both ways, through the demo bot's own
handlers too: each must hear the other's tone, and a participant that joins the
room with a token minted from the LiveKit secret, but without the call key, must
not. It is skipped when `livekit` (the extra), `livekit-server` or the broker is
missing. The same file runs a [call agent](#call-agents) end to end, once in a bot
that signs its own requests and once in a server-trusted one: see
[Testing an agent](#testing-an-agent).

## Call Agents

`tao_bot.call_agent.CallAgent` is a call handler that talks.
It answers the call and:

- decides with a local VAD when the caller starts and stops talking;
- streams each utterance into a **speech-to-text** hook, which only transcribes;
- answers it with a **reply** hook: the bot's own answer, as speech text and
  artifacts;
- speaks the text with a **text-to-speech** hook, a sentence at a time, the next one
  synthesized while one plays;
- yields when the caller talks over it (**barge-in**), and plays a thinking sound
  when the answer is late;
- tells the caller's client what it does (listening, thinking, speaking, captions)
  in sealed [data packets](protocol.md#call-data-packets);
- shows **artifacts** (pictures, files, links, cards) on the call screen as
  [`in_call` messages](protocol.md#messages-in-a-call), which stay in the chat;
- after the call sends a [summary](protocol.md#the-call-summary) that names them.

The library ships no speech vendor: you plug in yours. It ships the hooks, an
adapter for file-based transcription, and fakes for tests.

```python
from tao_bot import Bot, Call
from tao_bot.call_agent import Artifact, CallAgent, CallAgentSettings, CallTurn, ThinkingSound


async def reply(turn: CallTurn):
    """The answer to what the caller said: speech text deltas and artifacts."""
    async for delta in my_model.stream(turn.text, history=turn.history):
        yield delta                                        # spoken, sentence by sentence
    yield Artifact("**Route**", attachments=(route_png,))   # on the call screen


agent = CallAgent(
    stt=MyStreamingSTT(),                    # SpeechToText
    reply=reply,
    tts=MyTTS(),                             # TextToSpeech
    greeting=my_greeting,                    # optional: async (call) -> str | None
    summarize=my_summary,                    # optional: async (CallTranscript) -> str | None
    on_turn_end=my_turn_end,                 # optional: (turn, heard, interrupted)
    settings=CallAgentSettings(thinking_sound=ThinkingSound.from_wav("breathing.wav")),
)

bot = Bot(label="Assistant")
bot.call(agent, max_calls=2)                 # a CallAgent is a call handler
bot.run()
```

To vet the caller first, wrap it: decline, or `await agent(call)`.

```python
@bot.call(max_calls=2)
async def take(call: Call):
    if not allowed(call.peer_account_id):
        return await call.decline()
    await agent(call)
```

`await agent(call)` answers, runs the call until it ends, sends the summary and
returns. A call that ends before it is answered runs nothing but the greeting hook,
which is cancelled. `agent.session(call)` is the call's live `CallSession`.

### Hooks

Audio between the library and the hooks is 16-bit little-endian mono PCM; each hook
has its own `sample_rate`, and the library resamples from and to the call's 48 kHz.

```python
class SpeechToText(Protocol):
    sample_rate: int                                   # what push() takes, e.g. 24000
    async def open(self, call: Call) -> STTStream: ... # once per call, when it is answered

class STTStream(Protocol):
    async def push(self, pcm: bytes) -> None: ...      # audio of the current utterance
    def commit(self) -> Awaitable[Transcript]: ...     # the utterance is over: its final text
    async def aclose(self) -> None: ...

class TextToSpeech(Protocol):
    sample_rate: int
    def synthesize(self, text: str) -> AsyncIterator[bytes]: ...   # PCM of one sentence
```

- **STT.** The stream gets audio only while there is speech: 300 ms before the
  speech started, the utterance, and 200 ms after it, so silence is never sent (nor
  paid for). Audio pushed after `commit()` is called belongs to the next utterance.
  `commit()` returns that utterance's `Transcript(text, language=None)`; one that
  takes longer than `stt_timeout_s` (3 s) is dropped and logged. Commits come from
  the agent's VAD, never from the provider's.
  `BatchSpeechToText(transcribe, sample_rate=16000)` adapts a provider without
  streaming: it collects the utterance and calls `transcribe(wav_bytes)` (sync or
  async, returning `str` or `Transcript`) on commit, at the price of about 0.5 to
  1 s per turn.
- **Reply.** `reply(turn)` is an async generator (or returns an async iterator, or
  a string) of `str` text deltas and `Artifact`s. It runs one at a time per call
  and is **cancelled** on barge-in (`CancelledError` at any `await`), so it must be
  cancel-safe. It strips markup itself: the agent speaks whatever text it gets.
  `turn` is a `CallTurn`: `call`, `turn_id` (1, 2, …; the greeting is 0), `text`,
  `language`, `history` (the `CallLine(role, text, interrupted, turn)`s before
  this turn: `user` lines and what the caller heard of the `agent`), `artifacts`
  (ids sent so far), `started_at`, `timings` and `session`.
- **TTS.** `synthesize(text)` yields PCM as the provider streams it, or all at once.
  At most two sentences are synthesized at a time. A sentence that fails is skipped
  and logged; its caption still goes out.
- **Greeting.** Called the moment the call rings, while the agent answers; spoken
  when the answer is done. Past `greeting_timeout_s` (2.5 s) after the answer,
  `settings.fallback_greeting` is spoken instead; with neither, the agent just
  listens. It starts only when the caller is in the room and hears the agent
  (`call.wait_peer_ready`), so neither its first words nor its caption are lost on a
  slow connection. A caller that has not shown `greeting_peer_timeout_s` (4 s) after
  the answer is greeted anyway; that is also how long a caller that sends no
  microphone at all may wait, since LiveKit may never report it as connected. If the
  caller talks first, or leaves before the greeting starts, there is no greeting.
- **Summarize.** Called after an answered call ends, if the caller said something
  or an artifact was sent, with a `CallTranscript(call_id, peer_account_id,
  answered_at, duration_ms, lines, artifacts)`, where `artifacts` are
  `ArtifactRef(client_message_id, label)` (the filename, a link's host or the first
  line). A non-empty result is sent as the summary within `summary_timeout_s`
  (60 s).
- **on_turn_end(turn, heard, interrupted)** after each turn the caller started:
  `heard` is exactly what the caller heard of the answer (cut off with "…" when
  interrupted). Use it to put the bot's own history right.
- **VAD.** `vad` is a factory, called once per call: `default_vad` (WebRTC's VAD,
  aggressiveness 2, on the call's own 10 ms frames, behind an energy gate that keeps
  line noise and a muted microphone out), or `EnergyVAD` alone (also the fallback
  without `webrtcvad`), or anything with `is_speech(frame, sample_rate) -> bool`.

### Turn-taking and barge-in

- The caller starts talking after 120 ms of speech (`speech_start_ms`) and stops
  after 600 ms of silence (`end_of_turn_silence_ms`); then the utterance is
  committed. An empty transcript, or less than 250 ms of speech
  (`min_utterance_ms`), is not a turn. A monologue is committed every
  `max_utterance_s` (60) but answered once.
- If the caller goes on while the agent is still thinking, the reply is cancelled
  and the two pieces become one turn.
- While the agent speaks, 150 ms of the caller's voice **ducks** it to a quarter
  (`barge_in_duck_ms`, `duck_gain`); 300 ms of silence brings it back. 400 ms of
  voice within 600 ms (`barge_in_cut_ms`) **cuts** it: the queued audio is dropped
  (`call.stop_playback()`), the reply is cancelled, a caption with
  `interrupted: true` goes out, and what the caller said is the next turn. A short
  "mm-hm" over the agent is not a turn. The caller's client can also send
  `interrupt` (a tap).
- The agent's line in the history is what was heard: the sentences that played,
  and the one under way cut at the nearest word, plus "…".
- The agent's audio source holds 200 ms (`source_queue_ms`), so a cut is heard at
  once. The callers' devices cancel the echo of the agent's voice themselves; do not
  add echo cancellation to the bot.
- **Thinking sound.** `settings.thinking_sound` is a `ThinkingSound(pcm,
  sample_rate, after_ms, volume)` that loops while the caller waits: it starts
  `after_ms` after the caller stopped talking (or after the agent's last words,
  between sentences of a slow answer) when no speech is ready yet, and is cut the
  moment speech starts or the caller talks. `ThinkingSound.from_wav(path,
  after_ms=800)` takes a 16-bit WAV, such as a soft breathing loop for a bot whose
  model is slow; each bot can have its own. The default is two quiet guqin notes
  every 1.5 s, from 2.1 s after the end of speech; `None` turns it off.
  `random_start=True` starts a long, uneven loop somewhere else at every pause,
  fading in over 150 ms.
- **Ambient sound.** `settings.ambience` is an `AmbientSound(pcm, sample_rate,
  volume, fade_in_ms=2000)` (or `AmbientSound.from_wav(path)`) played quietly under
  the whole call — a café, rain — mixed under the agent's speech and thinking
  sound and alone in between, from a random place in its loop. `None` (the
  default) plays nothing.
- **Idle.** With no speech for `idle_prompt_after_s` (60), the agent says
  `idle_prompt` once; `idle_hangup_after_s` (30) later it says `idle_goodbye` and
  hangs up. Without those strings it hangs up silently. **Limit:** at `max_call_s`
  (1800) the sentence under way finishes, `limit_goodbye` plays and the agent hangs
  up. The library has no default text for any of these.

### Artifacts

```python
yield Artifact("Here is the route", attachments=(Attachment(kind="image", filename="route.png",
                                                           mime_type="image/png", data=png),))
client_message_id = await turn.session.show(Artifact("**Card**\n:::[Again|Again=>again]"))
```

An `Artifact(text, attachments)` the reply yields, or that any code passes to
`await session.show(artifact)`, is sent at once, without waiting for speech: a
`tao-silence-message` with a fresh `client_message_id`, `"in_call": {"call_id": …}`,
`push_behavior: "suppress"` and no thread, plus the self-sync copy for a bot that
signs its own requests. Artifacts go out in order. An attachment over 256 KiB goes
through the broker's encrypted file store (`publish_attachment`). Buttons are the
usual `:::[...]` syntax in the text. A message other code sends into the call with
`message_plaintext(..., in_call=call.call_id)` counts once you call
`session.note_artifact(client_message_id, label)`.

### Settings

`CallAgentSettings` is a frozen dataclass; the defaults:

| Field | Default |
|---|---|
| `speech_start_ms` / `end_of_turn_silence_ms` / `min_utterance_ms` / `max_utterance_s` | 120 / 600 / 250 / 60 |
| `preroll_ms` / `tail_ms` / `stt_timeout_s` | 300 / 200 / 3.0 |
| `barge_in_duck_ms` / `duck_gain` / `duck_release_ms` / `barge_in_cut_ms` | 150 / 0.25 / 300 / 400 |
| `source_queue_ms` | 200 |
| `thinking_sound` | two guqin notes every 1.5 s, from 2.1 s after the end of speech |
| `greeting_timeout_s` / `fallback_greeting` | 2.5 / `None` |
| `greeting_peer_timeout_s` | 4.0 |
| `idle_prompt_after_s` / `idle_hangup_after_s` | 60 / 30 |
| `idle_prompt` / `idle_goodbye` / `limit_goodbye` | `None` |
| `max_call_s` / `summary_timeout_s` | 1800 / 60 |
| `signals` | `True` (data packets) |

### Latency

From the end of the caller's speech to the first audible word the target is 2 s at
the median: 600 ms to know the caller stopped, then the STT's final text, the
reply's first sentence and the TTS's first audio. Each turn logs one line, and its
numbers are in `turn.timings` (`TurnTimings`):

```text
call <id> turn <n>: eou 0.60 stt 0.28 first_text 0.71 first_audio 0.24 total 1.83 (interrupted no)
```

At the end of a call the agent logs the median and 90th percentile of `total`.

### Testing an agent

`tao_bot.call_agent` ships fakes: `ScriptedSTT(texts)` returns the next text on each
commit (and keeps how much audio each utterance had), `ToneTTS()` speaks each
sentence as a tone of the frequency it names ("Hello at 523 Hz for 0.6 s."), and
`EnergyVAD` hears tones. `Bot/tests/test_call_agent.py` runs the agent against a
fake call (scripted frames, playback paced like LiveKit's), and checks the sealed
packets against the protocol's vector. `Bot/tests/test_calls_e2e.py` has a bot call
an agent through the real broker and LiveKit: the greeting is heard, the packets
open, the artifact arrives with `in_call`, talking over the long sentence silences
it within 600 ms with an `interrupted` caption, the summary names the artifact, and
nothing opens without the call key.

### The parrot

`tao_bot.call_agent_demo` is an agent to try on a phone with no speech provider:
call it, say something, and it plays back what it heard (its "speech" is a chime,
and the captions show the text); talk over it to stop it. It shows its picture on
the first turn, a card every third, and sends a summary.

```bash
cd Bot
uv run python -m tao_bot.call_agent_demo --base-url http://127.0.0.1:1033
```

## Audio Replies

Use `chat.reply_audio()` to send an audio message:

```python
@bot.message
async def voice(chat: Chat):
    audio = await synthesize_mp3(chat.text)
    return chat.reply_audio(
        "",
        audio,
        filename="reply.mp3",
        mime_type="audio/mpeg",
        description="Transcript shown next to the play button",
    )
```

The `description` is what the client displays next to the play/pause control.

## Raw Payload Replies

`chat.reply_raw()` returns encrypted plaintext exactly as received:

```python
@bot.message
def echo_raw(chat: Chat):
    return chat.reply_raw()
```

This is useful for testing attachments, buttons, and unknown future payload
fields because it preserves the full client-owned payload.

## Persistent Bot State

The state file stores private keys, public keys, device id, display label,
avatar path, profile fingerprint, sent-profile markers, the contacts'
[pinned keys](#contact-keys) (`pinned_keys`), the ids of the last messages
answered (`handled_message_ids`), the [groups](#the-groups-the-bot-holds) it checked
(`groups`), and any bot-specific extra state. A token bot's
state file holds only its cursor, the answered ids and the extra state.

Use `@bot.startup` to load custom state and `@bot.persist` to write it back:

```python
from typing import Any

bot = Bot(label="Counter Bot", state_file="/private/tmp/counter-bot.json")
counts: dict[str, int] = {}


@bot.startup
def load(state: dict[str, Any]) -> None:
    raw = state.get("counts")
    if isinstance(raw, dict):
        counts.update({str(k): int(v) for k, v in raw.items()})


@bot.persist
def save() -> dict[str, Any]:
    return {"counts": counts}


@bot.message
def count(chat: Chat):
    counts[chat.account_id] = counts.get(chat.account_id, 0) + 1
    return f"Message #{counts[chat.account_id]}"
```

`@bot.persist` is called when the bot writes its normal profile/key state.

## Lower-Level Client

For bots that need protocol control, `TaoBotClient` is exported too:

```python
from tao_bot import AccountKeys, TaoBotClient

keys = AccountKeys.generate()
client = TaoBotClient("http://127.0.0.1:1033", keys, "custom-device")
# On an invite-only broker: TaoBotClient(..., admin_token=..., invite_code=...)
```

Useful methods:

- `register_identity(display_name, device_label, avatar=None)`
- `register_account(display_name)`
- `register_device(label)`
- `update_account_profile(display_name, avatar)` — also declares the account a bot
  (`"kind": "bot"`), so people's clients list it as one (protocol "Declaring a bot")
- `account_public(account_id)`
- `request_subscription(target_account_id)`
- `pending_subscriptions()`
- `accept_subscription(requester_account_id)`
- `presence(account_id)`
- `send_message(envelope)`
- `send_delegated_message(envelope)` - see [Delegated Self-Sync](#delegated-self-sync)
- `delete_messages(*, peer_account_id=None, chat_id=None, client_message_ids=(),
  message_ids=(), file_ids=())` - see [Deleting Messages](#deleting-messages)
- `account_contact_card(account_id, *, display_name=None, kind=None)` - see
  [Contact Cards](#contact-cards)
- `inbox()`
- `history_around(message_id, limit=200)`
- `chat_pins(peer_account_id)`
- `pin_message(peer_account_id, client_message_id=None, transport_message_id=None)`
- `unpin_message(peer_account_id, pin_id)`
- `chat_banner(bot_account_id)`
- `bot_chat_banner(viewer_account_id)`
- `set_bot_chat_banner(viewer_account_id, envelope)`
- `clear_bot_chat_banner(viewer_account_id)`
- `live_envelopes()`
- `live_deliveries(calls=False)` - the live socket as envelopes and, with
  `calls=True`, `CallInfo`s ([Calls](#calls))
- `start_call(call_id, invite, media="audio")`, `answer_call(call_id)`,
  `end_call(call_id, reason)`, `calls()` - see [Calls](#calls)
- `server_info()`
- `ack(message_ids)`

Most bots should stay on the `Bot`/`Chat` API. A running bot's own client is
`bot.client`.

A failed request raises `TaoBotRequestError` (a `RuntimeError` with `.status` and
the decoded `.payload`).

## Quiet Messages And Origin

A bot that also serves the person somewhere else — a browser extension, a web
dashboard — sometimes copies into TaoS an answer the person has already read
there. Mark that copy `quiet` (no unread badge, no alert, no audio autoplay) and
say where it came from with `origin`:

```python
from tao_bot.app import message_plaintext

plaintext = message_plaintext(
    answer,
    quiet=True,
    origin={"surface": "browser", "label": "Chrome · macOS"},
)
```

`message_plaintext_with_attachments(...)` takes the same keywords. Both fields
are omitted by default, so existing payloads stay byte-identical. Clients honour
`quiet` only on messages from a bot contact and show `origin` as a small caption
("from the browser").

A quiet message should go out with `push_behavior="suppress"` so older clients get
no push either. The runtime does that when a handler returns quiet plaintext, and
sends no push. For a streamed copy pass `quiet` to `drive_stream` (or to
`stream_reply` on either app):

```python
from tao_bot import StreamingReply, drive_stream


async def send(plaintext, push_behavior, push_preview, push_image_url):
    ...  # encrypt and post one envelope


await drive_stream(send, StreamingReply(chunks=tokens), quiet=True, origin=origin)
```

With `quiet`, the anchor carries `quiet`/`origin`, the deltas and `done` inherit
it, and every envelope — `done` included — is sent with `suppress`. Without it streaming is unchanged: only `done` notifies.

## Delegated Self-Sync

The person's own question, typed in the browser, belongs in TaoS as *their*
outgoing message rather than a bot message. A person can let one bot write their
side of their chat with that bot (their client grants it with
`PUT /v1/delegations/{bot_account_id}`). The bot then seals and signs the copy
itself; the person's private keys never leave their devices.

```python
from tao_bot import DelegationRequired, delegated_sync_plaintext

person = await client.account_public(person_account_id)
envelope = keys.delegated_sync_envelope(
    sender_device_id=client.device_id,
    account_id=person_account_id,
    account_encryption_public_key=person["encryption_public_key"],
    plaintext=delegated_sync_plaintext(
        question,
        chat_account_id=keys.account_id,  # the bot's own account
        thread_root_id=thread_root_id,
        origin={"surface": "browser", "label": "Chrome · macOS"},
    ),
)
try:
    await client.send_delegated_message(envelope)
except DelegationRequired:
    # Not granted, or revoked: quote the question in an ordinary (quiet) bot message.
    ...
```

- `delegated_sync_plaintext(text, *, chat_account_id, thread_root_id=None,
  client_message_id=None, origin=None, attachments=())` builds a
  `tao-silence-message` whose `sync_recipient_account_id` is `chat_account_id`,
  minting a `client_message_id` when none is given. `chat_account_id` must be the
  bot's own account id: clients discard a delegated copy aimed at any other chat.
- `keys.delegated_sync_envelope(*, sender_device_id, account_id,
  account_encryption_public_key, plaintext)` returns an envelope from the person
  to the person, sent from the bot's device, sealed to the person's encryption
  key, signed with the bot's key, with `push_behavior="suppress"`. The bot cannot
  decrypt it afterwards.
- `client.send_delegated_message(envelope)` posts it to
  `POST /v1/delegated-messages`. It raises `DelegationRequired` (a
  `TaoBotRequestError`) when the broker answers `403 delegation required`. Other
  failures raise the usual `TaoBotRequestError` — among them
  `403 accepted subscription required`, when the grant exists but the bot's
  subscription with the person is no longer accepted. Remember a refusal for a
  while instead of retrying on every message.

The broker never pushes an accepted copy and delivers it to every device of the
person, stamped with `delegated_by`. Token-mode bots cannot send one.

## Moderation Posting Tool

Operators with `TAO_ADMIN_TOKEN` can post a valid encrypted message as a bot or
copied user account without running that account's full bot loop:

```bash
uv run python -m tao_bot.moderation send \
  --base-url http://127.0.0.1:1033 \
  --admin-token "$TAO_ADMIN_TOKEN" \
  --state-file /private/tmp/tao-echo-bot-1033.json \
  --recipient-account-id "<account-id>" \
  --text "hello from the moderation panel" \
  --self-sync
```

Use `--transfer-payload` instead of `--state-file` to post as a copied user
account. The tool reads the sender private keys locally, encrypts for the
recipient, signs the envelope, and sends it to `POST /v1/admin/messages/send`.
The server never receives plaintext or private keys.

## Included Bots

Echo bot:

```bash
cd Bot
uv run python -m tao_bot.echo --base-url http://127.0.0.1:1033
```

Riddle bot:

```bash
cd Bot
uv run python -m tao_bot.riddle --base-url http://127.0.0.1:1033
```

LLM bot:

```bash
cd Bot
uv run python -m tao_bot.llm --base-url http://127.0.0.1:1033
```

The LLM bot reads `OPENROUTER_API_KEY` from `.env`, uses OpenRouter for text
generation, keeps per-chat or per-thread history in its state file, and can
return an audio reply through Venice TTS when the incoming message includes
audio plus text or audio transcription.

Call echo bot ([Calls](#calls)): call it and it says back what it hears; write
"call me" and it rings you, plays three notes and hangs up. The parrot
(`python -m tao_bot.call_agent_demo`) is the same idea as a [call agent](#call-agents).

```bash
cd Bot
uv sync --extra calls
uv run python -m tao_bot.call_echo --base-url http://127.0.0.1:1033
```

## Testing a bot

`tao_bot.testing` runs a bot's handlers without a broker, through the same code as
the running bot: every message is signed by a person, sealed to the bot, checked
against the person's pinned keys, opened, handled, answered and acknowledged —
against `FakeBroker`, a broker in memory that keeps what the bot sent, uploaded
and acknowledged.

```python
import asyncio

from tao_bot.testing import BotTester

from my_bot import bot  # the module's Bot, with its handlers registered


def test_greets_by_name():
    async def scenario():
        async with BotTester(bot) as tester:
            alice = tester.person("Alice")
            replies = await alice.say("hi")
            assert replies.texts == ["Hello, Alice!"]

    asyncio.run(scenario())
```

- `BotTester(bot, capabilities=…)` attaches the bot to a fresh `FakeBroker` until
  `close()` or the end of `with` / `async with`: `bot.send` and `bot.client` work
  as in a running bot meanwhile. `capabilities` are what the fake broker lists
  (hosted files by default; `()` makes files go inline).
- `tester.person(name)` is a new account that added the bot. `await
  person.say(text, thread_root_id=…, attachments=[…])` sends a message and returns
  the `Replies` the bot sent back while it handled it: `replies.texts` (messages,
  and the whole text of a finished stream), `replies.messages`,
  `replies.attachments`, and each `Received` item with `kind`, `text`, `payload`,
  `client_message_id`, `thread_root_id`, `push_behavior` and the `envelope`. The
  bot's profile is left out of `say()`'s answer; `person.inbox` has everything.
- `await person.press(title)` taps a button; `await person.send(plaintext)` sends
  any payload; `person.envelope(plaintext)` is the signed envelope itself, for
  `await tester.deliver(envelope)`.
- `await person.upload(data, filename=…)` is a file the person attaches (pass it
  in `attachments`), which `chat.download` fetches; `await
  person.download(attachment)` opens one the bot sent.
- `tester.failures` (and `tester.errors`) list the handler failures the bot gave
  up on; `tester.broker` has `sent`, `acked`, `files`, `banners`
  and `deleted`.
- For [contact keys](#contact-keys): `person.rotate_key()` makes a rotation the
  account signs, `tester.broker.swap_key(account_id)` hands out a key nobody
  vouched for, and `tester.expire_pins()` makes the bot look at the broker again
  at its next message. `person.block_bot()` makes the broker refuse what the bot
  sends that person (`403 blocked`), and `person.freeze()` / `person.unfreeze()`
  switch the person's account off and on (`403 account_frozen`).

- Groups: `tester.group(...)`, `person.say_in(group, ...)` and the rest
  ([Testing a bot in a group](#testing-a-bot-in-a-group)).

Handlers behave the same in token mode, so the kit runs the key-holding path only.

## Minimal Test Loop

1. Start the local stack:

```bash
./server-restart.sh
```

2. Copy the printed bot account id from the bot log or state file.
3. Add that account id in the macOS client.
4. Send a message.
5. The bot should auto-accept the subscription and reply through the live
   WebSocket path.


## Saved Messages and E2E hosted files

These helpers are on the signed, account-key `TaoBotClient` (not the server-trusted
bearer-token API). They never upload plaintext, filenames or file keys:

```python
from tao_bot import AccountKeys, TaoBotClient
from tao_bot.app import message_plaintext_with_attachments

keys = AccountKeys.generate()  # Normally load your existing durable identity.
client = TaoBotClient("https://your-broker.example", keys, "bot-device")
# Account/device must already be registered. A peer must have accepted consent.
attachment = await client.publish_attachment(
    peer_account_id, b"private document bytes",
    filename="notes.pdf", mime_type="application/pdf", document_type="com.adobe.pdf",
)
plaintext = message_plaintext_with_attachments("Here are the notes", (attachment,))
envelope = keys.message_envelope(
    sender_device_id=client.device_id,
    recipient_account_id=peer_account_id,
    recipient_encryption_public_key=peer_encryption_public_key,
    plaintext=plaintext,
)
await client.send_message(envelope)
```

`publish_attachment` checks `encrypted-files`: capable brokers get only fresh
AES-256-GCM combined ciphertext; old brokers return a normal inline `Attachment`.
The helper supports `kind="image"`, `"audio"`, `"video"` or `"file"` with the same
lazy descriptor. `Attachment.blob` is an optional exported `FileBlob` with
`file_id`, `key_b64`, ciphertext `sha256`, and **plaintext** `size_bytes`.
Serialization keeps `data:""`; inline decoding/sending is unchanged. Metadata
stays inside the encrypted envelope. The broker's upload response size instead
counts encrypted bytes (plaintext + 28).

For explicit control, `await client.upload_encrypted_file(recipient, bytes)`
returns a `FileBlob` and requires a capable broker. `encrypt_file` and
`decrypt_file` are also exported for offline crypto (one encrypted file, or one part:
`FileBlob.part_blobs()`). Uploads validate the returned digest/size; zero-byte
plaintext files are valid; one encrypted file is at most 64 MiB (broker settings may
lower this), and a bigger plaintext goes [in parts](protocol.md#big-files-in-parts):
parts of 64 MiB under one key, uploaded in turn, each retried on its own (up to three
times) when the link drops; `FileBlob.parts` lists them (`FilePart`: `file_id`,
`sha256` and `size_bytes` of its ciphertext), `FileBlob.file_ids` names them all, and
`download_encrypted_file` fetches, checks and joins them. Quota, consent and transport
failures remain errors, not silent fallback to another storage surface.

Decoding a message never downloads a blob. In a handler, `await
chat.download(attachment)` fetches it (or returns the inline `data`); with a
client of your own:

```python
if attachment.blob is not None:
    data = await client.download_encrypted_file(attachment.blob)
else:
    data = attachment.data  # Legacy inline content.
```

Downloads use signed raw binary GET and check encrypted SHA-256, AEAD tag and
plaintext size. A failed check raises, never returns unauthenticated plaintext.
The uploader, declared recipient, or explicitly added file reader can read,
including after unsubscribe. These
helpers do not implement an automatic cache, pinning, background fetch or search;
applications own their local cache/search policy.

To save privately into the bot account itself:

```python
attachment = await client.publish_attachment(
    keys.account_id, b"private saved bytes", filename="private.bin",
    mime_type="application/octet-stream",
)
await client.save_message("A note to myself", attachments=(attachment,))
```

`save_message` sends exactly one own-to-own encrypted envelope via
`/v1/saved-messages`, with encrypted `sync_recipient_account_id` set to self. It
reaches siblings, skips the writer, never pushes, and is excluded from ordinary
history pruning. `send_saved_message(envelope)` is the low-level variant and
requires an own-account/own-device envelope. Saved requires `saved-messages`;
there is no prunable ordinary-send fallback and no delegated Saved send.

### Hosted files in server-trusted token mode

`TaoBotTokenClient` also exposes `upload_encrypted_file`, `publish_attachment`
and explicit `download_encrypted_file`. These require no private identity keys:
file POST/GET use the bot's bearer token at `/v1/bot-api/files`. The bot must be
the uploader, declared recipient, or an explicitly added file reader to read;
unsubscribe does not remove access
to already delivered references. Uploads require self or an accepted peer.
Revoked tokens and inactive server-side bot devices cannot access files.

```python
from tao_bot import TaoBotTokenClient
from tao_bot.app import message_plaintext_with_attachments

client = TaoBotTokenClient(base_url, bot_token)
attachment = await client.publish_attachment(
    peer_account_id, b"document bytes", filename="notes.pdf",
    mime_type="application/pdf",
)
await client.send(
    peer_account_id, message_plaintext_with_attachments("Notes", (attachment,)),
)
# In an incoming handler, parsing chat.attachments does not fetch file content;
# data = await chat.download(chat.attachments[0]) does, for either kind.
```

The helpers use the same fresh AES-256-GCM keys, combined ciphertext, `FileBlob`
shape, plaintext-size checks, digest/AEAD verification, zero-byte support and
capability-aware inline fallback as the account-key client. A hosted attachment
keeps `data:""`; `Attachment.data` is not populated by decoding the descriptor.
Metadata and keys never enter a file upload request. **However, token-mode message
send/updates are plaintext and server-trusted, so descriptors/keys in messages are
visible to the server. This does not provide E2E secrecy from the broker.**

All SDK requests carrying signed or bearer credentials reject redirects,
including same-origin redirects, before sending a second request. HTTP error
bodies are capped at 64 KiB (plus one overflow probe); token file upload receipts
are capped at 4096 bytes (plus one probe), and binary fetches are capped at the
expected ciphertext size plus one probe before integrity validation. Long-poll
socket timeouts continue to outlast the requested wait.

New lazy blobs require upgraded receiving clients/bots. No per-recipient feature
negotiation is added; inline compatibility remains for old broker capabilities
and old inline history, not automatic compatibility with an old receiving binary.

### File-vault grants

A household server can receive individual file keys from Saved Messages, without
receiving the person's account private keys, chats or Saved history. Configure
its account as `TAO_FILE_VAULT_ACCOUNT_ID` on the broker, optionally with
`TAO_FILE_VAULT_LABEL` (default `server`). The broker advertises `file-vault` and
`file_vault: {account_id: str, label: str}` **only** while that account exists;
invalid/missing config omits both. Users must explicitly enable their own
sharing switch before future grants can be added/sent.

The signed, account-key `TaoBotClient` adds:

```python
await client.get_file_vault()                  # {"enabled": False} by default
await client.set_file_vault(True)              # {"enabled": True}; strict bool
await client.add_file_reader(file_id, vault_id) # {"file_id": str, "readers": [str]}
```

Wire routes are signed `GET /v1/accounts/me/file-vault`, signed
`PUT /v1/accounts/me/file-vault` with `{"enabled":true|false}`, and signed
`POST /v1/files/{file_id}/readers` with `{"account_id":"<vault-id>"}`.
Each requires an active signer device. The setting is per signed account;
`set_file_vault` rejects non-`bool` arguments locally, and the broker rejects
non-JSON-booleans with `400`. Switch routes return `404` if no existing vault
is configured. Reader additions require the file's **uploader**, the exact
configured existing vault, and the uploader's enabled switch: foreign, missing
or malformed file IDs are `404`, disallowed readers/switch-off are `403`.
`readers` contains sorted explicitly added account IDs only, not the uploader
or original recipient. Repeated allowed additions are idempotent.

There are **no token-API control routes** or `TaoBotTokenClient` switch/reader
helpers. Either kind of vault recipient uses its existing explicit
`download_encrypted_file(blob)` method: signed `GET /v1/files/{file_id}` or
bearer `GET /v1/bot-api/files/{file_id}`. Reader access survives unsubscribe and
disabling the switch. There is **no reader revocation**: disabling prevents
future grants, not access to already shared files/keys/downloaded bytes.

Register a grant handler independently of ordinary messages:

```python
from tao_bot import Bot, FileGrant

bot = Bot()

@bot.file_grant
async def receive_file(chat, grant: FileGrant):
    # Persist metadata/descriptor without downloading unless processing needs it.
    remember(grant.sender_account_id, grant.source_message_id, grant.attachment)
    # Fetch only when processing needs it:
    # contents = await chat.download(grant.attachment)
    # Return None: receiving a grant does not establish permission to reply.
```

Exported `FileGrant` is a frozen dataclass with fields
`sender_account_id: str`, `attachment: Attachment`, `source: str`,
`source_message_id: str`, `saved_at_ms: int`. The attachment is a lazy blob
reference for any binary kind (`image`, `audio`, `video`, `file`);
`Attachment.data` remains `None`. `source` is currently exactly `"saved"`,
`source_message_id` is the Saved payload's `client_message_id`, and
`saved_at_ms` is integer Unix ms. Neither parsing nor dispatch downloads bytes.

The shared parser recognizes `kind:"tao-silence-file-grant"` with `version:"v1"`,
`quiet:true`, a well-formed blob attachment (`data:""`), and valid source/time
fields. The account-key runtime and token runtime dispatch to
`handler(chat, grant)`, supporting sync/async handlers like `bot.secret`.
A grant **never reaches `@bot.message` or `@bot.buttons`**, even without a
registered grant handler. Malformed grants are dropped with a warning and
never fall through as ordinary messages. Valid, unhandled and malformed grants
are acknowledged normally; the account-key runtime does not auto-send a reverse
profile message for them. A grant handler that raises is handled like any other
([Errors](#errors)); with `max_attempts` above one, make processing idempotent.

Clients first add the reader, then send one encrypted ordinary
`POST /v1/messages` envelope per file, with `push_behavior:"suppress"` and
**no self-sync copy**. Its plaintext is:

```json
{"version":"v1","kind":"tao-silence-file-grant","quiet":true,
 "attachment":{"kind":"file","filename":"...","mime_type":"...","data":"",
   "blob":{"file_id":"...","key_b64":"...","sha256":"...","size_bytes":123}},
 "source":"saved","source_message_id":"<Saved client_message_id>","saved_at":1792562866670}
```

Copy `attachment` exactly from the Saved message, including optional metadata.
Original Saved envelopes, signatures and history are not rewritten. A sender
whose switch is on can send suppressed envelopes to the exact currently
configured vault **without an accepted subscription**. This creates no roster
entry/subscription, sends no push, and grants no permission in reverse: the
vault still needs normal accepted consent to reply. `notify`, other recipients,
and switch-off retain ordinary subscription checks (exact retries of existing
envelopes remain idempotent). The broker cannot inspect E2E `kind`: the exception
admits any otherwise valid suppressed envelope satisfying these conditions,
not only file-grant plaintexts. The client is responsible for sharing only the
chosen file keys, never account keys or chats; token-mode grants remain
server-readable by design.
