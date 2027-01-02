# TaoS Protocol v1

## Timestamp units and legacy messages

**Message times are integer milliseconds since the Unix epoch.** New envelope
`sent_at` values and optional encrypted payload times `reacted_at`, `edited_at`,
`read_at` use milliseconds. All send paths, including server-trusted bots, follow
this rule. Older signed messages can contain seconds: for **display and ordering**,
normalize `value < 100000000000` as `value * 1000`, otherwise use it unchanged.
Never overwrite `sent_at` in a signed envelope, in stored envelope JSON, or in the
signature canonical string. Edits/reactions/receipts without their optional own
clock inherit the containing envelope's normalized time. Existing encrypted
payloads are never migrated; legacy optional clocks follow the same reader rule.

Schema **15**, `0015_message_timestamps_ms.sql`, atomically converts the following
broker-owned storage clocks from seconds to milliseconds only when their value
is below that threshold; NULL stays NULL and already-ms values stay unchanged:

| Storage / wire field | Before schema 15 | Schema 15 onward |
|---|---|---|
| `encrypted_messages.accepted_at` | seconds | ms |
| `device_deliveries.created_at` / `acked_at` | mixed seconds/ms / seconds | ms |
| `devices.created_at` / `last_seen_at` / `dormant_since` | seconds | ms |
| `accounts.created_at`, `device_push_tokens.updated_at` | seconds | ms |
| `subscriptions.updated_at`, `delegations.created_at` | seconds | ms |
| `roster_entries.created_at` / `updated_at` / `deleted_at` (wire `removed_at`) | seconds | ms |
| `chat_pins.pinned_at`, `chat_banners.updated_at`, `thread_summaries.updated_at` | seconds | ms |
| `mini_apps.created_at`, `mini_app_instances.created_at` / `pinned_at` | seconds | ms |
| `mini_app_events.created_at` / `acked_at` | seconds | ms |
| `contact_bundles.created_at` / `expires_at` | seconds | ms |
| `bots.created_at`, `bot_tokens.created_at` / `revoked_at` | seconds | ms |
| admin chat `first_sent_at` / `last_sent_at` aggregates | raw mixed units | normalized ms |

`encrypted_messages.sent_at` and `chat_banners.sent_at` are **not rewritten**:
they are signed. SQL history/cursors and admin aggregates compare their normalized
values, with an expression index for timestamp-based pagination. `before` accepts
legacy seconds or ms; sequence cursors remain sequence numbers, never epochs.
Causal sequences still take precedence when present; clients normalize time before
slotting unsequenced legacy/pending messages among sequenced ones.

The broker adds **unsigned `accepted_at_ms`** to send responses (including exact
retries) and envelope transport metadata in inbox, history, live delivery and
admin history; the plaintext Bot API updates also include it. This is the stored
broker acceptance time, not a time to replace the author's `sent_at` for display.
It is excluded from signatures and sender-provided values are discarded. Old
clients may ignore this additive field. Bot API updates' `sent_at` is normalized
ms too, since updates are unsigned decrypted records, not signed envelopes.

Compatibility: readers should use the magnitude rule for **all displayed broker
epochs** when talking to older brokers. Current Apple pin/banner readers and web
admin already tolerate both units; contact/device detail readers are updated too.
Old clients that assumed seconds for contact/device details must be updated before
showing these metadata dates; core message signatures and ticket launch stay
compatible. Contact-bundle expiry input accepts old seconds as well as ms.

**Exceptions (not message clocks):** request `x-tao-timestamp` / signed request
`timestamp` and persisted replay nonces remain **seconds**, as do JWT `iat`,
`server_time`, live/Mini App ticket `expires_at`, and account-transfer QR
`created_at`. Their existing signature/skew/TTL contracts do not change. Poll
`wait`, timeout/duration fields and configured idle days/seconds remain durations,
not epoch timestamps; device sleep/wake converts durations to ms internally.

## Identity

An account is identified by the SHA-256 digest of its raw Ed25519 signing public key, encoded as base62 with digits, uppercase Latin letters, and lowercase Latin letters. An account that [reissued its keys](#key-rotation) keeps its id: the hash of its **first** signing key.

Each account has:

- `signing_public_key` for request and envelope signatures.
- `encryption_public_key` for message encryption.
- optional server-stored `display_name` and image `avatar` profile fields.
- one or more `device_id` values.

The account's devices share its key pair, and each device also has a key of its own, the device key, which the account uses to hand its devices new keys when it [reissues them](#key-rotation). Delivery is device-aware: each active recipient device gets its own delivery row and ack state.

Presence is device-aware too. A live WebSocket session marks one
`account_id`/`device_id` pair online until the socket closes.

Scope matters:

- Account-scoped state: profile, subscriptions, roster, and durable history.
- Device-scoped state: registered devices, push tokens, live sessions, pending
  inbox rows, and inbox ack state.

History is not per-device. A device proves authority to read the signed
account's history, but the server filters history by account.

## Registration

`POST /v1/accounts` is the only unsigned endpoint.

The request body is:

```json
{
  "display_name": "Alice",
  "signing_public_key": "base64url",
  "encryption_public_key": "base64url",
  "key_bundle_signature": "base64url",
  "invite_code": "optional, see Invites"
}
```

`invite_code` is optional and outside the signature; a broker that registers only by
invitation needs it ([Invites](#invites)). `encryption_public_key` must decode to 32 bytes
(an X25519 key), `400` otherwise.

The signature covers:

```text
tao-silence:key-bundle:v1
signing-public-key:{signing_public_key}
encryption-public-key:{encryption_public_key}
display-name:{display_name_or_empty}
```

`GET /v1/accounts/{account_id}` is signed and returns public account data:

```json
{
  "account_id": "base62",
  "display_name": "Echo Bot",
  "avatar": {
    "kind": "image",
    "filename": "avatar.png",
    "mime_type": "image/png",
    "data": "base64url"
  },
  "signing_public_key": "base64url",
  "encryption_public_key": "base64url",
  "active_device_ids": ["echo-bot-device"],
  "kind": "bot",
  "notification_sound": "rise",
  "key_bundle": {"version": 2, "issued_at": 1790000000000, "signature": "base64url"},
  "key_chain": []
}
```

`key_bundle` and `key_chain` are the [key bundle](#key-bundle-v2) and the
[key chain](#key-rotation). `kind` is `bot` for an account that [declared itself a bot](#declaring-a-bot) or is
one of the broker's own [server-trusted bots](#bot-api-server-trusted-bots), and
`person` otherwise. `notification_sound` is the [sound](#notification-sounds) its
messages knock with. `"accepts_calls": true` is present when the account
[takes calls](#accepts-calls), and absent otherwise; `"frozen": true` while the server
admin has [switched it off](#frozen-accounts), and absent otherwise.

<a id="who-sees-an-accounts-devices"></a>
**Who sees an account's devices** (since December 2026). `active_device_ids` is filled
only for a signer close to the account: the account itself, an account with an
accepted [subscription](#subscriptions) with it, or a fellow member of
[We](#we-the-servers-shared-chat) or of one [group](#groups-schema-33). Anybody else gets
the same public part with `"active_device_ids": []` (the field stays, so older clients
still decode it). Roster contacts (`GET /v1/roster`, `PUT /v1/roster/{id}`) follow the
same rule — a roster entry alone is no relationship — and so does
[presence](#inbox-and-live-delivery): `GET /v1/presence/{account_id}` answers
`{"account_id": "…", "online": false, "online_device_ids": []}` to anybody else, whatever
the account's state. Clients read device ids and presence only for their contacts (the
apps ask presence for bot contacts only), so nothing they show changes.

`GET /v1/accounts/{account_id}/avatar` is public and returns the account's
server-stored profile avatar bytes with the stored image MIME type. The avatar is
already public account profile data and is used by iOS rich notifications. APNs
payloads build this URL from the broker's [public address](#the-brokers-public-address)
and leave it out when the broker has none; there is no default address and no
`APNS_PUBLIC_BASE_URL`.

`PUT /v1/accounts/me/profile` is signed by an active device and updates the
server-stored public profile for the signed account:

```json
{
  "display_name": "Echo Bot",
  "avatar": {
    "kind": "image",
    "filename": "avatar.png",
    "mime_type": "image/png",
    "data": "base64url"
  }
}
```

Omit `display_name` or `avatar` to leave that field unchanged. Send an empty
`display_name` string to clear the pseudonym. Send `null` for `avatar` to clear
it. The server accepts image avatars up to 4 MiB after base64 decoding. An account
may also have a short looping video avatar next to the image: see
[Video avatars](#video-avatars).

<a id="declaring-a-bot"></a>
The profile also takes an optional `kind`, `person` or `bot`: what the account
says it is. An automated account that holds its own keys — a bot built on the
[Python bot library](python-bot-library.md) — sends `"kind": "bot"`, because the
broker has no other way to know it is one. Every [roster](#roster) that lists a
declared bot reports it as `bot`, whatever kind was stored for it, so clients show
it as a bot and honour its `quiet` messages and the
[Delegated Self-Sync](#delegated-self-sync) switch. Omit `kind` to leave it
unchanged; send `person` to withdraw the declaration.

<a id="accepts-calls"></a>
A bot that answers [calls](#calls) says so with an optional boolean
`accepts_calls` (schema **28**, migration `0028_accepts_calls.sql`, a column of
`accounts` that is false for every existing account). Omit it to leave it
unchanged. `GET /v1/accounts/{account_id}` and every [roster](#roster) contact
carry `"accepts_calls": true` while it is set, and leave the field out otherwise.
Any account may set it, but clients read it only for bots: they show the call
button, as before, only when the server lists `calls`; for a person always, and
for a bot only when `accepts_calls` is true (a broker that does not send the
field reads as false). The [Python bot library](python-bot-library.md#calls)
sets it at start-up: true when the bot has a call handler and the LiveKit SDK,
false otherwise. Server-trusted bots set it with `PUT /v1/bot-api/profile`.

<a id="notification-sounds"></a>
### Notification sounds (schema 35)

A notification knocks with one of the sounds of TaoS's catalog,
[`docs/notification-sounds.json`](notification-sounds.json): wooden-fish (muyu) figures,
each with an `id`, a `for` (`people` or `bot`) and a name in English, Russian and
Ukrainian. Who sent the message picks the sound:

- a **person** knocks by their [circle](#account-circles): `family` for a `member`,
  `friends` for an `outer` account;
- a **bot** knocks with the sound it chose, one of the catalog's `bot` sounds, or `rise`
  when it chose none.

A bot chooses with an optional `notification_sound` in `PUT /v1/accounts/me/profile`
(and in a server-trusted bot's `PUT /v1/bot-api/profile`): a `bot` sound's id, stored in
the column `accounts.notification_sound` (schema **35**, migration
`0035_notification_sound.sql`, empty for every existing account). Omit it to leave it
unchanged; `""` or `null` clears it (back to `rise`). Any other value — a `people`
sound included — is `400` (`unknown notification sound`). Any account may set it, but
the broker uses it only while the account is a bot (`kind` `bot`), as clients do with
`accepts_calls`.

`GET /v1/accounts/{account_id}` and every [roster](#roster) contact carry the sound
the account knocks with now, always: `"notification_sound": "family" | "friends" |
"<bot sound>"`. It is worked out on each read, so a circle the admin changes or a sound
a bot changes reaches the next roster. A client keeps it with the contact and plays
it for that contact's messages; one that does not have it yet plays `rise` for a bot
and `family` for anybody else. In We and in a [group](#groups-schema-33) the author's sound is
played.

Each client ships every sound of the catalog: the Apple apps as `tao-<id>.caf` in the
app and in the iPhone's notification service extension; Android as
`res/raw/tao_<id with "-" as "_">.wav`, the sound of a notification channel per sound
(docs/client.md "Notifications").

`POST /v1/devices` is signed and registers a device for the signed account:

```json
{
  "device_id": "macbook",
  "label": "Bob's MacBook"
}
```

`device_id` is at most 128 bytes and `label` at most 128 characters, neither empty, and an
account has at most 100 active devices; anything else is `400` (December 2026). Devices
registered before keep what they have.

A device that sends no signed request for `TAO_DEVICE_DORMANT_DAYS` (default 7)
and holds no live socket **sleeps**: the broker drops the copies still pending for
it and makes no new ones, so a reinstalled app or a retired phone stops holding its
account's history (a message is kept while any device still has it pending) and
stops costing a copy of every message. Nothing is asked of the client: its next
signed request wakes it, and the broker queues for it, as pending, every message
addressed to its account since it was last seen that is still kept — exactly what
it would have found had it never slept. `GET /v1/server-info` counts sleeping
devices in `stats.dormant_device_count`.

A sleeping device not seen for `TAO_DEVICE_FORGET_DAYS` (default 60, `0` for never) is
**forgotten**, so reinstalled apps and retired phones do not fill the account's device
list: its row, push tokens, device key, deliveries and request nonces go. Only when the
account used another of its devices since: an account nobody has used for so long keeps
all of them, and bots keep theirs. A device ordered to [erase itself](#remote-wipe) and unseen for
as long goes too, once the broker has no push token for it (at most 30 days after the order), and no
system message tells of it; the order stays, so its id is still refused and it is still told to erase
itself if it ever connects. Forgetting is tidying, not a lock: the account's keys do not become due
([Key rotation](#key-rotation)), and a forgotten device that is opened again registers with
`POST /v1/devices` as at every start, under its old id, reads what it missed from the history, and the
account hears `device.added`. If the keys were reissued in the meantime it was left out, like
any device that got no package. To lock a device out, erase or remove it. The account gets
one [system message](#system-messages) `devices.forgotten` for all the devices forgotten at once.

`POST /v1/devices/{device_id}/push-token` is signed by the same device and
registers a push token, replacing whatever token the device registered before
(one per device, whatever its platform). An Apple device registers its APNs token:

```json
{
  "platform": "apns",
  "environment": "development",
  "token": "3f2a…64 hex digits",
  "bundle_id": "org.example.TaoS"
}
```

An Android device registers its Firebase Cloud Messaging registration token:

```json
{
  "platform": "fcm",
  "token": "fcm-registration-token"
}
```

An APNs token (and a VoIP token below) is 64 to 200 hex digits, `400` otherwise: it
becomes part of the APNs request path (December 2026).

`environment` and `bundle_id` are required for `apns` and optional for `fcm`:
FCM has a single environment, so the broker records and answers `production`
whatever is sent, and keeps `bundle_id` (the Android application id) only for the
admin view. Any other `platform` is `400`. Schema/user_version **17**, migration
`0017_fcm_push_tokens.sql`, rebuilds `device_push_tokens` so its `platform` check
admits `fcm`; existing APNs rows are copied unchanged.

An iPhone also registers a separate PushKit VoIP token for incoming calls with
`POST /v1/devices/{device_id}/voip-token` ([Calls](#calls)).

The broker sends FCM pushes only when `TAO_FCM_SERVICE_ACCOUNT_FILE` names a
Google service-account JSON key, whose `project_id` picks the Firebase project; it
then adds `fcm-push` to the `GET /v1/server-info` capabilities. Without it an FCM
token is stored but never used. The broker signs an RS256 JWT assertion
(`iss`/`sub` the key's `client_email`, scope
`https://www.googleapis.com/auth/firebase.messaging`) with the key, trades it at
`https://oauth2.googleapis.com/token` for an access token, reuses that token until
five minutes before it expires, and posts each push to FCM HTTP v1
`https://fcm.googleapis.com/v1/projects/{project_id}/messages:send`.

An FCM push is a **data-only, high-priority** message with no `notification`
block: it wakes the app, which polls its inbox and builds its own notification.
Every `data` value is a string:

| Key | Value |
|---|---|
| `kind` | `message` (or `wipe`, [What a push carries](#what-a-push-carries)) |
| `sender_account_id` | the envelope's `sender_account_id` |
| `message_id` | the envelope's transport `message_id` |
| `chat_id` | `we` for a We copy; absent otherwise |

There is no `preview`: since schema 27 a push carries no text of the message
([What a push carries](#what-a-push-carries)); the app syncs and writes the
notification itself.

```json
{
  "message": {
    "token": "fcm-registration-token",
    "data": {
      "kind": "message",
      "sender_account_id": "base62",
      "message_id": "message-id"
    },
    "android": {
      "priority": "HIGH",
      "ttl": "14400s",
      "collapse_key": "taos-{sender_account_id}"
    }
  }
}
```

An undelivered push expires after four hours (`ttl`) and is replaced by a newer one
from the same sender (`collapse_key`). FCM pushes follow the same eligibility
rules as APNs alerts (see [Messages](#messages)): `push_behavior`, self-sync and
the rate limit per recipient device and sender. A token FCM answers
`UNREGISTERED` for, or rejects with `INVALID_ARGUMENT` naming `message.token`, is
deleted (unless the device has registered a different one meanwhile), so the app
must register a fresh token. Any other failure is only logged and never affects
message acceptance.

<a id="push-tags"></a>
### Push tags and extra pushes (schema 48)

Two optional fields of a push-token registration. Brokers that take them list the capability
**`push-tags`**; an older one ignores them.

```json
{
  "platform": "fcm",
  "token": "fcm-registration-token",
  "push_tag": "Zk3v0bqYp1w",
  "accepts": ["muted", "call"]
}
```

**`push_tag`** is the device's own name for this account. One app install has one push token, and the
same token may be registered by several accounts, on one server or on several: nothing about a token
is unique. A push for a message says who sent it, not whose it is, so a device with more than one
account registers a different tag for each and finds it in every push:

- `push_tag` is 1 to 64 characters of `[A-Za-z0-9_-]`, else `400` `push_tag must be 1 to 64
  characters of [A-Za-z0-9_-]`. The client makes it at random (16 bytes, base64url) and never derives it from the
  account: Apple and Google see it, and learn from it only that two pushes are for the same account.
- It comes back as `push_tag`: beside `kind` in an APNs payload (alert, wipe, system, call alert and the
  VoIP push), and in `data` of an FCM message.
- A collapse id replaces the earlier notification of the same id on the whole device. With a tag it is the
  account's own: `taos-` and the first 40 hex digits of `SHA-256(UTF-8(push_tag + "\n" + id))`, where `id`
  is the collapse id without a tag (`taos-<sender>`, `taos-we`, `taos-grp_…`, `taos-wipe`). A call's
  `taos-call-<call_id>` stays. `thread-id` stays too; a device that shows several accounts sets its
  own when it rewrites the notification.
- `POST /v1/devices/{device_id}/voip-token` takes `push_tag` alike.

**`accepts`** lists the pushes that only a newer app understands; a word the broker does not know is
ignored. Both are for FCM, whose messages the app has to handle itself:

| Word | The broker then also pushes |
|---|---|
| `muted` | a message in a [muted chat](#muted-chats), as a silent wake-up |
| `call` | an incoming [call](#calls) |

Registering a token again without one of the fields clears it: the registration describes the app that made
it. The answer of the route is as before. A removed or signed-out device's token goes with the device, as ever;
the same token under another account is another row and stays.

Schema/user_version **48**, migrations `0048_push_tags.sql` and `0048_voip_push_tags.sql`:
`device_push_tokens.push_tag TEXT`, `device_push_tokens.accepts TEXT NOT NULL DEFAULT ''` (the known words,
separated by spaces) and `device_voip_tokens.push_tag TEXT`.

<a id="key-bundle-v2"></a>
### Key bundle v2 (schema 26)

The v1 `key_bundle_signature` above binds the encryption key to the signing key
only at registration: its canon carries the display name of that moment, which
the profile changes later, and the broker never returns it — so a client that
fetched an account's keys could not check that the encryption key was the
account's; the broker alone vouched for it. Brokers that list the capability
`key-bundle-v2` take and return a second signature whose canon has no display
name and names when it was made:

```text
tao-silence:key-bundle:v2
signing-public-key:{signing_public_key}
encryption-public-key:{encryption_public_key}
issued-at:{issued_at}
```

`issued_at` is in milliseconds. A client registers with both signatures:
`key_bundle_signature` as before, for every broker, and

```json
"key_bundle": {"version": 2, "issued_at": 1790000000000, "signature": "base64url"}
```

for one that knows v2 (an older broker ignores the field). An account registered
before this, or by an older client, adds its bundle once with a signed request
from any active device:

```text
PUT /v1/accounts/me/keys
```

```json
{"key_bundle": {"version": 2, "issued_at": 1790000000000, "signature": "base64url"}}
```

The broker verifies the signature under the account's signing key over the keys
it stores — the keys themselves cannot change here; they change only by
[reissuing them](#key-rotation).
A malformed bundle (not version 2, no positive `issued_at`, no signature) is a
`400`; a signature that does not verify is a `401`, like a bad registration
signature; an `issued_at` older than the stored one is `409 key_bundle_stale`.
The answer is the account's public data with the stored bundle; the call is
idempotent. A registration whose `key_bundle` does not verify is refused the
same way.

Wherever a payload carries an account's `signing_public_key` and
`encryption_public_key` — `GET /v1/accounts/{id}`, roster entries, contact
bundles, `GET /v1/we` members, the server-admin snapshot — it also carries
`key_bundle`: the object above, or `null` for an account that has none yet. A
[contact card](#contact-cards) may carry the bundle the sender holds for the
account, under the same key.

A client that receives keys checks them (`docs/client.md` "Key pinning and the
safety code"): the account id is the hash of the signing key; the bundle, when
present, verifies under that key over those two keys and `issued_at`; and the
keys are the ones it pinned for that account before.

**Safety code.** Two people compare their chat with 60 digits both devices
compute the same way from both accounts' keys: for each account,
`blob = raw signing key || raw encryption key` (64 bytes);
`digest = SHA-512(min(blob_a, blob_b) || max(blob_a, blob_b))`, the two blobs in
byte-wise order; the code is 12 groups of 5 digits, group *i* being
`digest[5i..5i+5]` read as a big-endian integer modulo 100000, zero-padded.
Test vectors for the bundle and the code: `Bot/tests/envelope_vectors.json`
(`key_bundle_v2`, `safety_code`).

<a id="key-rotation"></a>
### Key rotation and device keys (schema 32)

Until schema 32 an account's two keys never changed — its id is the hash of its signing
key — and every device of the account held the same pair. A stolen phone or a
photographed transfer code was the account for good: erasing or removing the device only
asked the broker to stop serving it, and a modified app holding the keys could register
itself again under another device id. Brokers that list the capability `key-rotation`
let an account **reissue its keys**: a new signing key and a new encryption key, signed
by the old signing key and by the new one, delivered to the account's other devices
sealed to each device's own **device key**. A device that is left out — the one erased
or removed, or one nobody recognized — keeps only keys nobody accepts any more: the
broker refuses what it signs, contacts seal to the new encryption key, and it can never
fetch the new keys, which were sealed for the other devices only.

The account id does not change: it stays the hash of the account's **first** signing
key. Nothing else about the account changes either: profile, roster, subscriptions,
history, Saved Messages and files stay, and contacts take the new keys without a notice
(docs/client.md "Key rotation").

**Why the messages are not sealed once per device.** A copy per device would make a new
device (a transfer) unable to read the history the broker keeps for the account, and
every sender would seal and send one copy per recipient device. Device keys carry the
account's keys instead: every message is still sealed once, to the account's current
encryption key, and the account keeps its earlier encryption keys so the history sealed
to them still opens. This is not forward secrecy — whoever holds an old key can read
what was sealed to it, if they obtain the ciphertext; the broker no longer gives it to a
device that was left out. Forward secrecy (a Double Ratchet) is
**deliberately not part of the protocol** (decided in November 2026): it would take
away the account history the broker keeps for a new device and Saved Messages on the server, and
multiply the work for several devices, groups and bots; for a household server the threat it
answers — a stolen key plus a copy of the broker — is met by local-store encryption, remote wipe and
key rotation. Revisit only if the threat model changes (servers run by others, a public release).

**Device keys.** Every device makes its own X25519 key pair when it first starts with a
broker that lists `key-rotation`, and keeps the private half with the account's keys —
but never in a transfer code or link, never in a backup, never sent anywhere. It registers
the public half, certified by the account's current signing key:

```text
PUT /v1/devices/{device_id}/key        (signed by that device)
```

```json
{"device_key": {"public_key": "base64url", "signature": "base64url"}}
```

`POST /v1/devices` takes the same `device_key` field. The signature is the account's
Ed25519 signature over

```text
tao-silence:device-key:v1
account-id:{account_id}
device-id:{device_id}
public-key:{public_key}
```

The broker checks it under the account's current signing key: a key that is not 32
bytes is `400`, a signature that does not verify `401`. Registering again replaces the
key (the call is idempotent; clients send it at every start) — for a device that is not
bound: since schema 44 a device with a [request key](#device-request-keys) sends a
certificate v2 and only that key replaces it. The answer is
`{"device_id": "…", "device_key": {…}}`. `GET /v1/devices` lists each device's
`device_key` (or `null` for one that has not registered one: a build from before), and
the account's own `key_chain` (below) at the top level, so a device that reissues the
keys has everything it needs in one answer.

**The rotation record.** Reissuing the keys writes one record:

```json
{
  "generation": 1,
  "previous_signing_public_key": "base64url",
  "signing_public_key": "base64url",
  "encryption_public_key": "base64url",
  "issued_at": 1793000000000,
  "previous_signature": "base64url",
  "signature": "base64url"
}
```

`generation` counts the account's rotations (1 for the first); `previous_signing_public_key`
is the signing key it replaces; the two new keys follow; `issued_at` is in
milliseconds. Both signatures are Ed25519 over the same canon, `previous_signature` by
the key being replaced and `signature` by the new one (so the new key's holder made the
record too):

```text
tao-silence:key-rotation:v1
account-id:{account_id}
generation:{generation}
previous-signing-public-key:{previous_signing_public_key}
signing-public-key:{signing_public_key}
encryption-public-key:{encryption_public_key}
issued-at:{issued_at}
```

**The key chain.** An account's records, in generation order, are its `key_chain`; an
account that never reissued its keys has `[]`. Wherever a payload carries an account's
`signing_public_key` and `encryption_public_key` — `GET /v1/accounts/{id}`, roster
entries, contact bundles, `GET /v1/we` members, the server-admin snapshot — it also
carries `key_chain` (a broker without `key-rotation` sends none, read as `[]`), and so may
a [contact card](#contact-cards). A chain **holds** for an account id and a pair of keys
when:

1. it is empty and the signing key hashes to the account id (as before); or
2. the first record's `previous_signing_public_key` hashes to the account id; record *i*
   (from 1) has `generation` *i*; each record's `previous_signing_public_key` is the
   `signing_public_key` of the record before it; `issued_at` is positive and grows; both
   signatures of every record verify under the keys the record names; and the last
   record's two keys are the pair.

A signing key of the chain other than the current one is **retired**: the first
account key when the first record was issued, each later key when the record after it
was. A retired key still verifies what was signed with it before it was retired:

- an **envelope** (`docs/client.md` "Message authenticity") verifies under the signer's
  current key, or under a retired key of its chain when its `sent_at` is not later than
  the `issued_at` of the record that retired that key — so history, Saved Messages and
  messages that waited in an outbox across the rotation keep verifying. `sent_at` is the
  signer's word, so since December 2026 a retired key is also bounded in time: the broker
  takes it for 24 hours after the rotation, a client takes it from the inbox for 7 days
  after it learned of the rotation ([Retired keys](#retired-keys));
- a **signed request** does not: from the rotation on, a request signed with a retired
  key is `401 {"error": "key_rotated", "key_generation": N, "key_chain": […]}` (the chain
  since schema 43, [Signed orders](#signed-orders): a device acts on it only when the chain
  proves the rotation) — whatever it asks,
  `POST /v1/devices` and the live handshake included — except the one request that
  fetches the new keys (below). The check comes after the deleted-account `410` and
  before a wipe's `403` — a wiped device is told it was wiped whatever key it signs
  with, and may still acknowledge the wipe.

`key_bundle` stays the current keys' [bundle](#key-bundle-v2), signed by the current
signing key.

**Reissuing the keys.**

```text
POST /v1/accounts/me/keys/rotate       (signed by an active device, with the current key)
```

```json
{
  "rotation": {"generation": 1, "previous_signing_public_key": "…", "signing_public_key": "…",
               "encryption_public_key": "…", "issued_at": 1793000000000,
               "previous_signature": "…", "signature": "…"},
  "key_bundle": {"version": 2, "issued_at": 1793000000000, "signature": "…"},
  "packages": [{"device_id": "anna-macbook", "package": "base64url"}],
  "leave_out": ["anna-old-ipad"]
}
```

The broker checks, in this order: `generation` is the account's count plus one and
`previous_signing_public_key` its current signing key (else `409`
`{"error": "key_rotation_stale"}`: another device reissued the keys first — this one
fetches them instead); both signatures verify and `key_bundle` verifies under the new
signing key over the new keys, with the record's `issued_at` (else `401`); the new
signing key is no account's key, current or retired, and does not hash to an account id
(else `409 {"error": "key_in_use"}`); every package names an active device of the
account, not the signer, that has a device key, and is at most 16 KiB (else `400`);
**every other active device of the account is accounted for** (below; else `400`). Then,
in one transaction: the account's keys become the new ones, with the bundle; the record
joins the chain; the packages are stored, one per device, and every older package of the
account is deleted; `key_rotation_due` (below) is cleared. The live sockets of the
account's other devices close, so they reconnect, are told `key_rotated` and fetch their
package. The answer is the account's public data, with the new `key_chain`.

**No device is left behind by silence** (since December 2026). `leave_out` (optional,
default `[]`, at most 100 ids) names the account's other devices the rotation gives no
package on purpose. Every device of the account other than the signer that is active
and has no wipe order (an erased device or one being erased does not count) must be
either in `packages` or in `leave_out`; otherwise the broker answers `400
{"error": "key_rotation_devices_unlisted", "device_ids": ["…"]}` with the ones missing,
sorted, and changes nothing. An id in `leave_out` the account has no active device under
(gone, erased, never there) is ignored, so a device removed in the meantime does not
fail the rotation; `leave_out` naming the signing device, a device that also has a
package, or the same id twice is `400`. Without this, someone holding the account's keys
could rotate with `packages: []` and every other device of the owner would find no
package and leave the account. Clients list in `leave_out` every other active device
they give no package (no device key, or a key they cannot trust: [Device request
keys](#device-request-keys), [Retired keys](#retired-keys), [Late devices](#late-devices)).

The client seals a **package** for each other active device of its account whose device
key it can check (the certificate verifies under a key of the account's own chain, for
that account id and device id): the account's new keys, sealed to that device key.

```text
plaintext  = UTF-8 JSON {"version": 1, "account_id": "…", "key_generation": N,
              "signing_private_key": "base64url", "encryption_private_key": "base64url",
              "previous_encryption_private_keys": ["base64url", …],
              "packaged_devices": [{"device_id": "…", "package_public_key": "base64url"}, …]}
e, epk     = a new X25519 key pair for this one package
secret     = X25519(e, device_public_key)
key        = HKDF-SHA256(ikm = secret, salt = empty,
                         info = UTF-8("tao-silence:key-package:v1") || epk || device_public_key, length = 32)
nonce      = 12 random bytes
aad        = UTF-8 "tao-silence:key-package:v1\naccount-id:{account_id}\ndevice-id:{device_id}\nkey-generation:{N}"
sealed     = ChaCha20-Poly1305(key, nonce, plaintext, aad)      = ciphertext || 16-byte tag
package    = base64url(JSON {"ephemeral_public_key": base64url(epk), "nonce": base64url(nonce),
                             "ciphertext": base64url(sealed)})
```

`previous_encryption_private_keys` are every encryption key the account had before this
one, oldest first, so the history sealed to them still opens on every device that keeps
the account. `packaged_devices` (optional, since January 2027) names the devices this rotation
gives a package, with the key each was sealed to ([Late devices](#late-devices)); a client from
before ignores it. A device without a device key (a build from before) gets no package and is
left out, by name in `leave_out`.

**Picking up the new keys.**

```text
GET /v1/devices/{device_id}/key-package     (signed by that device, with the current key or a retired one)
```

answers `{"key_generation": N, "package": "base64url", "key_chain": [ … ]}`, or `404`
`{"error": "key_package_not_found"}` when there is none for this device at the
account's current generation — it was left out. The device must be active and not
wiped, as for any other request. The device opens the package with its device key and
takes it only when the plaintext names its account and `key_generation` is the chain's
length; the chain holds for the account; the two private keys give the last record's
two public keys; and the chain contains the signing key the device held. It then
replaces its keys, keeps every earlier encryption key, and sends again what was refused.
A device that was left out leaves the account as an erased one does (docs/client.md
"Key rotation").

**When an account reissues its keys.** A client reissues them (docs/client.md "Key
rotation"):

- right after it orders the wipe of another of its devices;
- when the broker says the keys are due: `"key_rotation_due": true` in the device's
  inbox answer (`GET /v1/inbox/{device_id}`) and in `GET /v1/devices`;
- when the person asks: Settings › Devices › **Reissue Keys…**.

The broker sets **`key_rotation_due`** when a device of the account is ordered to wipe
(by the account or the admin), when the admin removes one and when one
[signs itself out](#sign-out), as long as the account has
another active device to reissue them. While it is set, `POST /v1/devices` for a device
id that is not one of the account's active devices is `409 {"error":
"key_rotation_due"}`, so a removed device cannot come back, under its own id or a new
one, before the keys change. A rotation clears it.

**Registration.** `POST /v1/accounts` with a signing key that is an account's current or
retired key is `409`, like an existing account: a client that sends its registration
again with its new keys finds its account there.

**Transfers.** The transfer payload's `account` (docs "Account Transfer QR") carries,
for an account that reissued its keys, `key_generation` and
`previous_encryption_private_keys` (oldest first) next to the two current private keys;
the importer takes the account id from the payload's `account_id` instead of the hash of
the signing key, and keeps the earlier encryption keys for the history. A payload made
before a rotation and read after it moves keys the broker already refuses: the new
device is told `key_rotated`, finds no package and leaves the account.

**What it does not do.** A contact that has not yet learned the new keys — until its next
roster sync or account lookup — still seals to the old encryption key; the account reads
it (it keeps the key), and the broker does not give it to a device that was left out.
A device that someone registered with the account's keys *before* the rotation (a thief
with the phone or the transfer code) is one of the account's active devices and gets a package
unless it is erased first: Settings › Devices lists every device. And there is no
forward secrecy (above).

Schema 32, migration `0032_key_rotation.sql`: `accounts.key_generation INTEGER NOT NULL
DEFAULT 0` and `accounts.key_rotation_due_at INTEGER`; `devices.device_public_key TEXT`
and `devices.device_key_signature TEXT`; `account_key_rotations (account_id → accounts ON
DELETE CASCADE, generation, previous_signing_public_key, signing_public_key,
encryption_public_key, issued_at, previous_signature, signature, created_at, PRIMARY KEY
(account_id, generation))`; `device_key_packages (account_id, device_id, key_generation,
package, created_at, PRIMARY KEY (account_id, device_id))`, deleted with the device.

**Vectors.** `Bot/tests/envelope_vectors.json` `key_rotation` (a copy is
`Client/tao-core/tests/vectors/`): alice's chain of two rotations with fixed keys, the
canon of its first record, the retired keys with when each was retired; chains that must
not hold (a record signed by one key only, a link that skips a key, generations out of
order, a first record that does not start at the account's key, a last record that is not
the pair offered); envelopes signed by a retired key before and after it was retired; a
device-key certificate and its forgeries; and a package sealed with a fixed ephemeral key
and nonce, to open byte for byte. The bot library, tao-core (Android and Windows), Swift
and the broker run them.

<a id="device-request-keys"></a>
### Device request keys (schema 44)

Until schema 44 every request was signed with the account's key, and `x-tao-device-id` was only a
header: a device that was erased or left out of a rotation, while it still held a key the broker
took, could name a sibling's id, read and acknowledge its inbox, replace its device key with
`PUT /v1/devices/{sibling}/key` and fetch the next package sealed to the replacement. Brokers that list the capabilities **`device-keys-v2`** and
**`request-v3`** give every device a key of its own to sign with.

**Two keys per device.** Besides the X25519 device key of [key rotation](#key-rotation) — called the
**package key** from here on, since packages are sealed to it — every device makes an Ed25519
**request key** when it first starts with a broker that lists `device-keys-v2`. Both private halves
stay on the device, with the account's keys: never in a transfer code or link, never in a backup,
erased with the account. Both public halves are published together in a **device certificate v2**,
signed by the account and by the request key itself:

```text
tao-silence:device-key:v2
account-id:{account_id}
device-id:{device_id}
request-public-key:{request_public_key}
package-public-key:{package_public_key}
key-generation:{key_generation}
issued-at:{issued_at}
```

```json
"device_key": {"version": 2, "request_public_key": "base64url", "package_public_key": "base64url",
               "key_generation": 3, "issued_at": 1795000000000,
               "signature": "base64url", "request_signature": "base64url"}
```

- `signature` is the account's Ed25519 signature over the canon, by the signing key of generation
  `key_generation` — the generation is named, so nobody has to try the keys of the chain;
- `request_signature` is the request key's signature over the same canon: the device holds the key,
  and agrees;
- `issued_at` is in milliseconds, positive; both keys are 32 bytes, base64url.

The broker takes a certificate v2 for `(account_id, device_id)` only when the two keys are 32 bytes,
`issued_at` is positive, `key_generation` is the account's current generation (else
`401 {"error": "key_rotated", "key_generation": N, "key_chain": […]}`: the certifying key is retired), `signature`
verifies under the account's current signing key and `request_signature` under the request key (else
`401`). Wherever the broker gives a certificate v2 out (`GET /v1/devices`, the Server Admin
snapshot) it adds `"public_key"` with the package key, so a reader from before (it knows only the v1
`{"public_key", "signature"}`) still decodes it — and, since the v1 canon does not verify, leaves that
device out of its rotations. A v1 certificate (`{"public_key", "signature"}`, the canon of
[key rotation](#key-rotation)) is still taken from a device that has no request key.

**Bound devices.** A device is **bound** once the broker holds a certificate v2 for it, and stays
bound: from then on the broker takes nothing signed with the account's key in that device's name,
and only the device's own request key changes its certificate. A device gets bound:

- by `POST /v1/devices` for an id the account does not have, with a certificate v2 (the new device of
  a transfer, a bot's first start, an account's first device) — signed with the account's key, since
  the device is not there yet;
- by its **claim**: `PUT /v1/devices/{device_id}/key` with a certificate v2, signed with the account's
  key, for a device that is not bound yet. An updated client claims its id at its first start (below).
  The first claim wins.

**Signing requests.** A bound device signs every request with its request key under
[canon v3](#request-canon-v3) (`signer:device`). The account's key (`signer:account`, or any v1 or v2
canon, which are always the account's) signs only `POST /v1/devices` for a new id, and — for now —
any request of a device that is not bound (clients from before; decided on
7 December 2026: the broker keeps taking v1 and v2 until every client binds). The broker checks a
signed request in this order (the existing steps as before):

1. the nonce, the clock and the account: `410` for a deleted account, as before; the device active
   (but `POST /v1/devices`); for v3, the host ([canon v3](#request-canon-v3)): `401 wrong_host`;
2. `signer:device`: the device must be bound — else `401 {"error": "device_key_unknown"}` — and the
   signature must verify under its request key — else `401 invalid signature`;
3. `signer:account` (and v1, v2): the signature under the account's current key, or a retired one —
   `401 key_rotated` but for the package fetch, as before; when the named device **is bound**,
   `401 {"error": "device_key_required"}` on every route (but `POST /v1/devices`, below). This is
   what stops a device from signing in a sibling's name: once the sibling bound its key, the
   account's key signs nothing for it;
4. a wiped device: `403 device_wiped`, but the acknowledgement of its wipe, which a bound device
   signs with its request key; a device that [signed out](#sign-out): `403 device_signed_out`, but the
   same sign-out again, checked under the request key it had;
5. **a stale certificate**: a bound device whose certificate's `key_generation` is below the
   account's current generation is `401 {"error": "key_rotated", "key_generation": N, "key_chain": […]}` on every
   request but `GET /v1/devices/{its id}/key-package` and `PUT /v1/devices/{its id}/key`. For a bound
   device "it has not taken the new keys yet" is read from its certificate, not from the key that
   signed;
6. the freeze and the nonce's first use, as before.

**The routes.**

| Route | Signed by | |
|---|---|---|
| `POST /v1/devices` | the account, for a new id | `device_key` may be a certificate v2 (it binds the device) or v1. For an id the account already has: `409 {"error": "device_key_bound"}` when that device is bound and the request is the account's with a certificate whose request key is not the bound one (or none); otherwise `409` "device already exists", as before — a bound device that registers again (its request key, or the account with its own certificate) gets this, so clients go on treating it as done. `409 key_rotation_due` as before. |
| `PUT /v1/devices/{device_id}/key` | the device itself | Replaces the certificate: a bound device recertifies after a rotation or changes its keys, signing with its **current** request key (`signer:device`) while the new certificate carries its own `request_signature`. A certificate v1 for a bound device is `400`. The account's key only claims a device that is not bound (above). Another device's id: `403`. |
| `GET /v1/devices/{device_id}/key-package` | the device itself | For a bound device only its request key fetches the package (the account's key is `device_key_required`); the package is sealed to the certificate's package key, and its format does not change. |
| `POST /v1/accounts/me/keys/rotate` | the rotating device | The body gains `device_key`: the rotating device's certificate v2 under the **new** keys (`key_generation` the record's, `signature` by the new signing key, its request key unchanged), stored with the rotation. Required when the rotating device is bound (`400` without it); a device that is not bound may send one, which binds it. A package for a device with a certificate v2 needs that certificate at the current (pre-rotation) generation (`400` otherwise), or the broker still holding the package of that generation for it ([Late devices](#late-devices)); devices with a v1 certificate still get packages (the transition). |
| `GET /v1/devices` | any device | `device_key` is the certificate as stored: v2 (with `public_key`, above), v1, or `null`. `key_package_waiting`: [Late devices](#late-devices). |
| the live socket, live tickets | any device | Canon v3 like any request. The `?ticket=` form is unsigned and does not change. |

**Rotation and recertifying.** A device that reissues the keys seals a package only to devices whose
certificate v2 verifies under the account's **current** signing key, at the current generation, for
the account id and that device id — or, during the transition, whose v1 certificate verifies under a
key of the chain as before — and, as [Late devices](#late-devices) says, to those that have not taken
the last keys yet; it leaves every other one out by name. Its own certificate under the
new keys goes in the same request. A device told `401 key_rotated` fetches its package (signed with
its request key), checks and installs it as before, and then sends `PUT /v1/devices/{its id}/key` with
a certificate under the new generation, signed with its request key. The request key does not change
in a rotation; only the account's signature over it does.

**Transfers.** Nothing device-specific travels: the new device makes its own package key and request
key, joins with `POST /v1/devices` signed with the account's key from the payload and a certificate
v2, and signs everything else with its request key. The payload's `device_id` is not used: the new
device picks its own id.

**Clients** (docs/client.md "Device request keys"): sign with canon v3 when the broker lists
`request-v3`, as `signer:device` once bound; claim their id at start; recertify after a rotation; and
a device whose id another installation bound first (`409 device_key_bound`, or `401
device_key_required` that its own request key cannot answer) stops and asks the person.

**What it closes.** Signing in a sibling's name: its request key is not there (step 3, once the
sibling bound). Replacing a sibling's key: `PUT …/key` takes only that device's own request key. Taking
a sibling's package: only the sibling's request key fetches it, and it is sealed to the sibling's
package key. Joining under a new id: `409 key_rotation_due` until the keys are reissued, and after that
the account key it holds is retired. What remains: whoever holds the account's keys and has not been
cut off by a rotation can join as a new device — visible (`device.added` in the server's messages, the
device list) and undone by erasing it and reissuing the keys — and, until a device binds, can claim its
id first (accepted for the transition); the keys in a v1 transfer QR are a separate task.

Schema 44, migration `0044_device_request_keys.sql`: `devices.request_public_key TEXT`,
`devices.device_key_version INTEGER`, `devices.device_key_generation INTEGER`,
`devices.device_key_issued_at INTEGER`, `devices.request_signature TEXT` (all `NULL` for a device with
a v1 certificate or none); `device_public_key` holds the package key and `device_key_signature` the
account's signature, for both versions. A device is bound when `request_public_key` is set.

**Vectors.** `Bot/tests/envelope_vectors.json` `device_key_v2` (a copy is in
`Client/tao-core/tests/vectors/`, made by `Bot/tests/make_device_key_v2_vectors.py`): two
certificates alice made at generation 0 and ten that must not be taken (another device id, another
account's id, mallory's signature, no or a foreign `request_signature`, a request or package key
swapped after signing, the generation changed after signing or not the account's, v1 fields). The
broker, the bot library, tao-core and Swift run them.

<a id="late-devices"></a>
### Late devices

Since January 2027. A device that is offline while the account's keys are reissued twice — two devices
erased one after the other — has a certificate from before the first rotation when the second one
happens. Under "Retired keys" that certificate says nothing, so the second rotation left the device
out, and deleted the package it had not taken yet: a device its owner uses every day lost the account.
Now it gets a package again when both of these hold.

- **The reissuing device knows the package key from the last rotation itself.** The rotation that made
  the current keys wrote down whom it gave a package: pairs of a device id and the package public key
  (a v1 certificate's `public_key`). The device that rotated keeps the list with its private keys, and
  every package carries it inside its plaintext as `packaged_devices` (the first 40, so a package stays
  under 16 KiB), so each device that took the keys has it too. A package is believed only when it holds
  the private keys of the chain's last record, so the list comes from whoever made that record. It
  belongs to that one generation: taking or making the next keys replaces it, and a device left out of a
  rotation is not in it. It never goes into a transfer payload. The listed device must have the **same id
  and the same package key** as in the list; its certificate's signature is not asked for.
- **The broker still holds that package for it**: the device's entry in `GET /v1/devices` says
  `"key_package_waiting": true` (absent otherwise) — the last rotation stored a package for this active
  device and its certificate is not of the current generation. Only then does the broker take a package
  for a bound device with a stale certificate; without one it stays `400`.

A retired key alone still certifies nothing: a certificate someone signs with it, for a new id or for a
known id with another package key, is in no list. The broker alone decides nothing either: it can hide
the flag, and the device is left out as before, but it cannot put a key of its own in.

The late device takes the newest package: it is allowed any later generation, the chain proves every
step, and `previous_encryption_private_keys` holds the keys it skipped, so what was sealed to them opens.

**With versions from before.** An older client ignores both fields and leaves late devices out; the
keys it makes come with no list, so the rotation after it leaves out whoever had not taken them. An
older broker sends no `key_package_waiting`, and a newer client then leaves the device out instead of
getting a `400`. A device that joined by a transfer has no list until the next rotation.

<a id="retired-keys"></a>
### Retired keys (December 2026)

A retired key verifies what it signed **before** it was retired, and "before" was read from the
signed `sent_at` / `issued_at` alone — times the signer picks. Whoever kept a retired key (a thief,
with the broker or not) could sign "in the past" anything: a message, a group revision with the
admin's old key, a leave statement; and a client replaced a chain it held with any chain at least as
long, a fork after the key it had pinned included. Since
then a retired key is bounded in time as well, and only the **current** key makes what a device
applies as the latest state. There is no capability and no switch: the broker's rule ships with the
broker, the clients' with the clients.

**The broker: 24 hours.** An envelope a route takes (`/v1/messages`, `/v1/saved-messages`,
`/v1/delegated-messages`, `/v1/we/messages`, `/v1/groups/{id}/messages`, a call's invite, a bot's
banner, admin sends) verifies under a retired key only when its `sent_at` is not later than the
`issued_at` of the record that retired the key, as before, **and** the broker stored that record
less than **24 hours** ago by its own clock (`account_key_rotations.created_at`, not the record's
`issued_at`). Later it is `401 {"error": "invalid signature"}`, like any signature that does not hold.
Requests are not touched: a request signed with a retired key is `401 key_rotated` from the rotation
on, as before.

**Sending again under the new key.** A client that took new keys (a package, or its own rotation)
signs again, with the current key, every envelope of its outbox that its retired key signed: the
same envelope — the same `message_id`, header and ciphertext — with a new `envelope_signature` over
the same canon (the sealing does not involve the sender's keys, so nothing is sealed again). The
broker treats it as a retry: when an envelope with that `message_id` is stored and the two differ in
`envelope_signature` alone (and the deletion keys, as before), it answers as it did the first time,
with the stored `server_sequence`, and keeps the envelope it stored; when none is stored it takes the
new one. So the 24 hours are only for clients from before.

**Clients: 7 days, and history.** A client checks an envelope under a retired key K, retired by
record R of the signer's chain, only when `sent_at ≤ R.issued_at` and:

| Where the envelope comes from | Also needed |
|---|---|
| the inbox, the live socket, a push, a call's invite | the device learned of R less than **7 days** ago |
| a history page, `history/around`, Saved Messages, a report, a bot's banner | nothing more: a stored envelope is taken by its `sent_at`. When the device already holds a message with that `message_id`, it keeps its own and ignores the one offered |

"Learned of R" is a mark the device keeps per record of every chain it holds — a contact's, a group
or We member's, its own — set the first time a chain with that record reaches it and never moved
(`learned_at`, docs/client.md "Retired keys"). A record without a mark (the update itself, a store
lost) gets it now. Past 7 days an envelope from the inbox under a retired key is failed — acknowledged
and dropped. An honest broker refuses such envelopes after 24 hours, so a genuine one does not end up
there: a device that was offline learns of the rotation and reads its inbox at the same moment. A new
device, or one that pages back into older history, takes old envelopes by their `sent_at`; the
remaining risk — a thief with a retired key and the broker writing a forged old message into the
history of a device that never held it — is accepted.

**The latest state comes from the current key.** What a device applies as the latest is checked
under the signer's **current** key (the last key of a chain that holds), never a retired one:

- **groups and We**: the revision a client applies as the latest one — `GET /v1/groups`, `GET
  /v1/groups/{id}`, `GET /v1/we`, a `PUT` answer — is signed by the current key of its admin (a
  hand-over: of the previous admin). The earlier revisions of a chain (`…/revisions`) are bound to it
  by their `previous` hashes, and their signatures by older keys of the chain count as history, by
  their `issued_at`. A latest revision signed by a retired key is taken only when the device has
  applied that very revision already (the decision `same`); otherwise it is `invalid` and not
  applied. So **the admin's client signs every group and We again** after its own keys change — after
  it reissues them or takes a package, and at its start when a group or We it administers still has a
  latest revision under one of its retired keys: the next revision with the same title, archive, bot
  and members (less those who left against the latest revision and deleted accounts, as for a
  hand-over), signed by the new key, sent as any revision, with no question asked — nothing changes
  for anybody. The broker takes revisions only under the admin's current key, as before;
- **leave statements**: a statement a device has not applied yet is taken only under the leaver's
  current key; one it applied stays;
- **device certificates**: a rotating client seals a package only to a device whose certificate
  verifies under the account's **current** signing key — a certificate v2 at the current generation
  ([Device request keys](#device-request-keys)), and since now also a v1 certificate (older
  clients: they certify their key again at every start and after taking a package). A device that did
  not recertify before the next rotation gets a package only as a [late device](#late-devices);
  otherwise it is left out and goes the way of a left-out device.

**A chain is replaced only by its continuation.** A device holding a chain of n records for an account
takes another chain for it only when its first n records are the held ones, field for field, and it
is longer: `chain_extends(held, offered)` of [Signed orders](#signed-orders), the one function
`key_rotated` and the packages use. The same chain, or a shorter one that the held chain extends (a
stale answer), changes nothing. Any other chain that holds — the same length with other records, or a
fork earlier — is **two chains for one account**: the device keeps the one it holds, sets the
offered one aside and treats it as a changed key — the blocking "{name}'s security key has changed"
notice of docs/client.md "Key pinning and the safety code", for the own account an Activity line. In
tao-core this is `chain_replacement(held, offered)` → `keep`, `replace` or `conflict`.

**Vectors.** `Bot/tests/envelope_vectors.json` `retired_keys` (copies in
`Client/tao-core/tests/vectors/` and `TaoEnvelopeVectors` in TaoCore.swift), written by
`Bot/tests/make_retired_key_vectors.py`: the envelopes of `key_rotation` under alice's chain with
marks and clocks — the window open, at its last millisecond, closed, history past the window, a mark
missing, the second retired key judged by the second record — and their verdicts (`current`,
`retired`, `retired_window_closed`, `invalid`); and `chain_replacement` cases (nothing held, the same
chain, a longer one, a shorter one, forks at the last record and at the first). `Bot/tests/
group_vectors.json` gains decisions (a new latest revision under the rotated admin's old key is
`invalid`, the same one already applied `same`, the admin's revision signed again under the new key
`apply`, a hand-over under the old key `other_group_admin`) and `current` for each leave statement.
The bot library, tao-core (Android and Windows) and Swift run them; the broker's window and retry are
`Server/src/http_retired_keys_tests.rs`.

<a id="video-avatars"></a>
### Video avatars (schema 19)

An account may have a **video avatar** next to its image `avatar`: a short, silent,
looping MP4. The image `avatar` stays: it is the video's still frame, what older
clients, notifications and small avatar views show, so a client sets the image first
and the video second. The video is public profile data, like the image.

`PUT /v1/accounts/me/avatar-video` is signed by an active device:

```json
{"mime_type": "video/mp4", "data": "base64url"}
```

The broker accepts exactly `video/mp4`, 1 byte to **4 MiB** after base64 decoding,
whose bytes 4..8 are the ISO BMFF `ftyp` box type; anything else is `400`. It stores
the bytes with their SHA-256 and returns the account's public data (as
`GET /v1/accounts/{account_id}`). `DELETE /v1/accounts/me/avatar-video` removes the
video and returns the same; it is idempotent. A profile `PUT` whose `avatar` differs
from the stored one — another image (any of `kind`, `filename`, `mime_type`, `data`
changed) or `null` clearing one — also removes the video: a new still means a new
avatar, so a client that wants a video avatar sends the still first, then the video.
Re-sending the stored still, or omitting `avatar`, keeps the video.

Bytes never travel inside account JSON. Wherever the broker returns an `avatar` —
`GET /v1/accounts/{account_id}`, both profile `PUT`s, roster contacts, contact
bundles — an account with a video avatar also has:

```json
"avatar_video": {"mime_type": "video/mp4", "sha256": "64-lowercase-hex", "size_bytes": 812345}
```

and the field is absent otherwise. `GET /v1/accounts/{account_id}/avatar-video` is
public and returns the bytes with `Content-Type: video/mp4`, `ETag: "<sha256>"`,
`Cache-Control: public, max-age=300`, `X-Content-Type-Options: nosniff` and the image
avatar's `Content-Security-Policy: sandbox; default-src 'none'`, and `304` with no
body (the same `ETag`) for an `If-None-Match` that names that ETag, weakly or not, or
is `*`; `404` when there is none. Clients download the whole
file, check its SHA-256 against `avatar_video.sha256`, cache it by that digest, and
fetch again only when the digest changes. Brokers with this feature add
`avatar-video` to the `GET /v1/server-info` capabilities. Migration
`0019_avatar_videos.sql` adds the table `account_avatar_videos (account_id PRIMARY
KEY → accounts ON DELETE CASCADE, mime_type, data BLOB, sha256, size_bytes,
updated_at ms)`; schema/user_version **19**.

What clients make (the broker checks only the type, the size and `ftyp`): H.264 in
MP4, square, 480×480 to 720×720, at most **10 seconds**, **no audio track**, a few
hundred kbit/s, so that it usually stays under 1–2 MiB. The still `avatar` is the
first frame, as the usual 512 px JPEG.

Clients play a video avatar muted and looped where the avatar is **large** — a
contact's info screen, one's own profile in Settings and the profile editor — and
show the still everywhere else (chat lists, chat headers, pickers, notifications),
so a list of chats does not play a dozen videos.

The IAM payload (below) may carry the same `avatar_video` object as a hint that the
contact's profile has a video now; the receiver fetches it from the broker by
account id. Older clients ignore the field and keep the still.

<a id="deleting-an-account"></a>
### Deleting an account (schema 20)

`DELETE /v1/accounts/me` is signed by an active device and deletes the signed
account; the [server admin](#server-admin) deletes any other account the same way.
The answer is `{"account_id": "...", "deleted": true}`.

Deleting takes everything the server keeps for the account: its profile, image and
video avatar, its devices and their push tokens, its subscriptions, its roster and its
entry in every other roster, its delegations, every stored envelope it sent or that
is addressed to it (with their deliveries), the encrypted files it uploaded and the
ones addressed to it (rows and blobs), the Mini Apps it published and its own
instances, its contact bundles, pins, banners and thread summaries, its file vault
setting and its place in We, its [block list](#blocking) and the
[wipes](#remote-wipe) of its devices. Every live socket of the account closes. What other
accounts keep about it on their own devices is theirs: the copies of messages they
sent it stay in their history. [Reports](#reports) it filed or that name it stay: they
are the server's moderation record.

The account stays deleted. Schema **20** keeps its id in
`deleted_accounts (account_id PRIMARY KEY, deleted_at)` (Unix ms, no foreign key),
so the same keys cannot register again and anything they sign is refused:

- `POST /v1/accounts` with the signing key of a deleted account answers `410`
  `{"error": "account deleted"}`.
- Every signed request (and live socket handshake) of a deleted account answers
  `410` `{"error": "account deleted"}`, whatever its device.
- Both carry the deletion's signed `statement` and its `signer` once there is one
  ([Signed orders](#signed-orders)); `DELETE /v1/accounts/me` takes the statement as
  `{"statement": {…}}`.

`410` only ever means **the account that signed the request** (or is registering)
was deleted; another account that is gone is still `404` `account not found`. A
client that gets `410` for its own account with a statement that verifies removes the
account from the device, as after deleting it there, and starts over (docs/client.md
"Deleting the account"); without one it stops the account and asks the person
([Signed orders](#signed-orders)).
New keys make a new account as usual.

The accounts the configuration names cannot be deleted, by themselves or by the
admin: the server admin (`TAO_ADMIN_ACCOUNT_ID`) and the file vault
(`TAO_FILE_VAULT_ACCOUNT_ID`) answer `400`
`"this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and cannot be deleted"`
(or `... the file vault (TAO_FILE_VAULT_ACCOUNT_ID) ...`). A server-trusted bot has
no device of its own to sign with; only the admin deletes it.

<a id="invites"></a>
### Invites (schema 25)

A broker registers a new account only by an invitation from the
[server admin](#server-admin), or for a request with the operator's
`x-tao-admin-token`; there is no open registration. `GET /v1/server-info` says so with
`"registration": "invite"`, and brokers with invitations list the capability `invites`.
A client asks for a code when it reads `invite` (docs/client.md). Brokers from before
schema 37 could also answer `"registration": "open"`: there a code is optional, and
a client may still pass one it got from a link. The variable that chose between the two,
`TAO_REGISTRATION`, is read only to say in the log that any value but `invite` is ignored.

`TAO_INSTALL_URL` (optional; unset or empty means none) is where people get the apps,
for instance a download page. When it is set, `GET /v1/server-info` and the invitation
lookup below carry it as `"install_url"`; when it is not, both leave the field out. The
broker passes it on as configured and never fetches it. `TAO_INSTALL_URL_IOS` (optional, the
same rules) is where iPhones and iPads get the app — an App Store or public TestFlight link —
and the lookup carries it as `"install_url_ios"`. Builds the broker serves itself come from
`TAO_DOWNLOADS_DIR` ([Downloads](#downloads)). Every one of these is the operator's setting:
nothing in the broker, its pages or the clients names a default.

An invitation is a row of `invites` that the admin creates
([Invites and circles](#server-admin-invites-and-circles)). Its `code` is 20
characters of base62 (`0-9A-Za-z`, about 119 random bits), case-sensitive; it carries
a `circle`, an expiry, a number of uses (`max_uses`, 1 to 50) and may be revoked.

**`POST /v1/accounts` checks in this order**, and stops at the first answer:

1. The body and the key-bundle signature, as always: `400`, `401`.
2. Keys of a [deleted account](#deleting-an-account): `410` `{"error": "account deleted"}`.
3. Keys of an existing account: `409` `{"error": "account already exists"}`, whether
   or not the request carries an `invite_code`; a code sent with
   an existing account is not used. The native clients send `POST /v1/accounts`
   again on every sync and read `409` as "registered": invitations must not change
   that, so existence and deletion always come before any invitation rule.
4. An `x-tao-admin-token` header that is not the operator's token: `401`
   `{"error": "invalid admin token"}` (`503` `{"error": "admin API disabled"}` when
   `TAO_ADMIN_TOKEN` is unset). The right token waives the invitation requirement.
5. An `invite_code` (a non-empty string after trimming; `""` and `null` count as
   absent): unknown, expired, revoked or used up is `403`
   `{"error": "invite_invalid"}` (also with the operator's
   token). A valid code is used up atomically with the new account: in one transaction
   the broker counts the use (only while the invitation is unrevoked, unexpired and
   has a use left, so two registrations racing for the last use cannot both get it),
   records it in `invite_uses`, gives the account the invitation's circle and makes it
   the contact of the invitation's [creator](#the-invitations-creator-schema-47).
6. No `invite_code` in `invite` mode, without the operator's token: `403`
   `{"error": "invite_required"}`.

Otherwise the account is created as before and the answer is unchanged
(`{"account_id": "..."}`). An account registered without an invitation is a
`member`. `invite_required` and `invite_invalid` are fixed machine-readable strings,
for clients to show as "this server needs an invitation" and "this invitation does
not work (expired, used or revoked)".

**Looking up an invitation.** `GET /v1/invites/{code}` is public (no signature) and
tells a landing page or a client whether a code is good before it registers:

```json
{"valid": true, "server_name": "chat.example.org", "server": "https://chat.example.org",
 "expires_at": 1793167666670, "install_url": "https://example.org/taos/download",
 "token": "taos1:…", "install_url_ios": "https://apps.example.org/taos",
 "downloads": [{"platform": "mac", "file": "TaoS.app.zip", "version": "1.4", "build": "212",
                "size": 104857600, "sha256": "…", "published_at": "2026-12-07T10:00:00Z",
                "url": "/invite/7Gx2kQ9mPz4LwT1vRb8N/download/mac"}]}
```

`valid` is `false` (with `expires_at: null`) for a code that is unknown, malformed,
expired, revoked or used up; the answer is `200` either way and never says which —
with one exception: an invitation that is used up but neither expired nor revoked
still lists `downloads` ([Downloads](#downloads)), so whoever joined with it can
install TaoS on another device.
It does not reveal the label, the circle, the creator or the uses. `server` is the broker's
[public address](#the-brokers-public-address) and `server_name` its host name; both are
left out when the broker has no public address; `token` is the invitation's sealed
token, only while `valid` and with a public address; `install_url` is
`TAO_INSTALL_URL` and `install_url_ios` is `TAO_INSTALL_URL_IOS`, each only when it is set,
whatever `valid` says. The broker answers at most
60 lookups a minute in all and `429` `{"error": "too many invite lookups"}` beyond
that; the code's length, not the limit, is what keeps codes from being guessed.
Answers carry `Cache-Control: no-store`.

**Links.** Every invitation has two links, built from the broker's
[public address](#the-brokers-public-address) `public_url`; a broker without one has
neither (`null`), and the admin hands out the code until the address is set:

- `link`: `taos://invite?server=<url>&code=<code>`, the URL percent-encoded as a query
  value, e.g. `taos://invite?server=https%3A%2F%2Fchat.example.org&code=7Gx2kQ9mPz4LwT1vRb8N`.
  A client that opens it sets its server to `server` and registers with `code`
  (docs/client.md). It is what a [Baukode](#baukode) of an invitation carries.
- `https_link`: `<public_url>/invite/<code>`. `GET /invite/{code}` serves the
  broker's landing page (`Server/web/invite.html`, embedded in the broker like the
  other pages) for any code, valid or not: it looks the code up with
  `GET /v1/invites/{code}` and offers to open `taos://invite?server=…&code=…` in the
  app (the server is the lookup's `server`, or the page's own `location.origin` when the
  lookup has none; there is no built-in address), the whole `https_link` to type by
  hand on another device (clients no longer take a server and a code separately,
  docs/client.md "The server's address"), install buttons ([Downloads](#downloads)), and
  the browser client (`/app?invite=<code>`). On a computer it also carries the invitation to
  a phone: with TaoS there, by a Baukode of the same `taos://invite` link, scanned in the app;
  for a phone without TaoS a button turns it into a QR code of the page's own address, which
  the phone's ordinary camera opens. One of the two is shown at a time. The install buttons come from the lookup
  only: the build of the visitor's platform first (`downloads`; iPhone and iPad:
  `install_url_ios`), the other platforms below with their version and SHA-256, and a
  **Download TaoS** button to `install_url` for anything the broker does not serve itself;
  with none of them it says to ask whoever sent the invitation where to get the app. For a
  used-up invitation that still lists `downloads` it says the invitation was used and
  offers the builds. It is served with `Cache-Control: no-store`, `Referrer-Policy:
  no-referrer` (the code is in its URL), `X-Frame-Options: DENY` and a
  Content-Security-Policy that runs only its own inline script (by its SHA-256) and fetches
  only from its own origin. Universal links and app links (`/.well-known/*`) are
  not part of this version.

Account transfer ([Account Transfer QR](#account-transfer-qr), [v2](#account-transfer-v2-schema-46)) needs no
invitation: it moves an existing account, which `POST /v1/accounts` answers `409`.
Automated accounts the operator runs register with the operator's
`x-tao-admin-token`, or with an invitation like anyone: the
[Python bot library](python-bot-library.md) takes either (`TAO_ADMIN_TOKEN` /
`TAO_INVITE_CODE`). Server-trusted bots (`POST /v1/bot-api/bots`) are created with
the operator's token anyway and need nothing new.

Schema/user_version **25**, migration `0025_invites_and_circles.sql`, adds three new
tables and changes nothing that exists (every existing account is a `member`); all
times are Unix ms:

- `invites (code PRIMARY KEY, label, circle CHECK IN ('member','outer'), created_at,
  expires_at, max_uses DEFAULT 1, use_count DEFAULT 0, revoked_at)`;
- `invite_uses (code → invites ON DELETE CASCADE, account_id → accounts ON DELETE
  CASCADE, used_at, PRIMARY KEY (code, account_id))`;
- `account_circles (account_id PRIMARY KEY → accounts ON DELETE CASCADE, circle CHECK
  IN ('member','outer'), set_at)`: [circles](#account-circles), no row meaning `member`.

<a id="the-invitations-creator-schema-47"></a>
### The invitation's creator (schema 47)

An invitation remembers who made it,
`created_by`: the admin account whose signed request (or Server Admin command) created
it, or — for one made with the operator's token — the
[server admin](#server-admin) `TAO_ADMIN_ACCOUNT_ID` when that names an account, and
nobody otherwise. When an account registers with an invitation that has a creator, the
broker makes the two each other's contacts **in the registration's own transaction**,
exactly as [default contacts](#server-admin-default-contacts) are made: an accepted
subscription between them and a roster entry on each side (no `display_name` override,
`kind` `person`, or `bot` for a contact that is one). Both rosters list the other at once;
neither has a request to answer; either may write first. Nothing is made, and the
registration still succeeds, for an invitation without a creator (every invitation from
before schema 47), a creator whose account is gone (deleting it leaves the invitation
with `created_by: null`) or [frozen](#frozen-accounts), or when either account
[blocks](#blocking) the other. The creator's roster gets no entry when the creator had
removed that very account id before (a tombstone); the subscription stands anyway. It is
never [We](#we): the newcomer joins We only if the admin adds them.

The newcomer's client pulls the roster right after registering (docs/client.md "Startup
Sequence") and finds the creator there. The creator's devices learn of the new contact as
of any accepted subscription — their next roster pull, or the newcomer's first message,
which needs no request. When the creator is the server admin, the
[`account.joined`](#system-messages) message wakes the admin's devices and says
`"contact_added": true`, on which a client may pull its roster.

Schema/user_version **47**, migration `0047_invite_creators.sql`, adds `invites.created_by
→ accounts ON DELETE SET NULL` (`NULL` for every existing invitation).

<a id="downloads"></a>
### Downloads

A broker may serve the app's builds itself, to anyone holding an invitation that can still
be installed with: `TAO_DOWNLOADS_DIR` (optional; unset or empty means none) names a
directory the broker only reads. It holds one folder per platform — `mac`, `windows`,
`android`, any of them may be missing — each with one build and an `info.json` that
describes it:

```text
<TAO_DOWNLOADS_DIR>/<platform>/info.json
<TAO_DOWNLOADS_DIR>/<platform>/<file>
```

```json
{"file": "TaoS.app.zip", "version": "1.4", "build": "212", "revision": "abc1234",
 "published_at": "2026-12-07T10:00:00Z", "size": 104857600, "sha256": "<64 hex digits>"}
```

| Field | | |
| --- | --- | --- |
| `file` | required | The build's file name in that folder: letters, digits, `.`, `_`, `-`, `+`, not starting with a dot, at most 128 characters. |
| `version` | required | Shown on the page; letters, digits, `.`, `_`, `-`, `+`, `:`, at most 64 characters. |
| `build`, `published_at` | optional | Shown when present (the same characters). |
| `sha256` | optional | 64 hex digits; shown for people to check the file. The broker does not check the file against it. |
| anything else | ignored | `size` included: the size is the file's on disk. |

A platform whose `info.json` is missing, unreadable, bigger than 64 KiB or wrong, or whose
file is missing, is simply not offered. Neither `info.json` nor the file may be a symbolic
link. An operator, or a release script, writes the file first and then `info.json`.

- **Listing.** `GET /v1/invites/{code}` carries `downloads` — one entry per platform
  there is a build for, in the order `mac`, `windows`, `android`, with `platform`,
  `file`, `version`, `build`, `size`, `sha256`, `published_at` (each optional one left out
  when absent) and `url`, the broker's own path that serves it — while the invitation is
  valid, or used up but neither expired nor revoked. Otherwise, or without builds, the
  field is left out.
- **The file.** `GET /invite/{code}/download/{platform}` (unsigned) streams the build under
  the same condition. `platform` is `mac`, `windows` or `android` exactly; the file is the
  one `info.json` names, inside that platform's folder, never anything else. Anything
  else — an unknown, expired or revoked invitation, an unknown platform, no build, no
  directory — is `404` `{"error": "not found"}`, the same for all, telling nothing the
  lookup does not. The answer is the whole file (`200`) or one range of it (`206`,
  `Range: bytes=…`, so a broken download resumes), with `Content-Type` by the file's
  extension (`application/zip`, `application/vnd.android.package-archive`, else
  `application/octet-stream`), `Content-Disposition: attachment; filename="<file>"`,
  `Cache-Control: no-store`, `Referrer-Policy: no-referrer`, `X-Content-Type-Options:
  nosniff` and `Content-Security-Policy: sandbox; default-src 'none'`. The broker answers
  at most 30 of these a minute in all, apart from the lookups' 60, and `429`
  `{"error": "too many invite downloads"}` beyond that.

iPhones and iPads install from `TAO_INSTALL_URL_IOS`, not from the directory.

<a id="account-circles"></a>
### Account circles (schema 25)

Every account is in one of two circles: `member` (the server's own people) or `outer`
(guests, outside contacts). The circle comes from the invitation the account
registered with, or the admin sets it
([Invites and circles](#server-admin-invites-and-circles)); an account with no row in
`account_circles` is a `member`. The circle is the broker's, set only by the admin or
an invitation: unlike `kind`, which an account declares about itself and which is
never a reason to trust it, an account cannot change its own circle, and the circle
applies to an account whatever kind it declares.

An `outer` account is an ordinary account in everything else (contacts, messages,
files, calls, Mini Apps), with three limits:

- It is never in [We](#we): the admin cannot add it (`400`
  `"outer accounts cannot join We"`), and making a member of We `outer` takes it out of
  We in the same transaction.
- It gets no [file vault](#file-vault-optional-household-server-file-access): its
  switch reads `false`, turning it on is `403`, and the vault's messaging exception
  does not apply to it.
- It gets the [AI gateway](#ai-gateway) only up to `TAO_AI_DAILY_LIMIT_OUTER`
  completions a day, by default none.

<a id="the-brokers-public-address"></a>
## The broker's public address

A broker runs on a host name of its own, at the root (no path prefix such as
`example.org/taos`), behind an HTTPS proxy, on any domain. **Nothing in the broker or
the clients names a default server.** The operator gives the address once; everyone
else learns it.

`TAO_PUBLIC_BASE_URL` is the address people reach the broker at, for instance
`https://chat.example.org`. The broker reads it at start and accepts an `https://`
origin: scheme, host and an optional port, nothing else (no path but `/`, no query,
fragment or credentials); `http://` only for `localhost`, `127.0.0.1` and `[::1]`, the
development stack. It lowercases the scheme and host and drops a trailing `/` and a
default port. Any other value is logged at start
(`TAO_PUBLIC_BASE_URL is not an https origin: <value>`) and the broker runs as if the
variable were unset.

The address in effect is the broker's `public_url`:

- `GET /v1/server-info` carries `"public_url": "https://chat.example.org"` when the
  broker has one and leaves the field out when it has none.
- Invitation `link` and `https_link` are built from it ([Invites](#invites)); without
  it both are `null`, and `GET /v1/invites/{code}` leaves out `server` and
  `server_name`, so the landing page uses its own `location.origin`.
- Push avatars (`sender_avatar_url`, [What a push carries](#what-a-push-carries)) are
  `<public_url>/v1/accounts/{account_id}/avatar`; without it a push has none.
  `APNS_PUBLIC_BASE_URL` is gone.
- The [Server Admin](#server-admin) snapshot has it as `server.public_url` (`null`
  when there is none), and the app shows it as the server's address, or says that
  none is set and what needs it.

Clients take the server's address from an invitation or a transfer, a link or a [Baukode](#baukode)
of one ([Account Transfer QR](#account-transfer-qr)), never from a built-in default, and
**follow `public_url` when it changes** (docs/client.md "The server's address"). So a
broker moves to a new name like this: set the new `TAO_PUBLIC_BASE_URL`, keep the old
name as an alias in the proxy and in `TAO_REQUEST_HOST_ALIASES` until every client has
moved. A service beside the broker that knows only its internal address learns the
public one from the same field.

## App lock interval

The phones' app lock (docs/client.md "App lock (iOS and Android)") asks for Face ID, the
fingerprint or the device passcode **at most once per interval** the broker sets: after a
successful unlock the app does not ask again until the interval has passed, whether it went
to the background or started again meanwhile. `GET /v1/server-info` always carries it:

```json
{"app_lock": {"min_interval_seconds": 3600}}
```

- `TAO_APP_LOCK_MIN_INTERVAL_SECONDS` sets it: a whole number of seconds, **3600** (an hour)
  by default, at most **86400** (a day; a larger value is a day). `0` is the lock without an
  interval: every cold start and every return after more than a minute away asks. Anything
  that is not a whole number of seconds (empty, negative, `1.5`, a word) is the hour. The
  broker reads the variable as it answers; a change takes a restart, like the rest of the
  environment.
- It is a field, not a capability: a broker that predates it leaves `app_lock` out, and a
  client then keeps the last value it read (an hour before it has read any).
- `server-info` is not signed, so **a client takes the value only up to its own default**
  (an hour): a broker can shorten the interval, never stretch it. A
  broker set above an hour behaves as an hour on every client.
- The [Server Admin](#server-admin) snapshot has the value in effect as the
  `TAO_APP_LOCK_MIN_INTERVAL_SECONDS` row of `config`, in the group `app_lock` (the app's
  "App lock on phones"); it is read-only there, as every row is.
- The interval is only about asking. The App Switcher shield and Android's `FLAG_SECURE`
  stay immediate, and a reboot of the phone always asks.

<a id="app-lock-exempt"></a>
### Devices that do not lock (schema 40)

The server admin can exempt a device from the app lock — a child's phone, say, where
Face ID at every return is more trouble than protection. Brokers with it list the capability `app-lock-exempt`.

- **The flag** is per device, `devices.app_lock_exempt` (0 or 1), off for every device to
  begin with. Only the server admin sets or clears it, with the Server Admin command
  `{"type": "device.app_lock", "account_id": …, "device_id": …, "exempt": true|false}`
  (signed by the admin's device like every [Server Admin](#server-admin) command; there is
  no operator-token route). `exempt` must be a boolean (`400`); the device must be an active
  device of the account (`404` `device not found` otherwise — one ordered to erase itself is
  not active); the account must exist (`404`) and be a person (`400` `only a person's device
  has an app lock`). Saying what already holds changes nothing.
- **The device reads it** from its own account's list: every entry of `GET /v1/devices`
  ([Remote wipe](#remote-wipe)) carries `"app_lock_exempt": true|false`; the phone takes
  its own (`this_device`). It is the list the phone already reads for its keys, signed by
  the device itself, so the flag reaches only that account's devices, and a broker before
  schema 40 leaves the field out (false). The [Server Admin](#server-admin) snapshot has it
  on each device too.
- **The account is told**: a change posts the system message `device.app_lock_off`
  (`security`, so the other devices get a push) or `device.app_lock_on` (`info`), with
  `device_id`, `label` and `by: "admin"` ([System messages](#system-messages-schema-37)).
- **It goes with the device**: removing the device deletes the row, and ordering its
  [wipe](#remote-wipe) clears the flag. A device registered again starts without it.
- **What it does on the phone** is docs/client.md "App lock": no lock view and no prompt;
  the shield and `FLAG_SECURE` stay, the person may still lock the device for themselves,
  and the device-owner check before the dangerous actions (the transfer code, erasing
  another device, reissuing the keys, deleting the account, signing out) still asks.

Schema/user_version **40**, migration `0040_app_lock_exempt.sql`, adds the column
`devices.app_lock_exempt` (guarded by the column, so it runs once).

<a id="server-stats"></a>
## Server stats (schema 37)

`GET /v1/server-info` is unsigned: it has what a client needs before it signs in
(`name`, `version`, `protocol_version`, `server_time`, `capabilities`,
`registration`, `public_url`, `install_url`, `app_lock`, `file_vault`, `group_bot`).
Its `stats` object stays, for older Apple clients that read it as required, **but
every count in it is 0**. The counts — accounts, devices, messages, subscriptions,
pending deliveries, who is online — are at

```text
GET /v1/server-info/stats
```

for a request signed by any active device or sent with the
[operator's token](#admin-token) (`401` without either); the answer is the `stats`
object as it was. Brokers with it list the capability `signed-stats`; a client reads
the counts there when the capability is listed, else from `server-info`. The page
`/info/stats` shows the name, the version, the protocol, the time and the
capabilities, and no counts. The [Server Admin](#server-admin) snapshot keeps its
counts.

## Signed Requests

Every other HTTP request and WebSocket handshake must include:

- `x-tao-account-id`
- `x-tao-device-id`
- `x-tao-timestamp`
- `x-tao-nonce`
- `x-tao-signature`

The signature covers:

```text
tao-silence:request:v1
method:{METHOD}
path:{PATH_WITHOUT_QUERY}
timestamp:{unix_timestamp}
nonce:{nonce}
body-sha256:{sha256_hex_body}
account-id:{account_id}
device-id:{device_id}
```

The server rejects reused nonces and timestamps outside a five-minute skew window.
The window is measured from when the request's head (its headers) reached the
broker, not from when its body finished arriving, so a large upload over a slow
link is not refused for taking longer than five minutes; the body may take up to
an hour after the head (`400` "request body took too long to arrive" beyond that).
The broker records the arrival time itself and never takes it from the client.
Nonces are kept for the window plus that hour, as long as a request carrying one
could still be accepted, so a replay stays a replay however slowly it is sent.
What the headers alone can show (the account, the device, the clock) is checked
before the body is read ([Limits](#limits)).

<a id="request-canon-v2"></a>
### Request canon v2 (schema 37)

The v1 canon above signs the path without its query, so whatever stands between a
client and the broker could change `limit`, `before_sequence` or `calls=1` unseen.
Brokers that list the capability `request-v2` also take a second canon, which signs
the query:

```text
tao-silence:request:v2
method:{METHOD}
path:{PATH_WITHOUT_QUERY}
query:{RAW_QUERY}
timestamp:{unix_timestamp}
nonce:{nonce}
body-sha256:{sha256_hex_body}
account-id:{account_id}
device-id:{device_id}
```

- `RAW_QUERY` is the query string **byte for byte as it is sent**, without the `?`,
  and empty when the URL has none. Nobody normalizes, sorts or re-encodes it: a
  client builds the final URL first and signs what stands in it, and the broker
  checks the query as it arrived (it never takes a client's word for it).
- The header `x-tao-signature-version: v2` names the canon. Without it the broker
  checks v1, as before; any other value is `400`. The first lines differ, so a v2
  signature never passes as v1 or the other way round: taking the header off on the
  way gets `401`.
- Both canons are taken on every signed route, the WebSocket handshake
  (`/v1/live/{device_id}?calls=1&groups=1&system=1`) and the requests a
  [retired key](#key-rotation) may still sign included. The `?ticket=` form of the
  live socket is not signed and does not change.
- Updated clients and the bot library sign **only v2**. The broker goes on taking v1
  until the operator raises the [floor](#request-canon-floor) to `v2`.

<a id="request-canon-floor"></a>
### Request canon floor (schema 41)

`TAO_REQUEST_MIN_VERSION` is the oldest request canon the broker takes: `v1` (the
default: every canon), `v2` or `v3` (`1`, `2`, `3` and any case work too). A request
signed with an older canon is refused before its signature is looked at:

```json
{"error": "request_v2_required"}
```

with `400` (`request_v3_required` under `v3`). The variable is read per request, but
an environment changes only with a restart.

- `TAO_REQUEST_V1=off`, the switch this replaces, still works: with
  `TAO_REQUEST_MIN_VERSION` unset it is the floor `v2`. When both are set,
  `TAO_REQUEST_MIN_VERSION` wins. An unknown value of it is as if it were unset (the
  old switch still counts), and the Server Admin configuration row says so.
- The floor is **never raised by the broker itself**, nor by default: the operator sets
  it. `v2` once no device has signed v1 for a week (the counters below); `v3` only after
  per-device request keys have shipped to **every** client — every client of
  this repository signs canon v3 since 22 December 2026, the browser `/app` last — and the
  counters show no device on v1 or v2 for a week. Under `v3` only
  [canon v3](#request-canon-v3) requests are taken: older clients and bots on an older
  library would be shut out. A device that is not bound may still sign v1/v2
  under a lower floor; a bound one may not, whatever the floor
  ([Device request keys](#device-request-keys)).
- Canon v3 is counted as `v3`, whichever signer (`device` or `account`) signed it.
- **Counters.** The broker counts every verified request per device and canon
  (`request_canons`: requests, first and latest use in Unix ms; a refused request is not
  counted, and a removed device takes its rows with it). The
  [Server Admin snapshot](#the-server-admin-mini-app) shows them: each device's
  `request_canon` (the canon of its latest request) and `request_canons`, and `requests`
  with the floor in effect and, per canon, the requests, the devices that ever signed with
  it and those that did in the last `recent_days` (7). The Server Admin app lists them
  under **Request Signatures** and adds "requests v1" to a device's line.

Vectors: `Bot/tests/envelope_vectors.json` `request_v2` (a copy is in
`Client/tao-core/tests/vectors/`, made by `Bot/tests/make_request_vectors.py`): five
requests alice signed (no query, a query, a percent-encoded query, the socket
handshake, a body), each with its canon and signature, and four that must not verify
(the query changed or removed on the way, a v2 signature without the header, a v1
signature with it). The broker, the bot library, tao-core and Swift run them.

<a id="request-canon-v3"></a>
### Request canon v3 (schema 44)

Brokers that list `request-v3` take a third canon, which names the broker it is meant for and who
signed it ([device request keys](#device-request-keys)):

```text
tao-silence:request:v3
host:{origin}
signer:{device|account}
method:{METHOD}
path:{PATH_WITHOUT_QUERY}
query:{RAW_QUERY}
timestamp:{unix_timestamp}
nonce:{nonce}
body-sha256:{sha256_hex_body}
account-id:{account_id}
device-id:{device_id}
```

- Three headers go with it: `x-tao-signature-version: v3`, `x-tao-signer: device` or `account`, and
  `x-tao-host` with the `origin`. Without either of the last two a v3 request is `401` "request
  signature required"; another signer is `400`. `RAW_QUERY` is as in v2.
- `signer:device` is a signature by the request key of the device in `device-id`; `signer:account`
  by the account's signing key. The broker checks the one the line names, in the order of
  [device request keys](#device-request-keys).
- `origin` is the address the client sends the request to, normalized as the broker's
  [public address](#the-brokers-public-address) is: `scheme://host[:port]`, scheme and host lowercase,
  no path, no default port (443 for `https`, 80 for `http`). The broker takes its own `public_url`;
  the origins of `TAO_REQUEST_HOST_ALIASES` (comma-separated, normalized the same way, `http://` taken
  for any host: the internal addresses a proxy or a bot on the same host uses, and the old name while
  a broker moves); and, when it has no `public_url`, `https://` or `http://` with the request's own
  `Host`. Any other origin is `401 {"error": "wrong_host", "public_url": "…"}` (`public_url` left out
  when the broker has none). A client that gets it does not sign again for another host: it follows
  `public_url` as "The server's address" says. A signature made for one broker therefore never passes
  at another that holds the same account (a transfer keeps the keys).
- The first line differs from v1's and v2's, so no signature passes under another canon; the header
  names the canon, as in v2. The broker goes on taking v1 and v2 (from devices that are not bound,
  above, and only above the [floor](#request-canon-floor), whose default stays `v1`); a v1 or v2
  request is the account's. The floor is checked first: under `v3` a v2 request is
  `400 request_v3_required` before anything else is looked at.
- What the headers alone show — the host, a `signer:device` whose device is not bound — is checked
  before the body ([Limits](#limits)), with the answer the handler would give.

Vectors: `Bot/tests/envelope_vectors.json` `request_v3` (made by
`Bot/tests/make_device_key_v2_vectors.py`): five requests (four by alice-phone's request key — no
query, a query, the socket handshake, a body — and a `POST /v1/devices` by alice's account key), each
with its canon and signature, and five that must not verify (signed for another host, the signer line
changed either way on the way, another device's request key, a v2 signature presented as v3).

<a id="the-devices-clock"></a>
### The device's clock (schema 37)

A request whose `timestamp` is outside the five-minute window answers

```json
{"error": "clock_skew", "server_time": 1790000000}
```

with `400`; `server_time` is the broker's clock in Unix seconds (the same as in the
public `GET /v1/server-info`). Brokers that do this list the capability `clock-skew`;
before, the error was the text "request timestamp is outside allowed skew". The
window and when it is measured from (the arrival of the head) do not change.

A client keeps `offset = server_time − its own clock` (in memory and in its
settings), signs the request again with `now + offset` and a new nonce, and sends it
**once** more; from then on every signature, every new envelope's `sent_at` and the
transfer code's ten minutes use the corrected clock. If the second try answers
`clock_skew` too, it is an ordinary error, never a loop. Each `GET /v1/server-info`
that succeeds sets `offset` again, and an offset under 30 seconds either way is 0.
While `|offset|` is at least 300 seconds the person is told so in the
[server's messages](#system-messages), by the client itself (docs/client.md "System
messages"); the bot library writes it to its log.

<a id="limits"></a>
### Limits (December 2026)

What the broker holds for a request it has not authenticated yet is bounded.

**The credential before the body.** A request with a body is judged on its headers
before a byte of the body is read, by whichever credential it carries, in this order:

- `x-tao-admin-token`: the [admin token](#admin-moderation-api) is checked (a wrong one
  counts toward its lockout, as on any route).
- The signed headers: all five present and well-formed (`401` "request signature
  required"), the nonce 1–200 characters, the timestamp inside the window
  (`400 clock_skew`), the account known (`404`; `410` when it was deleted) and the
  device active (`404` "device not found"; a [wiped](#remote-wipe) device passes and is
  told so after its signature; `POST /v1/devices` is signed for a device that is not
  active yet). The signature, which covers the body's hash, the freeze and the
  nonce's first use are checked once the body is in, as before.
- A bot's `Authorization: Bearer` (or `x-tao-bot-token`): the token is checked.

A request refused this way gets the same answer it would have got after its body.
A request that carries **no credential at all** has at most 64 KiB of its body read:
a smaller one gets the route's own answer (`401`, mostly), a bigger one `413`. Only
`POST /v1/accounts` (registration, whose invitation and conflicts come first) takes a
body from anyone, up to the ordinary limit.

**Raw uploads stream.** `POST /v1/files/raw/{recipient}` and its bot twin write the
body to a staging file inside the file store as it arrives, hashing it on the way;
the signature over that hash ([canon v1 or v2](#request-canon-v2), unchanged) is checked
once it is all in. A body over the file maximum is `413` as soon as it passes the
maximum, or at once when its `Content-Length` says so. A refused, failed or broken-off
upload leaves nothing behind; the broker also empties the staging directory
(`<file root>/.incoming`) when it starts.

**Timeouts.** The broker speaks HTTP/1.1.

| Variable | Default | What |
| --- | --- | --- |
| `TAO_HEADER_TIMEOUT_SECONDS` | 30 | A connection that has not sent a whole request head this long after it opened, or after its last answer (an idle kept-alive connection), is closed. |
| `TAO_REQUEST_TIMEOUT_SECONDS` | 120 | An ordinary request still unanswered after this is `408 {"error": "request timed out"}`. The long polls wait at most 60 s, and the [live socket](#inbox-and-live-delivery) answers its upgrade at once, so neither is cut. |
| `TAO_LARGE_BODY_CONCURRENCY` | 16 | Requests with big bodies at once (below). One more waits up to 30 s for its turn, then gets `503 {"error": "server busy"}` with `Retry-After: 5`. Only requests that passed the credential check take a turn. |

A body that sends nothing for 60 s between two of its chunks is given up (`400`).
The routes with big bodies — `/v1/messages`, `/v1/delegated-messages`,
`/v1/saved-messages`, `/v1/groups/{group_id}/messages`, `/v1/bot-api/messages`,
`/v1/files`, `/v1/files/raw/{recipient}`, `/v1/bot-api/files` and
`/v1/bot-api/files/raw/{recipient}` — have the whole transfer time (an hour, as in
[Signed Requests](#signed-requests)) instead of the request timeout, as do the backup
(`GET /v1/admin/backup`), the file scan (`POST /v1/server-admin/files/scan` and the
Server Admin app's events) and [AI completions](#ai-gateway). A `503` comes before the
request did anything; a `408` may come after it took effect, as when the link breaks. Either
may be sent again, signed afresh.

**The access log** writes a request's method, its route's template and its status —
`GET /v1/invites/{code} 404`, never the path that came (which carries invitation and
bundle codes and account ids), nor a query, header or body. A path no route took is
cut to its first two segments.

## Subscriptions

Subscriptions are account-level and bidirectional after acceptance.

- `POST /v1/subscriptions/request` creates or refreshes a pending request. If the target account already requested the caller, the reciprocal request accepts the subscription immediately. The body may name `bundle_code`, the code of the [contact bundle](#contact-bundle-invites) the caller scanned: when that bundle stands (not expired) and the target account issued it, the request is accepted at once — the target published the code to be reached — and the subscription is bidirectional like any accepted one. Any other code (another issuer's, expired, unknown) changes nothing: the request stays pending as before.
- `GET /v1/subscriptions/pending` lists pending requests for the signed account.
- `POST /v1/subscriptions/accept` accepts a request from another account.
- `POST /v1/subscriptions/revoke` disables delivery between the two accounts.

Messages require an accepted subscription, except for same-account self-sync
messages where `sender_account_id == recipient_account_id`.

We and [groups](#groups-schema-33) are not subscriptions. Members write to each other
through the chat without one, and being in a group (or in We) adds none: the server
admin's list, or the admin's signed group document, is what lets them write there, and
nothing more.

Clients may optimistically request a subscription when a first message is sent.
Bots normally accept pending subscriptions in the background.

People answer theirs in the client ([Contact Requests](client.md#contact-requests)):
accepting is a reciprocal `POST /v1/subscriptions/request`, which also succeeds
when another device of the account has already accepted; declining is `revoke`,
which takes the request off `pending` for every device of the account. A revoke
is not a block: a later request from the same account makes it pending again.

## Account trust

`GET /v1/accounts/{account_id}` and every `GET /v1/roster` contact carry `trust`:

- `"server"` — one of the broker's own server-trusted bots (`POST /v1/bot-api/bots`, "Bot API" below). It
  holds no keys on a device of its own: the broker decrypts and encrypts for it, so the server's operator
  can read everything sent to it.
- `"e2e"` — every other account, people and bots that hold their own keys alike.

Clients mark a server-trusted bot with 🤖 before "Bot" in its chat header and in Contact Info ("🤖 Bot ·
online"; screen readers hear "Server bot"), say why in Contact Info, and ask before sending it the answer
to a secret request (`tao-silence-secret-response`, "Secret
Requests"): the operator of the server reads it. A broker that does not send `trust` is treated as
`"e2e"`, with no badge.

<a id="blocking"></a>
## Blocking (schema 27)

An account keeps a list of the accounts it blocks. A blocked account is told so,
honestly, and nothing it sends is stored or delivered. Brokers with blocking list the
capability `blocks`.

```text
GET    /v1/blocks               -> {"blocks":[{"account_id":"…","blocked_at":1793280000000}]}
PUT    /v1/blocks/{account_id}  -> {"account_id":"…","blocked_at":1793280000000}
DELETE /v1/blocks/{account_id}  -> {"account_id":"…","unblocked":true|false}
```

Each is a signed request from an active device. The list belongs to the account, like
the [roster](#roster): every device of the account reads the same one. `blocks` is
newest first. `PUT` is idempotent and keeps the first `blocked_at`. Blocking oneself is
`400` `"an account cannot block itself"`; an account the broker does not know (or a
deleted one) is `404` `account not found`. People, bots, server-trusted bots and the
server admin can all be blocked. `DELETE` answers `"unblocked": false` when the account
was not blocked.

**While A blocks B**, every request by which B reaches A is refused with `403`
`{"error": "blocked"}` before anything is stored or anyone is pushed:

- envelopes addressed to A: `POST /v1/messages` of every payload kind (messages,
  reactions, edits, receipts, deletes, contact cards), a delegated envelope that bot B
  writes into A's own account (`POST /v1/delegated-messages`), and the server-trusted
  bot B's `POST /v1/bot-api/messages`; `POST /v1/bot-api/broadcast` does not fail but
  skips A and lists it under `"blocked": ["<A>"]` in its answer;
- files for A: `POST /v1/files`, `POST /v1/files/raw/{A}` and their `bot-api` forms;
- a contact request: `POST /v1/subscriptions/request` to A (a request from B already
  pending for A is removed when A blocks B);
- a call: `POST /v1/calls` and `POST /v1/bot-api/calls` with A as the callee;
- what a bot puts into A's chat: `PUT /v1/bot/chats/{A}/banner`,
  `PUT /v1/bot/chats/{A}/threads/{root}/summary`, and publishing a Mini App instance
  for A or writing its state;
- a [contact bundle](#contact-bundle-invites) that B makes with A in it.

The check comes after the signature, the [deleted account](#deleting-an-account) `410`,
the [wipe](#remote-wipe) `403` and the [frozen](#frozen-accounts) recipient's
`account_frozen`, and before the subscription check (so a blocked sender gets `blocked`,
not `subscription_required`).

What already happened stays: stored messages, pending deliveries, an accepted
subscription and both rosters are untouched, so `DELETE` restores the chat as it was
without a new contact request (only a request that was still pending is gone). A block does not reach into [We](#we), the admin's chat: a member who
does not want to read another member there reports them ([Reports](#reports)). A's own
messages to B are not refused by the broker; A's client asks A to unblock first
(docs/client.md "Blocking and reporting").

`403 blocked` is final for the sender: clients mark the message as not delivered and do
not retry it, and the [Python bot library](python-bot-library.md) neither retries it
nor counts it as an error of the bot.

Schema 27 keeps the list in `account_blocks (blocker_account_id → accounts ON DELETE
CASCADE, blocked_account_id, blocked_at, PRIMARY KEY (blocker_account_id,
blocked_account_id))`, indexed by `blocked_account_id`; the blocked id has no foreign
key, so a block on an account that is later deleted is harmless.

<a id="reports"></a>
## Reports (schema 27)

Anyone can report an account — a person, a bot, or a bot's Mini App — to the
[server admin](#server-admin). The broker cannot read messages, so the reporter's
client sends the messages it chooses in plaintext, and may prove each one with that
message's own key. Brokers with reports list the capability `reports`.

`POST /v1/reports`, signed by an active device:

```json
{
  "report_id": "a lowercase UUID the client makes",
  "reported_account_id": "base62",
  "reason": "spam",
  "comment": "optional, at most 2000 characters",
  "mini_app_instance_id": "optional: the Mini App instance reported",
  "messages": [
    {
      "message_id": "the envelope's transport message_id",
      "message_key": "optional: base64url of that envelope's 32-byte message key",
      "text": "what the reporter's client shows for it, at most 4000 characters",
      "attachments": [{"kind": "image", "filename": "photo.jpg", "mime_type": "image/jpeg"}]
    }
  ]
}
```

- `reason` is `spam`, `abuse`, `illegal` or `other`. `reported_account_id` is another
  account the broker knows (`400` for oneself, `404` for an unknown one).
  `mini_app_instance_id`, when present, is an instance the reporter sees whose bot is
  the reported account (`400` otherwise).
- `messages` holds at most 20. The broker checks a `message_id` only when it holds an
  envelope by that id addressed to the reporter (`recipient_account_id` is the reporter)
  whose `sender_account_id` (or `delegated_by`) is the reported account. Any other id —
  a message the broker no longer holds (deleted, pruned), one it never had, or one
  between other accounts — is kept as the reporter describes it, unverified, and
  answered the same way (since December 2026; before, somebody else's message was
  `400 report_message_mismatch`, which told the reporter that the id exists), so a
  report reveals nothing about messages the reporter has no part in. Its `message_key`
  is not tried.
- **`message_key`** is the ChaCha20-Poly1305 key that opens this one envelope: the
  HKDF output of the envelope's sealing ([Envelope v2](#envelope-v2): HKDF-SHA256 of the
  X25519 secret of the envelope's ephemeral key and the reporter's encryption key, empty
  salt, info `tao-silence:message:v2` ‖ `epk` ‖ `rpk`, 32 bytes; for a stored
  [v1 envelope](#envelope-v1-read-only), info `tao-silence-message-v1`). Each
  envelope has its own ephemeral key, so this key opens this envelope and nothing else.
  The broker opens the stored ciphertext with it and the envelope's `nonce` (the inner
  `ciphertext` — ciphertext ‖ 16-byte tag — of the JSON the envelope's `ciphertext`
  field encodes; its `ephemeral_public_key` is not needed) — for a v2 envelope with the
  AAD it rebuilds from the stored header, then stripping the padding; for a v1 one with
  no AAD and no padding: if it opens, the broker keeps **what it decrypted**, not what the reporter wrote — the
  payload's `text` (or a legacy UTF-8 body), at most 4000 characters, and each
  attachment's `kind`, `filename` and `mime_type`, never attachment bytes, file ids or
  file keys — and marks the message `verified`. A key that does not open it is `400`
  `{"error": "report_key_invalid"}`. Without a key the reporter's `text` and
  `attachments` are kept, unverified. Clients send the key whenever they can derive it
  (docs/client.md "Blocking and reporting"). The shared vectors
  (`Bot/tests/envelope_vectors.json`: `message_key`, a v1 envelope, the recipient's
  private key and the key; `envelope_v2`, the v2 envelopes with theirs) keep Swift,
  tao-core, the bot library and the broker's opening in step.
- `report_id` makes the call idempotent: the same id with the same body answers the
  same; with a different body it is `409`.
- A reporter files at most 20 reports in 24 hours; more is `429`
  `{"error": "too many reports"}`.
- A report does not block. A client that also blocks sends
  [`PUT /v1/blocks/{id}`](#blocking) itself.

The answer is `{"report_id": "…", "created_at": 1793280000000,
"messages": [{"message_id": "…", "verified": true}]}`.

**The queue.** The admin reads and settles reports through the
[Server Admin](#server-admin) routes, which take the admin's signature or the
operator's `x-tao-admin-token` like the other `/v1/server-admin` routes — so an
operator tool reads the queue with the token:

```text
GET  /v1/server-admin/reports?status=open|resolved|all&limit=100&before=<created_at>
     -> {"reports":[report, ...], "open_count": 3}
POST /v1/server-admin/reports/{report_id}/resolve   {"note":"optional","action":"frozen"} -> report
```

`status` defaults to `open`, `limit` to 100 (1 to 500), newest first; `before` pages
back by `created_at`. Resolving a resolved report changes nothing; an unknown id is
`404`. The command form is `{"type": "report.resolve", "report_id": "…", "note": "…"}`.
`action` is optional: `"frozen"` also [freezes](#frozen-accounts) the reported account and
records it (any other value is `400`).
A report:

```json
{
  "report_id": "…", "created_at": 1793280000000, "status": "open",
  "reason": "spam", "comment": "…",
  "reporter": {"account_id": "…", "display_name": "Anna", "deleted": false},
  "reported": {"account_id": "…", "display_name": "Spammer", "kind": "person",
               "circle": "outer", "deleted": false, "frozen": false},
  "mini_app": {"instance_id": "…", "app_id": "…", "title": "Todo"},
  "messages": [{"message_id": "…", "sent_at": 1793279000000, "verified": true,
                "text": "…", "attachments": []}],
  "resolved_at": null, "resolution_note": null, "resolution_action": null
}
```

`mini_app` is `null` for a report about an account. `display_name` is the current
profile name (`null` without one or once the account is deleted). `reported.frozen` is
whether the reported account is [frozen](#frozen-accounts) now; `resolution_action` is
`"frozen"` when resolving the report froze it, `null` otherwise.

**How the admin hears of it.** The Server Admin app shows the open reports and their
count; an operator's own service can poll `GET /v1/server-admin/reports?status=open` with
the operator token and tell the admin about each new one (remembering the newest
`created_at` it has told). The broker pushes nothing itself.

Schema 27: `reports (report_id PRIMARY KEY, reporter_account_id, reported_account_id,
reason CHECK IN ('spam','abuse','illegal','other'), comment, mini_app_instance_id,
mini_app_id, mini_app_title, request_sha256, created_at, status CHECK IN
('open','resolved'), resolved_at, resolution_note)` (schema 29 adds `resolution_action`) — the app's id and title are copied
when the report is made, since the instance may be deleted later — and `report_messages (report_id → reports ON DELETE CASCADE,
position, message_id, sender_account_id, sent_at, verified, text, attachments_json,
PRIMARY KEY (report_id, message_id))`, with no foreign keys to `accounts`: a report
outlives the accounts it names ([Deleting an account](#deleting-an-account) keeps it).

<a id="remote-wipe"></a>
## Remote wipe (schema 27)

The server admin, or the account itself from another of its devices, can order a
device to erase everything TaoS keeps on it — for a lost or stolen phone. Brokers with
remote wipe list the capability `device-wipe`.

**An account's devices.** `GET /v1/devices`, signed by an active device, lists the
signed account's devices for its Settings (docs/client.md "Remote wipe"):

```json
{
  "devices": [
    {"device_id": "anna-iphone", "label": "Anna's iPhone", "created_at": 1792562866670,
     "last_seen_at": 1792562900000, "dormant": false, "online": true, "push": "apns",
     "this_device": false, "wipe": {"state": "ordered", "ordered_at": 1793280000000, "by": "account"},
     "device_key": {"public_key": "base64url", "signature": "base64url"}, "app_lock_exempt": false}
  ],
  "wiped": [
    {"device_id": "old-pixel", "label": "Pixel", "ordered_at": 1793100000000,
     "acknowledged_at": 1793100060000, "by": "admin"}
  ],
  "key_chain": [],
  "key_rotation_due": true
}
```

`device_key`, `key_chain` and `key_rotation_due` come with [key rotation](#key-rotation)
(schema 32): each device's certified device key or `null`, the account's own chain, and
whether its keys are due to be reissued (absent when not). `key_package_waiting` is `true` on a
device that has not taken the last keys yet ([Late devices](#late-devices)), absent otherwise. `app_lock_exempt` (schema 40)
says whether the server admin [exempts the device from the app lock](#app-lock-exempt).

`devices` are the account's devices, most recently seen first, fields as in the
[Server Admin](#server-admin) snapshot; `this_device` marks the signer; `wipe` is
`null`, or the order still waiting for the device — such a device is listed although it
is already out of the fan-out (below). `wiped` lists the wipes the devices
acknowledged in the last 30 days.

**Ordering a wipe.**

```text
POST /v1/devices/{device_id}/wipe                                           (the account, from another device)
POST /v1/server-admin/accounts/{account_id}/devices/{device_id}/wipe        (the admin, or the operator token)
POST /v1/server-admin/accounts/{account_id}/wipe                            (the admin: every device of the account)
```

The first is signed by another active device of the same account; the other two take
what the other `/v1/server-admin` routes take. The body is `{}`, or for the first
`{"order": {…}}`, the account's signed order ([Signed orders](#signed-orders), which also
lists the routes through which the admin's client signs the admin's orders). The answer is
`{"account_id": "…", "device_id": "…", "wipe": {"state": "ordered", "ordered_at": …, "by": "account", "signed": false}}`
(`by` is `admin` for the admin's routes and the token), and for all devices
`{"account_id": "…", "devices": [<one such object each>]}`. Ordering again changes
nothing and answers the first order. A device cannot wipe itself (`400`
`"a device cannot wipe itself"`; a device leaves the account by [signing out](#sign-out)); the all-devices form skips the admin's
signing device. A server-trusted bot's device is `400`; an unknown account or device
`404`. The Server Admin commands are `{"type": "device.wipe", "account_id": "…",
"device_id": "…"}` and `{"type": "device.wipe", "account_id": "…", "all_devices": true}`.
**A wipe cannot be withdrawn**: the device may already have erased itself.

**From the order on:**

1. Every signed request and live-socket handshake of that device answers `403`
   `{"error": "device_wiped", "by": "admin"}` (with the signed `order` and its `signer`
   once there is one, [Signed orders](#signed-orders)) — `POST /v1/devices` registering the same
   device id again included — **except** `POST /v1/devices/{device_id}/wiped`, below.
   The check comes after the signature and after the deleted-account `410`.
2. The device is out of the account's fan-out: its pending deliveries are dropped, no
   new ones are made, and it is not in `active_device_ids`, presence or calls (no
   ringing, no VoIP push). No message or call push goes to it any more, so nothing
   replaces the wipe push APNs keeps for it. Its push tokens stay only to carry the
   signal.
3. **The signal** goes out at once: the wipe push ([What a push carries](#what-a-push-carries))
   to its APNs or FCM token, and `{"type": "wipe", "by": "admin"}` (with `order` and
   `signer` once signed) to each of its open
   live sockets (whatever their query), which the broker then closes. The broker sends
   the push again once a day until the device acknowledges, for 30 days; then it deletes
   the device's push tokens.
4. **The acknowledgement.** `POST /v1/devices/{device_id}/wiped`, signed by that device
   (the only request it may still make), body `{}`, answers
   `{"device_id": "…", "wiped": true}` (`400` from a device no wipe was ordered for). The broker records `acknowledged_at` and
   removes the device as [`device.remove`](#server-admin-accounts-and-devices) does
   (row, push and VoIP tokens, deliveries, nonces, sockets). Acknowledging again answers
   the same. The wipe row stays, so the device id stays refused for good: a wiped
   device that comes back is a new install with a new device id.

The rest of the account lives on on its other devices; deleting the account is a
separate command. The [Python bot library](python-bot-library.md) has nothing to
erase but its state file, which belongs to its operator: on `403 device_wiped` or the
wipe frame it stops with an error that names the wipe, without acknowledging it or
touching the file. **The keys.** A wipe order makes the account's keys due
(`key_rotation_due`, [Key rotation](#key-rotation)): the device that ordered it reissues
them at once, or, for the admin's order, the account's next device to poll does. A
modified client that ignores the signal still holds the old keys, which the broker refuses
from then on (`401 key_rotated`), and it gets no package, so it is locked out for good. A
phone that is off or in airplane mode gets the signal when it next comes online.

Schema 27: `device_wipes (account_id → accounts ON DELETE CASCADE, device_id, label,
ordered_at, ordered_by CHECK IN ('account','admin'), ordered_by_account_id (null for the
operator token), last_signal_at, acknowledged_at, PRIMARY KEY (account_id, device_id))`;
`label` is copied from the device when the wipe is ordered, since the device row goes on
acknowledgement. Until then, or until the device is [forgotten](#registration), the broker keeps the device row with `devices.active = 0`, which is what
takes it out of the fan-out, the push and VoIP lists and the calls.

<a id="sign-out"></a>
## Signing out (schema 49)

A device can take **itself** off its account: it erases its own copy, and the server forgets the device.
Brokers with it list the capability **`device-sign-out`**.

```text
POST /v1/devices/{device_id}/sign-out      (signed by that device, with its request key)
```

The body is `{}`, or `{"last_device": true}` (below). The answer is

```json
{"device_id": "anna-iphone", "signed_out": true}
```

**Only the device itself.** The request is signed with the device's own [request key](#device-request-keys)
(`signer:device`, canon v3), and `{device_id}` is the device that signed (`400` `"a device signs out only
itself"` otherwise). A request signed with the account's key, which every device of the account holds, is
`401 device_key_required`, also for a device that is not bound yet: such a client claims its id first
(`PUT /v1/devices/{its id}/key`). So no device can sign out another by this route; erasing another
device is a [wipe](#remote-wipe). (The first claim of an id wins, as [before](#device-request-keys): an id
that its own device has never claimed is open to any holder of the account's key, for this route as for
every other.)

**The account's only device.** When no other active device is left (one that [sleeps](#registration)
counts as left; one ordered to erase itself does not), the broker wants to be told that the client knows:
without `"last_device": true` it answers `409 {"error": "last_device"}` and changes nothing. A client
sends the field only after its hard warning, that the account is lost without another device. It is never
an error to send it when other devices are left. The list a client read before may be out of date, so a
client that gets the `409` shows the warning then, and repeats.

**What ends, at once and together** (one transaction, then the sockets):

- the device's row, its push and VoIP tokens, its key package, its open [account transfer](#account-transfer-v2-schema-46),
  its request nonces, its app-lock exemption;
- its **undelivered messages**: the copies waiting for this device are dropped. Nothing is sent back,
  and no sender is told. The messages themselves stay in the account's history on the server, within its usual
  limit, and the other devices' copies stay as they are;
- its live sockets, and the calls it placed or answered. A live ticket it made opens nothing.

Nothing of the other devices changes: their tokens, sockets, sessions and waiting messages. Only the
account's keys become due:

**The keys.** When another active device is left, the account's keys become due
([Key rotation](#key-rotation)), as after a wipe or a removal, and the next device to poll reissues them.
The server cannot see whether the device really erased its copy; without this, somebody holding a
stolen phone could sign it out, vanish from the owner's list, and come back under a new id with the keys they
copied. Until the keys are reissued no device joins the account (`409 key_rotation_due`). The remaining
devices get the [system message](#system-messages) `device.signed_out`.

**The id is spent.** The broker keeps the id with the device's public request key, and refuses it for
good: from then on whatever the device, or anybody, signs in its name, `POST /v1/devices` for the same id
included, is

```text
403 {"error": "device_signed_out"}
```

where a wipe answers `device_wiped`: after the signature, and before `account_frozen`. The one exception
is the sign-out itself:

- **Repeating it is safe.** Signed again (a new nonce and timestamp) by the same request key, it answers the same
  `200` and does nothing more, whatever `last_device` says, also when the account's keys were reissued or
  the account was frozen in the meantime. A client that lost the answer repeats until it has a `200`
  or a `403 device_signed_out`, and keeps the request key, and only that, for as long.
- **A replay is harmless.** A copy of the very same request finds the device gone and changes nothing; a copy
  of the device's earlier registration is refused, since its id is spent.

**Coming back** is joining anew, with a new device id, by the present rules:

- with another device of the account: a [transfer](#account-transfer-v2-schema-46) from it, once the keys were
  reissued;
- **an account left with no device** stays on the server: its id, profile, contacts, groups, We, files and
  history, and messages to it are still taken and kept in that history. No device gets them, and nobody is
  told. It comes back only through somebody who still holds its keys (a bot's state file, for instance)
  registering a device with `POST /v1/devices`, as ever. The apps erase the keys, and the server never had them, so
  for a person the account is lost. The admin can delete it and send a new [invitation](#invites), which
  makes a new account. There is no other way back, on purpose.

  Keys that were due when the last device left stay due, so then not even a holder of the keys can join.

**Refused, with nothing changed:**

| Answer | When |
|---|---|
| `400` `"a device signs out only itself"` | `{device_id}` is not the signer |
| `400` `"last_device must be true or false"` | the field is there and is something else (`400` as well for a body that is not a JSON object) |
| `400` `"this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and this is its only device"` | the only device of an account the configuration names, the admin or the file vault, whatever `last_device` says: such an account [cannot be deleted](#deleting-an-account) either |
| `400` `"the device of a server-trusted bot cannot sign out"` | a server-trusted bot's device |
| `401 device_key_required` | signed with the account's key |
| `401 key_rotated` | the device has not taken the account's new keys: it takes them first, or, left out, leaves the account as before |
| `403 device_wiped` | a wipe was ordered: the order goes first, and the device acknowledges it |
| `403 account_frozen` | the account is [frozen](#frozen-accounts); a client may still erase its own copy, and the device stays listed |
| `409 last_device` | above |

Neither the admin nor the operator's token has this route; they have
[remove and erase](#server-admin-accounts-and-devices). `GET /v1/devices` no longer lists the device. A wipe or a
removal of it afterwards finds no such device.

**A broker without the capability** has no such route: a client then erases only its own copy and says
that the device stays listed until it is erased from another one.

Schema/user_version **49**, migration `0049_device_sign_outs.sql`: `device_sign_outs (account_id → accounts ON
DELETE CASCADE, device_id, request_public_key, signed_out_at (Unix ms), PRIMARY KEY (account_id, device_id))`.

<a id="signed-orders"></a>
## Signed orders (schema 43)

The broker's word alone no longer erases anything on a device (December 2026). The broker still **cuts a device off** on its own —
it refuses what the device signs and delivers nothing to it, as above — but a client erases its
keys and data, or leaves a deleted account, only on a **signed order**: a wipe order or a
deletion statement signed by the account itself or by the server admin the client pinned. A
`401 key_rotated` carries the account's key chain, and a client acts on it only when the chain
proves the rotation. Brokers with this list the capability **`signed-orders`**.

**The wipe order.** Ed25519 over this canon (lines joined by `\n`, no trailing newline):

```text
tao-silence:device-wipe:v1
account-id:{account_id}
device-id:{device_id}
ordered-by:{account|admin}
signer-account-id:{the account itself, or the server admin}
ordered-at:{Unix ms}
```

```json
"order": {"account_id": "…", "device_id": "…", "ordered_by": "account", "signer_account_id": "…",
          "ordered_at": 1795000000000, "signature": "base64url"}
```

**The deletion statement:**

```text
tao-silence:account-delete:v1
account-id:{account_id}
deleted-by:{account|admin}
signer-account-id:{the account itself, or the server admin}
issued-at:{Unix ms}
```

```json
"statement": {"account_id": "…", "deleted_by": "account", "signer_account_id": "…",
              "issued_at": 1795000000000, "signature": "base64url"}
```

`ordered_by: account` / `deleted_by: account` is signed by the account's own signing key
(`signer_account_id` is the account), `admin` by the server admin's (`signer_account_id` is the
admin). The signature is base64url without padding, as everywhere.

**The signer.** Wherever the broker hands out an order or a statement it puts the signer's key
beside it, as the broker verified it when it stored the signature:

```json
"signer": {"account_id": "…", "signing_public_key": "base64url", "key_chain": [ … ]}
```

— the key that signed and the signer's [key chain](#key-rotation) at that moment. A device
that is cut off cannot look a key up, and the chain proves the key is that account's (it holds
for the account id) without asking the broker anything.

**Ordering, from the account.** `POST /v1/devices/{device_id}/wipe` takes `{"order": {…}}`
(`ordered_by: account`, the signer's own account and the device of the path). The broker
checks the fields against the request (`400` `"the order does not match the request"`) and the
signature under the account's current key (`401` `invalid signature`), and stores the order
with its signer. `{}` (a client from before) still orders the wipe, unsigned. Ordering again
with a signed order adds it to an unsigned one and signals the device again; it never replaces
a stored signature. `DELETE /v1/accounts/me` takes `{"statement": {…}}` the same way
(`deleted_by: account`, the account itself); `{}` deletes unsigned.

**Ordering, by the admin.** The Server Admin commands and routes (`device.wipe`,
`account.delete`, the operator's token included) act on the broker **at once**, as before —
refusals, out of the fan-out, `key_rotation_due` — but the order they make is **unsigned**:
the Mini App page is the broker's own and could be forged by it, so the signature comes from
the admin's native client. Each new unsigned admin order or deletion takes the admin's
[groups revision](#when-groups-change) one up, so the admin's client asks:

```text
GET /v1/server-admin/wipe-orders                                     (the admin's device, or the token)
PUT /v1/server-admin/accounts/{account_id}/devices/{device_id}/wipe/order   (the admin's device)
PUT /v1/server-admin/accounts/{account_id}/statement                 (the admin's device)
```

`GET` answers what still waits for the admin's signature — admin orders without a signature
whose device has not acknowledged and that are younger than 30 days, and admin deletions
without a statement younger than 30 days — oldest first:

```json
{"unsigned": [{"account_id": "…", "display_name": "Petya", "device_id": "petya-phone",
               "label": "Petya's iPhone", "ordered_at": 1795000000000}],
 "unsigned_deletions": [{"account_id": "…", "display_name": "Petya", "deleted_at": 1795000000000}]}
```

The two `PUT`s take `{"order": {…}}` and `{"statement": {…}}` with `ordered_by` / `deleted_by`
`admin` and `signer_account_id` the admin, signed by the admin's current key. Only a request
signed by the server admin's own device signs (`403` `"only the server admin signs orders"`
for the operator's token); no admin order or deletion there is `404`; fields that do not
match `400`; a signature that does not verify `401`. A signed order is signalled again at
once (frame and push). Signing again answers the same and changes nothing. The answers are
the wipe's order object (below) and `{"account_id": "…", "deleted": true, "signed": true}`.

**Delivery.** Every place that tells a device about its wipe or its account's deletion carries
the order or statement and its `signer` once there is one, and leaves both out while there is
not:

- `403 {"error": "device_wiped", "by": "admin", "order": {…}, "signer": {…}}`;
- the live frame `{"type": "wipe", "by": "admin", "order": {…}, "signer": {…}}`;
- the wipe push: APNs `"order": {…}` and `"signing_public_key": "…"` (the signer's key only,
  no chain: the push stays far under 4 KiB); FCM the same as strings, `"order"` holding the
  order's JSON;
- `410 {"error": "account deleted", "statement": {…}, "signer": {…}}`, on every signed request
  and registration of the deleted account;
- the order object of the wipe routes and `GET /v1/devices` gains `"signed": true|false`.

**`401 key_rotated` with the chain.** `{"error": "key_rotated", "key_generation": N,
"key_chain": [ … ]}`: the account's chain, as `GET /v1/devices` lists it.

**What the device checks** (docs/client.md "Signed orders"):

- the order names its own account and, for a wipe, its own device; `ordered_by` /
  `deleted_by` is `account` or `admin`;
- `signer.account_id` is `signer_account_id`; `signer.key_chain` holds for it with
  `signer.signing_public_key` as the current key; and the signature verifies under that key;
- `account`: the signer is the device's own account, and its key is the one the device holds,
  or `signer.key_chain` **extends** the chain the device holds (below) past the device's
  generation;
- `admin`: the signer is the server admin this device pinned (the pin of groups and We; a
  device without one pins the `admin` of `GET /v1/groups` on its first read, trust on first
  use, as contact keys are; the pin moves only along a hand-over), and its chain extends the
  one the device holds for the admin, if any.

**A chain extends another** when it is at least as long and its first records are the other's,
field for field: `chain_extends(held, offered)` = `len(offered) >= len(held)` and
`offered[i] == held[i]` for every `i < len(held)`. A device that holds no chain for an account
holds `[]`. The same check decides `key_rotated` (below); it is kept apart (`chain_extends` in
`tao-core`, the Apple clients and the bot library) for every other chain a device replaces.

With a signed order, the device erases itself (a wipe) or leaves the account (a deletion) as
before. Without one, or with one that fails a check, nothing is erased: the account stops on
this device — the broker refuses it anyway — its keys and data stay, and the person decides
(docs/client.md "Signed orders"). The device reads again once a day; a signature that appears
meanwhile is acted on then. **`key_rotated`**: the device fetches its package (and may then
show that it was left out) only when `key_chain` holds for its account, extends the chain it
holds and is longer than its generation; otherwise it changes nothing, notes it in its
activity and asks again later. A broker without `signed-orders` sends no chain: there a client
fetches its package as before. A bound device told `key_rotated` for a generation it already holds
(its certificate is stale, [Device request keys](#device-request-keys)) recertifies with the keys
it has, chain or no chain: it takes nothing from the broker.

**Bots.** The [bot library](python-bot-library.md) only ever stops on a wipe, a `410` or a
`key_rotated` — it never erases its operator's state file — so it signs nothing; its
`KeysReissued` error says whether the chain proved the rotation.

Schema **43**, migrations `0043_signed_orders.sql` and `0043_deleted_account_statements.sql`
(each guarded by its column; also in `schema.sql`): `device_wipes.signed_order TEXT` (the order
and its signer, `{"order": …, "signer": …}`, null while unsigned) and
`deleted_accounts.statement TEXT` (likewise), `deleted_accounts.deleted_by
TEXT` (`account`, `admin`, null before schema 43) and `deleted_accounts.display_name TEXT` (for
the admin's question). `device_wipes.order` of the design is `signed_order`: `ORDER` is a SQL
keyword.

**Vectors.** `Bot/tests/envelope_vectors.json` `signed_orders` (copy in
`Client/tao-core/tests/vectors/`), written by `Bot/tests/make_order_vectors.py`: wipe orders
and deletion statements from the account (its first key, and a key of its chain) and from the
admin, their canons, and forgeries that must fail (another device, another account, a signer
that is not the pinned admin, a chain that does not extend the held one, a bad signature); and
`chain_extends` cases. The bot library, tao-core (Android and Windows), Swift and the broker run them.

<a id="frozen-accounts"></a>
## Frozen accounts (schema 29)

The server admin can **switch an account off** on the server — for instance after a
[report](#reports) — and on again. A frozen account keeps everything it has; it just can
neither do anything nor be reached until the admin unfreezes it. Brokers with frozen
accounts list the capability `account-freeze`.

**Who freezes.** Only the [server admin](#server-admin): the Server Admin commands
`{"type": "account.freeze", "account_id": "…"}` and `{"type": "account.unfreeze",
"account_id": "…"}`, and the routes below, which take what the other `/v1/server-admin`
routes take — a request signed by the admin's active device, or the operator's
`x-tao-admin-token`.

```text
POST /v1/server-admin/accounts/{account_id}/freeze     {} -> {"account_id","frozen":true,"frozen_at":1793280000000}
POST /v1/server-admin/accounts/{account_id}/unfreeze   {} -> {"account_id","frozen":false,"frozen_at":null}
```

Any existing account, person or bot, can be frozen but the ones the broker runs on: the
admin's own account (`400` `"this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and
cannot be frozen"`), the file vault's (`400`, `... the file vault
(TAO_FILE_VAULT_ACCOUNT_ID) ...`) and the broker's [server-trusted
bots](#bot-api-server-trusted-bots) (`400` `"a server-trusted bot cannot be frozen"`). An
unknown or deleted account is `404`. Freezing a frozen account changes nothing and keeps
the first `frozen_at`; unfreezing an account that is not frozen answers the same `frozen:
false`.

**While an account is frozen:**

1. **It signs nothing.** Every signed request and live-socket handshake from any of its
   devices answers `403` `{"error": "account_frozen", "account_id": "<its own id>"}`
   — `POST /v1/devices`, `DELETE /v1/accounts/me` and the live tickets included —
   **except** `GET /v1/accounts/me/freeze`, which answers
   `{"account_id": "…", "frozen": true, "frozen_at": 1793280000000}` (and `frozen:
   false`, `frozen_at: null` once it is not), so its client can say why nothing works.
   The check comes after the signature, the [deleted account](#deleting-an-account)
   `410` and the [wipe](#remote-wipe) `403`: a wiped device of a frozen account still
   gets `device_wiped` and may still acknowledge its wipe. A live ticket made before
   the freeze opens no socket after it.
2. **Its open sockets are told.** A new freeze sends `{"type": "account_frozen"}` to
   every open live socket of the account, whatever its query, and closes them.
3. **Nothing reaches it.** Every request by which someone else reaches the account is
   refused with `403` `{"error": "account_frozen", "account_id": "<the frozen id>"}`
   before anything is stored or anyone is pushed — the same routes as a
   [block](#blocking) refuses (messages of every payload kind, delegated envelopes,
   files, contact requests, calls, a bot's banners, thread summaries and Mini Apps),
   plus a person's events to a frozen bot's Mini App and the operator's
   `POST /v1/admin/messages/send`. The check comes right before the block check, so a
   frozen recipient answers `account_frozen` even to an account it blocks.
   `POST /v1/bot-api/broadcast` skips a frozen subscriber and lists it under
   `"frozen": ["<id>"]`; in [We](#we) the copy for a frozen member is refused with
   `"account_frozen"` in `rejected`, and a frozen member is never in
   `missing_account_ids`.
4. **Its push tokens are not used**: no message, call or VoIP push goes to its devices.
   They stay, so the unfreeze needs nothing new; a [wipe](#remote-wipe) signal still
   goes (a wipe outranks a freeze).
5. **The invitations it issued stop working**: its [contact bundles](#contact-bundle-invites)
   read `404` like expired ones, and their codes accept no contact request at once.
6. **Others see it.** [`GET /v1/accounts/{id}`](#registration), every
   [roster](#roster) entry and the [We](#we) member list carry `"frozen": true` (the
   field is left out otherwise), so clients mark the contact (docs/client.md "Frozen
   accounts").
7. **Its data stays**: history, files, contacts, subscriptions, blocks, pending
   deliveries, devices and tokens are untouched. Its devices still go to sleep after
   `TAO_DEVICE_DORMANT_DAYS` like any device nobody uses.

`403 account_frozen` is final: clients do not retry it. A client tells the two cases
apart by `account_id` — its own account is frozen (the full-screen notice of
docs/client.md), or the account it reached is (the message is not delivered). The
[Python bot library](python-bot-library.md) stops the bot on its own account's freeze, as
on a wipe, and does not retry a send to a frozen account.

**Unfreezing** gives everything back as it was: requests are accepted again, the sockets
reconnect, pushes resume and the bundles stand again. Nothing is replayed: what was
refused while the account was frozen is gone, and its senders were told so.

**It is not a deletion.** [Deleting the account](#deleting-an-account) stays separate and
works on a frozen account too (by the admin; the account itself cannot sign it).

**Reports.** `report.resolve` (and `POST /v1/server-admin/reports/{id}/resolve`) may
carry `"action": "frozen"`: the broker freezes the reported account as
`account.freeze` does — refused the same way, and then the report stays as it was —
and records the action in the report's `resolution_action`, so the queue shows it. A
resolved report keeps its note and time and gains the action. Every report shows the
reported account's current state in `reported.frozen` ([Reports](#reports)).

Schema 29: `accounts.frozen_at` (Unix ms, `NULL` while not frozen) and
`accounts.frozen_by` (the admin account that froze it, `NULL` for the operator's token),
migration `0029_account_freeze.sql`; `reports.resolution_action` (`'frozen'` or `NULL`),
`0029_report_resolution_action.sql`, a file of its own because a database older than
schema 27 gets `reports` from `schema.sql`.

## Roster

The roster is signed account-level client state stored on the server. It is the
canonical contact list for all devices using the same account. Message bodies
remain encrypted; roster entries store only contact account ids, an optional
local display-name override, and a contact kind.

- `GET /v1/roster` returns the signed account's roster.
- `PUT /v1/roster/{contact_account_id}` creates or replaces one roster entry.
- `DELETE /v1/roster/{contact_account_id}` removes one roster entry.

Removal is a tombstone, not a row delete. The entry is soft-deleted so every
device signed into the account learns about the removal from the `removed` list
in the roster response, instead of silently re-uploading the contact and undoing
it. A later `PUT` for the same contact clears the tombstone.

Removal also drops the owner's per-chat state for that peer: pinned messages,
thread summaries, and the chat banner. Stored account history is deliberately
kept, so re-adding the contact restores the conversation. Subscriptions are not
touched either: removing a contact is not a block.

Upsert request:

```json
{
  "display_name": "Echo",
  "kind": "bot"
}
```

`display_name` is optional. Omit it or send an empty string to use the contact's
public profile display name. `kind` is optional; valid values are `person` and
`bot`. A client that does not know the contact's kind (one discovered through an
incoming message or a contact bundle) should omit it rather than guess: a
missing `kind` keeps the stored one, and a new entry defaults to `person` —
except for the broker's own [server-trusted bots](#bot-api-server-trusted-bots),
which it knows to be bots, so a missing `kind` stores `bot` for them. An explicit
`kind` is stored as sent. The broker cannot tell an assertion from a guess, so
for a server-trusted bot any later upsert without `kind` stores `bot` again,
whatever was stored before; the response always carries the stored `kind`. A
contact that [declared itself a bot](#declaring-a-bot) is reported as `bot` in
every roster regardless of what is stored.

Roster response:

```json
{
  "contacts": [
    {
      "account_id": "base62",
      "display_name": "Echo",
      "profile_display_name": "Echo Bot",
      "roster_display_name": "Echo",
      "avatar": {
        "kind": "image",
        "filename": "avatar.png",
        "mime_type": "image/png",
        "data": "base64url"
      },
      "signing_public_key": "base64url",
      "encryption_public_key": "base64url",
      "active_device_ids": ["echo-bot-device"],
      "kind": "bot",
      "accepts_calls": true,
      "notification_sound": "rise",
      "created_at": 1790000000000,
      "updated_at": 1790000100000
    }
  ],
  "removed": [
    {
      "account_id": "base62",
      "removed_at": 1790000200000
    }
  ]
}
```

`display_name` is the effective UI name: the roster override first, then the
contact's public profile display name. `profile_display_name` and
`roster_display_name` let clients distinguish those sources if they need to.
`accepts_calls` is present, and true, only for a contact that
[takes calls](#accepts-calls); `frozen` likewise, only for a contact the server admin
[froze](#frozen-accounts).

`removed` lists the contacts this account deleted on some device. Clients must
drop those contacts from the local cache and must not re-upload them. Older
brokers omit the field; clients should treat a missing `removed` as empty.

Delete response:

```json
{
  "account_id": "base62",
  "removed": true,
  "removed_at": 1790000200000
}
```

`removed` is `false` when there was no live roster entry to remove; the tombstone
is recorded either way, so the call is idempotent. It also succeeds when the
contact account no longer exists on the broker, so a client can always drop its
local copy. Removing your own account id is a `400`.

Clients should treat the server roster as canonical after startup. A client with
old local-only contacts should first pull `/v1/roster`, apply both the contacts
and the `removed` tombstones to its local cache, and only then upload the
remaining local-only contacts. Pulling before pushing matters: a push that runs
first would re-create a contact another device deliberately removed.

## Contact Bundle Invites

Contact bundles are server-hosted short links meant to be shown as a [Baukode](#baukode) and
scanned. They do not accept subscriptions by themselves. A client scans or opens a bundle,
shows the contact list, and then sends normal subscription requests for the
selected accounts, each naming the bundle's code (`bundle_code`): for the
account that **issued** the bundle the broker accepts the request at once, so one
scan is enough to start talking in both directions; for the other accounts a
bundle lists, the request waits for their answer as before. A bundle whose
`qr_payload` somebody shows is therefore a standing invitation to reach its
issuer — anyone holding the code can add themselves as that account's contact
until the bundle expires; the issuer can remove or revoke the contact afterwards.

Create a bundle with a signed request:

```text
POST /v1/contact-bundles
```

```json
{
  "title": "Family",
  "account_ids": ["base62-account-id", "another-base62-account-id"],
  "expires_at": 1790600000000
}
```

`title` and `expires_at` are optional. The server validates that every account
exists, removes duplicate account ids while preserving first-seen order, stores
the bundle, and returns:

```json
{
  "code": "short-code",
  "title": "Family",
  "issuer_account_id": "creator-account-id",
  "created_at": 1790000000000,
  "expires_at": 1790600000000,
  "contacts": [
    {
      "account_id": "base62-account-id",
      "display_name": "Alice",
      "avatar": {
        "kind": "image",
        "filename": "avatar.png",
        "mime_type": "image/png",
        "data": "base64url"
      },
      "signing_public_key": "base64url",
      "encryption_public_key": "base64url"
    }
  ],
  "short_path": "/v1/contact-bundles/short-code",
  "bundle_url": "/v1/contact-bundles/short-code",
  "qr_payload": "taos://contact-bundle/short-code"
}
```

`qr_payload` is the link to show, as a Baukode of kind *contact*; the field keeps the name it had when
the link was drawn as a QR code.

Resolve a bundle without a signature:

```text
GET /v1/contact-bundles/{code}
```

Expired or unknown bundles return `404`.

## Messages

`POST /v1/messages` accepts an encrypted envelope:

```json
{
  "version": "v2",
  "message_id": "uuid",
  "sender_account_id": "base62",
  "sender_device_id": "device",
  "recipient_account_id": "base62",
  "sent_at": 1790000000000,
  "nonce": "base64url",
  "ciphertext": "base64url",
  "envelope_signature": "base64url",
  "push_behavior": "notify",
  "push_image_url": "https://example.com/generated.png"
}
```

`version` is `"v2"` on every envelope anyone sends (schema 30, [Envelope v2](#envelope-v2));
an envelope without it is a stored **v1** envelope from before the switch, which is
read and never sent ([Envelope v1, read only](#envelope-v1-read-only)).

The envelope signature covers `canonical_message`:

```text
tao-silence:message:v2
message-id:{message_id}
sender-account-id:{sender_account_id}
sender-device-id:{sender_device_id}
recipient-account-id:{recipient_account_id}
chat-id:{chat_id}
sent-at:{sent_at}
nonce:{nonce}
ciphertext:{ciphertext}
```

The first line names the envelope's version, so the version is signed too: an envelope
whose `version` was removed or changed no longer verifies. `chat-id` is the chat the
copy belongs to — empty for a direct message (no `chat_id`, or an empty one), `we` for a
copy in [We](#we-the-servers-shared-chat), later a group's id — so the sender signs it
and the broker cannot move a copy between chats. A v1 envelope's canon has no `chat-id`
line and `tao-silence:message:v1` on its first line:

```text
tao-silence:message:v1
message-id:{message_id}
sender-account-id:{sender_account_id}
sender-device-id:{sender_device_id}
recipient-account-id:{recipient_account_id}
sent-at:{sent_at}
nonce:{nonce}
ciphertext:{ciphertext}
```

The broker verifies this signature at `POST /v1/messages`, and so does every
receiving client before it decrypts (`docs/client.md` "Message authenticity"):
the signer is `delegated_by` when present, else `sender_account_id`; the key
the client holds for that account must hash to its account id, and the
signature must verify under it. Nothing the broker adds (`server_sequence`,
`delegated_by`, push hints, deletion keys) is signed, so a client never trusts those
fields for anything the sender is accountable for. `chat_id` is the sender's and signed
on a v2 envelope; on a stored v1 one it was the broker's, unsigned.

<a id="envelope-v2"></a>
### Envelope v2 (schema 30)

Envelope v2 binds the ciphertext to its envelope and pads what it seals. It replaced v1
on **one day for everyone** (a flag day, 2026-11): the broker, the bot library and all
four clients switched together. From then on:

- every sender — the clients, the bot library, server-trusted bots, the broker's own
  sends — seals and signs **v2 only**; nothing sends v1;
- the broker accepts only v2: an envelope without `"version": "v2"` on any route that
  takes one (`/v1/messages`, `/v1/saved-messages`, `/v1/delegated-messages`,
  `/v1/we/messages`, a call's invite, a bot's banner, admin sends) is `400`
  `{"error": "envelope_v2_required"}`, before its signature is checked;
- the envelope's `chat_id` must be the route's: none (or empty) on every direct route,
  `we` on each copy of `/v1/we/messages`; anything else is `400`
  `{"error": "chat_id_mismatch"}`. The broker no longer drops or sets a sender's
  `chat_id`: it is signed, stored and handed out as it came;
- a client or bot that has not been updated cannot send, and drops what it receives
  (its v1 signature check fails) until it updates — accepted for the flag day;
- envelopes stored before the switch stay v1 and stay readable
  ([Envelope v1, read only](#envelope-v1-read-only)).

Brokers with v2 list the capability `envelope-v2`. Nobody waits for it: there is no
broker that takes both.

**Sealing.** The sender holds the recipient's X25519 `encryption_public_key` (`rpk`,
32 bytes) and fills in the envelope's header first — `message_id`, the two account
ids, `sender_device_id`, `chat_id` for a copy in a chat, `sent_at` and a random 12-byte
`nonce` — since the header is what the ciphertext is bound to:

```text
e, epk     = a new X25519 key pair for this one envelope
secret     = X25519(e, rpk)
message_key = HKDF-SHA256(ikm = secret, salt = empty,
                          info = UTF-8("tao-silence:message:v2") || epk || rpk, length = 32)
aad        = UTF-8 of canonical_message up to and including its nonce line:
             "tao-silence:message:v2\nmessage-id:…\nsender-account-id:…\nsender-device-id:…\n
              recipient-account-id:…\nchat-id:…\nsent-at:…\nnonce:…"   (no trailing newline)
padded     = plaintext || 0x80 || 0x00 …           (see Padding)
sealed     = ChaCha20-Poly1305(message_key, nonce, padded, aad)   = ciphertext || 16-byte tag
ciphertext = base64url(JSON {"ephemeral_public_key": base64url(epk), "ciphertext": base64url(sealed)})
```

Then it signs `canonical_message`. `epk` and `rpk` are the raw 32-byte keys, so the key
is bound to the pair it was made for; the AAD binds the sealed bytes to this envelope's
id, sender, sending device, recipient, chat, time and nonce, so a ciphertext moved into
another envelope does not open even if someone could sign that envelope. The `ciphertext`
field's JSON is opaque to everyone but the recipient (any key order, as long as it is the
bytes that were signed).

**Opening.** The recipient checks the signature first (`docs/client.md` "Message
authenticity"), derives `message_key` the same way from its own private key, the
envelope's `epk` and its own public key, rebuilds `aad` from the envelope's own fields,
opens `sealed`, and removes the padding. Anything that fails — the tag, a missing
`0x80` marker — means the envelope does not open; clients treat it as they treat any
envelope that does not open.

**Padding.** Before sealing, the plaintext gets a `0x80` byte and as many `0x00` bytes
as fill it to the smallest bucket that holds plaintext and marker: **256 B, 1 KiB,
4 KiB**, and past 4 KiB the next multiple of 4 KiB. An empty plaintext pads to 256 B; a
255-byte one to 256 B; a 256-byte one to 1 KiB; a 4096-byte one to 8 KiB. Opening strips
the trailing `0x00` bytes and then exactly one `0x80`; a reader does not check which
bucket the length is. The broker sees one of a few lengths for every short message,
not its length to the byte.

**Vectors.** `Bot/tests/envelope_vectors.json` `envelope_v2` (a copy is
`Client/tao-core/tests/vectors/`): six envelopes alice sealed for bob with fixed
ephemeral keys and nonces, one of them a copy in We — the plaintext, its padded length,
the AAD, the HKDF info, the message key and the sealed bytes, each to reproduce byte for
byte; the padding table; six envelopes whose signature holds but which must not open (a
header field or the chat changed and signed again, no padding marker, v1 sealing inside a
v2 envelope); and six signature forgeries (version removed, an unknown version, the v1
canon, mallory's key, a We copy's `chat_id` taken off, a direct message relabelled
`we`). The bot library, tao-core (Android and Windows), Swift and the broker run them.

<a id="envelope-v1-read-only"></a>
### Envelope v1, read only

An envelope without `version` was sealed and signed before the flag day. Readers still
open it — the broker's history, Saved Messages, a new device after a transfer, a
report about an old message all hand them out — and nothing writes one. Reading them
stays allowed for good: they are people's history.

**Where a v1 envelope is taken**. Only from a stored page — a history
page, `history/around`, Saved Messages, a report, a bot's chat banner — and only when its
signed `sent_at` (in ms; an old client's seconds scaled, [Timestamp units](#timestamp-units-and-legacy-messages))
is before **2026-11-11T00:00:00Z** (`1794355200000`, the day after the flag day). From
the inbox, the live socket, a push or a call's invite a v1 envelope is never taken; it
fails like a bad signature, before any key is looked at — acknowledged and dropped (inbox)
or skipped (history), with the Activity-log line of `docs/client.md` "Message
authenticity" (reasons "a v1 envelope is read from history only", "a v1 envelope sent
after the flag day (2026-11-11)"). The bot library drops it the same way. The broker
never queues one: besides refusing it on every send route (`400 envelope_v2_required`),
it skips stored v1 rows (`envelope_version` NULL) when a waking device is queued what it
missed; history hands them out as before. The rule is `envelope_v1_problem` in tao-core and
the bot library, `TaoEnvelopeVerification.v1Problem` in Swift and Kotlin.

Its rules:

- the canon is the v1 one above (no `chat-id` line), and it is checked like any other (`docs/client.md` "Message authenticity"): a v1 envelope opens
  only if its signature holds, so the broker cannot pass off anything as v1;
- `message_key` = HKDF-SHA256(ikm = X25519 secret, salt empty, info
  `tao-silence-message-v1`, 32 bytes) — no keys in `info`;
- ChaCha20-Poly1305 with **no AAD**, and **no padding** to remove.

An envelope with any other `version` (`"v3"`, `"v1"` spelled out) is not verified: it is
treated as a failed signature. The `message_key` vector in `Bot/tests/envelope_vectors.json`
is a v1 envelope, and every implementation keeps a test that opens it.

A **self-sync** envelope — one whose `sender_account_id` equals its
`recipient_account_id` — is never announced, whatever `push_behavior` says: the
author's other devices receive the copy so they can show it, but none of them
alerts its owner about a message, reaction or edit that owner has just made.
Clients should also send those copies with `push_behavior: "suppress"`, so an
older broker stops too.

`push_behavior` is an optional unsigned delivery hint. Omit it or set it to
`notify` for the normal behavior: live delivery plus push eligibility (an APNs
alert or an FCM wake-up) for offline devices with push tokens. The server pushes
at most once per recipient device and sender every 3 seconds
(`TAO_PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS`; `0` pushes every message). A
message inside that window is not dropped. The newest one is held and pushed when
the window ends, quietly (an APNs alert without a sound), as an update of the
alert that opened the window. So a burst alerts once, and its last message is
always announced. Set it to `suppress` when an accepted envelope should still be
stored, delivered live, and returned from inbox/history, but must not create a
push. Clients send reactions, edits, read receipts, profile updates and deletes
that way (docs/client.md "Notifications"). A notifying one would alert as `New
message` and open the sender's window for nothing. The broker never looks at the
plaintext's kind to decide: an envelope without the hint is pushed whatever it
carries, so the sender sets `suppress` on everything but a message itself —
reactions, edits, read receipts, profile updates, deletes, file grants, and a
stream's anchor and deltas. The bot library does this by default, for key-file and
server-trusted bots alike (docs/python-bot-library.md "Silent by default"). The
hint is intentionally outside `canonical_message`, so existing message signatures
stay compatible.

`push_preview` is **retired** (schema 27). It used to carry the first 180 characters
of a message in the clear, for the push to show; the broker stored it with the
envelope and showed it to the operator. A broker now accepts the field from older
senders and discards it: it is not stored (the column stays `NULL`; migration 27 sets
it to `NULL` in every stored envelope), not pushed, and not returned by any route,
`GET /v1/admin/messages` included. Clients and the bot library stop sending it. A
push carries no text of the message ([What a push carries](#what-a-push-carries)): the
receiving device fetches and decrypts the message and writes the notification itself
(docs/client.md "Notifications").

`push_image_url` is optional unsigned notification metadata for rich APNs
previews. When present, the iOS notification service extension downloads that
public URL and attaches it to the notification. It is outside
`canonical_message`; send it only for images that are acceptable to expose to the
push delivery path. **Only a [server-trusted bot](#bot-api-server-trusted-bots)'s is kept**
(December 2026): the phone fetches the picture by itself, unasked, so a picture from
anybody else — a person, an end-to-end bot — would tell that sender when and from where
the phone woke. The broker still checks it as below, then drops it: it is not stored, not
in the live frame, not in the push. Nothing is refused, so older senders keep working. It must be an `https://` URL with a host and without
credentials, at most 2048 bytes: anything else is `400` (`push image URL must be
an https:// URL`), since the extension fetches it off the device without asking
anyone; the extension itself fetches https only, and no picture over 10 MiB. The
encrypted chat payload should still carry the inline `image` attachment when the
image must render in the conversation.

An APNs alert asks for the sender's [notification sound](#notification-sounds),
`tao-<id>.caf` (`tao-family.caf`, `tao-rise.caf`, …), except the quiet push for the
newest message of a burst, which asks for none. Both Apple apps ship every sound under
those names; an app without the file plays the system's default sound.

`client_message_id`, `target_client_message_id` and `thread_root_id` are optional
unsigned **deletion keys** (schema **22**), outside `canonical_message` like
`push_behavior`. They let the broker find every stored copy of a message, and of the
thread it starts, when someone deletes it ([Deleting Messages](#deleting-messages)):

- an envelope whose payload is a `tao-silence-message` with a `client_message_id`
  carries that same id as `client_message_id`: the real message, its self-sync copy,
  a Saved message and every We copy; when the payload is a thread reply it also
  carries the payload's `thread_root_id` as `thread_root_id`;
- a `tao-silence-reaction`, `tao-silence-edit`, `tao-silence-stream` or
  `tao-silence-location` envelope carries the payload's `target_client_message_id` as
  `target_client_message_id`;
- nothing else carries them: not `tao-silence-delete`, read receipts, secret requests
  or legacy text.

Each is 1 to 128 characters of `[A-Za-z0-9._:-]`; any other value is `400`.
`thread_root_id` is stored in `encrypted_messages.thread_root_id`, indexed like the
others. Every
envelope route accepts them (`/v1/messages`, `/v1/saved-messages`,
`/v1/delegated-messages`, `/v1/we/messages`, admin send), and server-trusted bot
sends set them from the plaintext. Brokers store them in
`encrypted_messages.client_message_id` / `target_client_message_id` (both indexed)
and never echo them on delivery; clients must not rely on them. They tell the
broker which envelopes belong to one logical message and which ones react to or
change it; that is all they reveal, and the ids are random.

`supersede` (schema 31) is an unsigned hint that an envelope replaces the earlier ones of
its kind: `"location"` on each `update` of a [live location](#live-locations), and no other
value yet (anything else is `400`). It needs a `target_client_message_id` (`400`
without one). When the broker stores such an envelope it deletes, in the same
transaction, every envelope stored before it with the same `sender_account_id`,
`recipient_account_id`, chat, `target_client_message_id` and `supersede`, with their
pending deliveries: a device that was offline then receives only the newest one, and
history keeps one update per share however long it ran. Reactions, edits and the
`stopped` of the same message carry no `supersede` and are never taken. It is stored in
`encrypted_messages.supersede` and never echoed; brokers with it list the capability
`supersede`. A broker without it ignores the field and keeps every update.

`file_ids` (schema 27) is one more unsigned hint of the same kind: the ids of the
[encrypted files](#opaque-file-transport) the payload's attachments point at (their
`blob.file_id`, or every part's for a file [in parts](#big-files-in-parts)), 1 to 32
ids of exactly 32 lowercase hex digits; anything else is `400`.
Every envelope whose payload carries such attachments sends it — the real message, its
self-sync copy, a Saved message, every We copy — and nothing else does. The broker
records each id it stores a file for in `encrypted_file_refs (file_id, message_id)`,
silently skips ids it has no file for, and never echoes them. It is what lets the
broker tell a file nobody points at any more ([Orphan files](#orphan-files)); it reveals
which envelope carries which file, which the broker could already guess from sizes and
times.

> **Exception — server-trusted bots.** Messages to or from a bot created through
> the [Bot API](#bot-api-server-trusted-bots) are *not* end-to-end encrypted: the
> server holds the bot's private keys and encrypts, signs, and decrypts on the
> bot's behalf. On the wire a bot's envelope is byte-identical to a human's (so
> existing clients render it unchanged), but the server can read bot chat
> plaintext. Human-to-human chats are unaffected — the server still only verifies
> their signatures and never holds their private keys.

The server stores the envelope once and creates pending deliveries for every
active device on the recipient account. It adds an unsigned, broker-attested
`server_sequence` to send responses and delivered/history envelopes; clients use
that stable acceptance order instead of comparing device clocks. For same-account
self-sync messages, the server omits the sending `sender_device_id` from the
delivery fanout because the sending client already has the local outgoing copy.

The decrypted plaintext is client-owned. Legacy text messages are raw UTF-8
bytes. Messages with attachments or multi-device self-sync metadata use this
JSON payload before encryption:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "text": "optional caption",
  "attachments": [
    {
      "kind": "image",
      "filename": "photo.png",
      "mime_type": "image/png",
      "data": "base64url"
    },
    {
      "kind": "audio",
      "filename": "voice.m4a",
      "mime_type": "audio/mp4",
      "data": "base64url",
      "description": "optional transcript"
    },
    {
      "kind": "file",
      "filename": "report.pdf",
      "mime_type": "application/pdf",
      "document_type": "com.adobe.pdf",
      "data": "base64url"
    }
  ],
  "button": {
    "title": "Yes",
    "chat_text": "Yes",
    "message_text": "yes"
  },
  "forwarded_from": {
    "account_id": "base62 account id of the first author",
    "display_name": "Mom"
  },
  "thread_root_id": "the root's client_message_id, else its transport message id",
  "reply_to": {
    "message_id": "the quoted message's client_message_id, else its transport message id",
    "author_account_id": "base62 account id of who wrote it",
    "text": "the start of its text, at most 200 characters",
    "media": "image | video | audio | file | location | contact"
  },
  "sync_recipient_account_id": "base62 account id this outgoing copy belongs to",
  "sync_server_sequence": 41,
  "quiet": true,
  "origin": {"surface": "browser", "label": "Chrome · macOS"}
}
```

A message can also carry a call: `call` (a [call record](#the-call-in-the-chat)),
`in_call` (a [message sent into a call](#messages-in-a-call)) or `call_summary` (a
bot's [summary of a call](#the-call-summary)).

The broker does not parse this payload. It only receives the encrypted envelope.
For legacy inline attachments, `POST /v1/messages`, `POST /v1/delegated-messages`,
`POST /v1/saved-messages` and `POST /v1/bot-api/messages` accept request bodies up
to **32 MiB** (`413` beyond; they used to take any size, which let one account
hand the broker a body it had to hold whole in memory). `/v1/files` and
`/v1/files/raw/{recipient}` have their own bounded encrypted-upload limits below,
and carry anything bigger; other routes reject bodies over 6 MiB with `413`. Lazy
encrypted attachments are optional and do not change the signed envelope or
inline history format.

Clients that want sent messages to appear on sibling devices send the real
message to the contact, then send a second envelope addressed to their own
account and encrypted for their own `encryption_public_key`. That self-sync
plaintext includes `sync_recipient_account_id` so the sibling device can place
the outgoing copy in the original chat.

<a id="what-a-push-carries"></a>
### What a push carries (schema 27)

A push wakes a device and names what happened; it never carries the text of a
message. A push to a token registered with a [push tag](#push-tags) also carries `push_tag`. Every push has a top-level `kind`: `message`, `call` or `wipe`. A device
reads a push without `kind` as `message`.

**A message, APNs.** An alert with `mutable-content`, so the iPhone's notification
service extension runs and replaces it with what it decrypts (docs/client.md
"Notifications"). The alert itself is neutral and localized on the device through
keys both Apple apps ship in their string catalogs: `push.title` ("TaoS") and
`push.new_message` ("New message", ru "Новое сообщение", uk "Нове повідомлення").

```json
{
  "aps": {
    "alert": {"title-loc-key": "push.title", "loc-key": "push.new_message"},
    "mutable-content": 1,
    "category": "taos.message",
    "thread-id": "taos-<sender_account_id> | taos-we | taos-grp_…",
    "sound": "tao-<the sender's notification sound>.caf"
  },
  "kind": "message",
  "message_id": "the envelope's transport message_id",
  "sender_account_id": "base62",
  "sender_device_id": "device",
  "sender_avatar_url": "https://chat.example.org/v1/accounts/<sender>/avatar",
  "image_url": "https://… (the envelope's push_image_url, when it has one)",
  "chat_id": "we | grp_…"
}
```

<a id="push-category"></a>
`category` (December 2026) names the actions of the notification, **Reply** and **Mark as Read**. The
iPhone's extension sets the category itself, from what it decrypted; the Mac has no extension, so the
push must bring it. It is `taos.message`, and absent when the broker already knows that the recipient
could not answer the sender in their direct chat: the sender [blocks](#blocking) the recipient, or
there is no accepted subscription between the two. A copy of a We or group message always has it: only
members get one, and every member may write. The broker cannot tell a secret, or any other kind, from a
message, since the kind is sealed: a client that offers the actions must check again when one is
chosen. System, call and wipe pushes have no `category`. A client that registered no such category
shows the notification as before.

`sound`, `thread-id`, the collapse id, the burst window and the quiet push for the
newest message of a burst are as before ([Messages](#messages)). `sender_avatar_url` is
there only when the sender has an avatar and the broker has a
[public address](#the-brokers-public-address); `image_url` only with a
`push_image_url`, which only a [server-trusted bot](#bot-api-server-trusted-bots) sends ([Messages](#messages));
`chat_id` only for a We or a [group](#group-pushes) copy. There is no
`sender_display_name` and no text: the extension names the sender from the device's own
contacts.

**A message, FCM.** The data message of [Registration](#registration) (`kind`,
`sender_account_id`, `message_id`, `chat_id` for We and groups), with no `preview`, and
`notification_sound`, the sender's [notification sound](#notification-sounds) id, so a
push from somebody not yet in the roster still knocks with the right sound.

**A message in a [muted chat](#muted-chats).** Over APNs, nothing. Over FCM, nothing either,
unless the token was registered with `accepts: ["muted"]` ([Push tags and extra
pushes](#push-tags)): then the same data message with `"muted": "true"` and `priority` `NORMAL`. It is there so
that the app syncs; it shows nothing for it.

**A system message** ([System messages](#system-messages)), `security` ones only.
APNs: a neutral alert the extension words itself, with the default sound:

```json
{
  "aps": {
    "alert": {"title-loc-key": "push.title", "loc-key": "push.system"},
    "mutable-content": 1,
    "sound": "default",
    "thread-id": "taos-system"
  },
  "kind": "system",
  "system_id": 41,
  "code": "device.added"
}
```

`push.system` is "Message from the server" (ru "Сообщение от сервера", uk
"Повідомлення від сервера"). The push carries no parameters: the extension words
the alert from `code` when it knows it, reading the message with
`GET /v1/system-messages?after=<system_id − 1>&limit=1`, else keeps the neutral text.
FCM: a high-priority data message `{"kind": "system", "system_id": "41", "code":
"device.added"}`.

**A call** ([Calls](#calls), "Pushes"). The VoIP push carries the call; the "Incoming call" alert for
an Apple device without a VoIP token has `"kind": "call"`; an FCM token gets a data message when it was
registered with `accepts: ["call"]`.

**A wipe** ([Remote wipe](#remote-wipe)). APNs: an alert with `mutable-content` that
the extension acts on even while the phone is locked, high priority, kept by APNs
for 30 days (`apns-expiration`), collapse id `taos-wipe`, no sound:

```json
{
  "aps": {
    "alert": {"title-loc-key": "push.title", "loc-key": "push.wipe"},
    "mutable-content": 1
  },
  "kind": "wipe",
  "device_id": "the device to erase",
  "by": "admin"
}
```

`push.wipe` is "This device is being erased." (ru "Это устройство стирается.", uk
"Цей пристрій стирається."). FCM: a high-priority data message
`{"kind": "wipe", "device_id": "…", "by": "admin"}` with `ttl` `2419200s` (28 days,
FCM's longest) and `collapse_key` `taos-wipe`. `by` is `admin` or `account`, who
ordered it. A device acts only on a wipe whose `device_id` is its own: a push token can
outlive the install that registered it. Once the order is signed ([Signed
orders](#signed-orders)) both pushes also carry `order` (APNs the object, FCM its JSON text)
and `signing_public_key`, the key that signed it — not the signer's chain, which keeps the
push small; a device that holds that key acts on the push, any other reads the order with
its chain from the broker (`403 device_wiped`).

### Delegated Self-Sync

An account may let one bot write **the account's own side of its chat with that
bot**. A bot that also serves the person somewhere else — a browser extension, a
web dashboard — then posts what the person wrote there into the native clients,
where it reads as the person's own outgoing message: no unread badge, no alert,
no "forwarded" label. The account's private keys never leave its devices.

The account grants and revokes with signed requests from any of its active
devices:

```text
PUT    /v1/delegations/{delegate_account_id}     body {"scope": "self-sync"}
DELETE /v1/delegations/{delegate_account_id}
GET    /v1/delegations
```

```json
{
  "delegations": [
    {"delegate_account_id": "base62", "scope": "self-sync", "created_at": 1790000000000}
  ]
}
```

`PUT` returns the grant and is idempotent. The delegate must be an existing
account with an accepted subscription to the granting account; `self-sync` is the
only scope. `DELETE` returns `204` and stops new delegated envelopes; copies
already delivered stay in history.

The delegate posts with `POST /v1/delegated-messages`, a request signed by the
**delegate's** own account and device, carrying an ordinary envelope where:

- `sender_account_id` and `recipient_account_id` are both the granting account;
- `sender_device_id` is the delegate's signing device (the request's
  `x-tao-device-id`), which must be an active device of the delegate;
- `envelope_signature` is the delegate's Ed25519 signature over the usual
  canonical message;
- the ciphertext is sealed to the granting account's `encryption_public_key`
  like any envelope — sealing needs only the public key.

The broker answers `403 delegation_required` when the account has not granted
this delegate, and `400 invalid_input` when the envelope is not a self-sync of
the granting account. An accepted envelope is stored and delivered exactly like a
self-sync copy — never pushed, fanned out to every active device of the account
(none of them is the sending device), visible in history — and carries the
broker-attested, unsigned field `delegated_by` with the delegate's account id. The
broker returns it on inbox, live, history and admin reads, like
`server_sequence`. A regular `POST /v1/messages` never carries it: the broker drops
any `delegated_by` a sender supplies.

A client that receives an envelope with `delegated_by` treats it as a self-sync
copy **only when its plaintext `sync_recipient_account_id` equals
`delegated_by`** — a delegate can write only into the account's chat with itself —
and, since December 2026, only when the delegate is one the account granted by its
own record (the account setting `self_sync_delegate:<id>`, synced between the
account's devices), the envelope and payload name no shared chat (`chat_id` and
`chat` empty), and the kind is a message, stream, edit or reaction — never
`tao-silence-settings`, a tombstone or any other kind (docs/client.md "Delegated
Self-Sync"). Anything else is acknowledged and discarded. Clients show such a copy's `origin`
(below). Older clients that do not know `delegated_by` still render the copy as an
ordinary outgoing self-sync message.

Attachment `kind` is client-owned. Current clients understand `image`, `audio`,
`video`, and `file`. Audio attachments may include `description`, the
transcript of a voice note: macOS, iOS and Android make it on the device (Speech.framework,
Android's on-device recognizer), and every client, Windows too, shows it next to the audio
play control.

**Several attachments.** `attachments` may hold several entries: a message carries
up to **10** photos, videos and files together, with one `text` as their caption
and at most one `audio` voice note. Clients compose them in one tray and send them
as one message, each file an [encrypted lazy file](#encrypted-attachment-descriptor)
of its own on brokers with `encrypted-files`; the order of the array is the order
they were added. Receivers keep and show every entry — two or more photos and
videos as one album, files as a list — and do not drop the ones past the first of
a kind. The limit is the composers'; a receiver shows a message with more. Clients
released before this change showed only the first photo and the first file of such
a message (the Windows client always showed them all).

File and video attachments may include `document_type`, an Apple Uniform Type
Identifier such as `com.adobe.pdf`, `public.jpeg`, or
`org.openxmlformats.wordprocessingml.document`. Native clients should send it
when the local platform can determine the document type. Receivers must treat it
as optional and continue to use `mime_type` and `filename` for older clients.

**Video attachments.** A `video` attachment is a movie the receiver plays in the
app. Senders make it an MP4 (H.264 video, AAC audio) no larger than 1280 px on its
longer side, re-encoding when the source is bigger or in another format, so that
every client can play it. It has no size limit: one bigger than an encrypted file
goes [in parts](#big-files-in-parts). It always goes as an [encrypted lazy
file](#encrypted-attachment-descriptor) (`blob`) on brokers with `encrypted-files`
— never inline. It may carry, all optional:

```json
{
  "kind": "video",
  "filename": "video.mp4",
  "mime_type": "video/mp4",
  "data": "",
  "blob": {"file_id": "...", "key_b64": "...", "sha256": "...", "size_bytes": 7340032},
  "poster": {"mime_type": "image/jpeg", "data": "base64url"},
  "duration_ms": 12480,
  "width": 1280,
  "height": 720
}
```

- `poster`: the first frame as a JPEG of at most 320 px on the longer side (a few
  tens of KB), inline, so the message shows a picture before anything is
  downloaded.
- `duration_ms`: the length, shown on the poster.
- `width`, `height`: the size as displayed (after rotation), for the bubble's
  aspect ratio.

A receiver shows the poster with a play button and the length, starts downloading
the blob as soon as the message is on screen (the play button becoming the
download's progress meanwhile, [client rules](client.md#attachments)), and plays it
in its media viewer with sound and the usual controls when the person opens it. Without `poster` it shows a dark tile of the same aspect ratio (16:9
when the size is unknown) with the play button. Forwarding copies the attachment
with every field above; the blob itself is re-uploaded for the new recipient, as for
any lazy file, since a file is readable only by its uploader and recipient. A client
that does not know these fields shows a `video` attachment as a file it can open.

`forwarded_from` is present when the message is a forwarded copy. A forward is an
ordinary message — the same text and the same inline attachments — so the field
carries only the attribution: who wrote it first. Clients keep the **first**
author when a copy is forwarded again, rather than naming the last forwarder,
and they prefer their own roster name for `account_id` when they know that
account, falling back to `display_name`. Receivers must treat the whole object as
optional: a client that does not understand it renders a plain message.

<a id="replies"></a>
`reply_to` makes the message a **reply** that quotes an earlier one, as in other
messengers; it is not a [thread](#message-identity) and can be used with or without
one. `message_id` names the quoted message by the id reactions and edits target (its
`client_message_id`, else the transport `message_id` of its envelope), in the same
chat: a direct chat, Saved Messages, We or a group, and inside a thread only a message
of that thread (its root or a reply, with the same `thread_root_id`). The rest is a
snapshot for a receiver that does not hold the quoted message: `author_account_id`,
`text` — its text as the notification text would show it (Markdown stripped,
whitespace collapsed, at most 200 characters, `...` at the cut), absent when it has
none — and `media` — the kind of its first attachment, or `location` / `contact` for
a location or a contact card, absent for plain text. Only `message_id` and
`author_account_id` are required.

A receiver shows the quote from the quoted message it holds — its current text, so an
edit shows — and from the snapshot only when it holds none; a quoted message it knows
was [deleted](#deleting-messages) shows as deleted, never the snapshot. A forwarded copy
drops `reply_to`; an [edit](#reactions-edits-read-receipts-and-streaming) changes the
text and keeps it. A client or bot that does not know the field shows a plain message.

`quiet: true` marks a message the person has already seen somewhere else — a bot
copying into TaoS an answer the person just read in a browser. A client honours it
only on messages from a contact whose roster `kind` is `bot`: the message is shown
as usual but is not counted as unread, not announced or notified, and its audio is
not played automatically. On a streamed message the anchor carries the flag and
its deltas and `done` inherit it. Senders that set `quiet` should also send
`push_behavior: "suppress"` on every envelope of the message, so devices with
older clients get no push either. Absent or `false` means a normal message.

`origin` says where a message was written when that was not this messenger:
`surface` is `browser`, `web` or another short token, and `label` an optional
human description of the device or app (`Chrome · macOS`). Clients show it as a
small caption on the bubble (for example "from the browser"); an unknown
`surface` shows only `label`, or nothing. Both fields are optional and ignored by
clients that predate them.

`button` is present when a client sends a message by pressing a bot-provided
button. `text` then carries the button's `message_text` — what the bot reads —
and clients show the message as `button.chat_text`: on the device that pressed
the button, in the self-sync copy on the account's other devices and in a chat
rebuilt from history alike. A `button` with an empty or missing `chat_text`
shows `text`. Bots can render buttons by returning text with the client button
syntax:

```text
:::[Yes|Yes=>yes] [No|No=>no]
```

Threads are flat. A root message has no `thread_root_id`. Replies inside the
thread name the root by its `client_message_id`, or by the transport
`message_id` of the root envelope when the root has none — the id reactions and
edits target. There are no nested threads.

The server profile is the default source for pseudonyms and avatars in account
lookup and contact bundles. Clients may also exchange the same profile fields in
an encrypted IAM envelope to refresh already-added contacts end to end:

```json
{
  "version": "v1",
  "kind": "tao-silence-iam",
  "display_name": "Alice",
  "avatar": {
    "kind": "image",
    "filename": "avatar.png",
    "mime_type": "image/png",
    "data": "base64url"
  }
}
```

Clients send an IAM payload to person contacts before the first normal message
and broadcast a fresh IAM payload to person contacts after local profile changes.
Bot contacts do not receive automatic IAM payloads. An IAM may also carry
`avatar_video` (`{mime_type, sha256, size_bytes}`, no bytes) when the sender has a
[video avatar](#video-avatars); the receiver fetches the video from the broker. A
client that sends an IAM keeps a contact's avatar when the IAM has none, rather than
clearing it.

### Payload kinds a client does not know

A decrypted payload that is a v1 JSON object (`"version": "v1"`) with a `kind` the
client does not handle is skipped: acknowledged like any delivered message, never
shown as text and never notified. New kinds are added this way (live location, for
one), so an older client stays quiet instead of showing raw JSON. Plaintext that is
not such an object is still shown as text.

## Message Identity

Reactions, edits, read receipts, and streaming all need to point at a logical
message, but the transport `message_id` is per-envelope: the real message to a
contact and its self-sync copy have different transport ids. So a
`tao-silence-message` payload may carry a stable, author-generated
`client_message_id`:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "text": "Hello",
  "client_message_id": "uuid",
  "streaming": false
}
```

The author generates `client_message_id` once and reuses it for the real send
and the self-sync copy, so every device on both sides agrees on the id. When a
payload omits it (plain UTF-8 text, simple captions), clients fall back to the
transport `message_id` as the target id. `streaming` marks a message whose text
is still being filled in by stream deltas (see below).

## Reactions, Edits, Read Receipts, and Streaming

These are ordinary encrypted envelopes with new `kind` values. The broker never
parses them; it stores and delivers them like any message. Senders mark
reactions, edits and read receipts `push_behavior: "suppress"`, so none of them
is announced; a stream announces only its final `done` (below). Clients apply them to
a previously received message identified by `target_client_message_id` (matched
against a stored message's `client_message_id`, or its transport `message_id` as
a fallback). The acting account is the envelope `sender_account_id`.

A reaction toggles one emoji from one account on one message:

```json
{
  "version": "v1",
  "kind": "tao-silence-reaction",
  "target_client_message_id": "uuid",
  "emoji": "👍",
  "action": "add",
  "reacted_at": 1790000000000,
  "thread_root_id": "optional",
  "sync_recipient_account_id": "present only on a self-sync copy"
}
```

`action` is `add` or `remove`. Clients store a set of `(reactor_account_id,
emoji)` pairs per message and render counts grouped by emoji. The author of a
reaction self-syncs a copy (with `sync_recipient_account_id`) so its own sibling
devices show the reaction it made. `reacted_at` is when the user reacted, in
milliseconds ([The order of updates](#the-order-of-updates)).

An edit replaces the text of a message the editor authored:

```json
{
  "version": "v1",
  "kind": "tao-silence-edit",
  "target_client_message_id": "uuid",
  "text": "corrected text",
  "edited_at": 1790000000000,
  "sync_recipient_account_id": "present only on a self-sync copy"
}
```

A recipient applies an edit only when the envelope `sender_account_id` is the
original author of the target message, and only when it is newer than the edit the
message shows ([The order of updates](#the-order-of-updates)). Clients show an
`edited` marker.

A read receipt acknowledges that the reader displayed the author's messages:

```json
{
  "version": "v1",
  "kind": "tao-silence-read",
  "client_message_ids": ["uuid", "uuid"],
  "read_at": 1790000000000
}
```

The reader sends it to the author's account, which marks those messages read and
shows a read indicator. Read receipts are not self-synced; each device tracks
what it has displayed locally.

Streaming delivers a message whose text grows in real time. It is an initial
`tao-silence-message` with `streaming: true`, empty `text`, and a
`client_message_id`, followed by stream deltas that share that id:

```json
{
  "version": "v1",
  "kind": "tao-silence-stream",
  "target_client_message_id": "uuid",
  "delta": "next chunk of text",
  "state": "append",
  "seq": 3,
  "thread_root_id": "optional",
  "sync_recipient_account_id": "present only on a self-sync copy"
}
```

`state` is `append` for incremental chunks; `seq` numbers a stream's deltas from 1
([The order of updates](#the-order-of-updates)). The final envelope uses `state:
"done"`, has no `seq`, and carries the authoritative full `text`:

```json
{
  "version": "v1",
  "kind": "tao-silence-stream",
  "target_client_message_id": "uuid",
  "state": "done",
  "text": "the complete message"
}
```

A receiving client appends each `delta` to the live bubble and, on `done`, clears
the streaming flag and reconciles the text to the canonical `text`. Like an
edit, a stream update applies only to a message whose original author is the
envelope `sender_account_id` (on a self-sync copy, the client's own account), so
a peer cannot stream into someone else's message. A client creates a missing
streamed message only from the peer's own stream, never from a self-sync copy:
the self-synced anchor message creates it first. Senders
batch deltas (the Python library flushes roughly every 48 characters or 180 ms)
so streaming never costs one envelope per token. The LLM bot streams its
OpenRouter completion this way.

Streaming senders should set outer envelope `push_behavior` to `suppress` for
the initial `streaming: true` anchor and every `append` delta, then use
`push_behavior: "notify"` (and, when applicable, `push_image_url`) for the final
`done` envelope. That keeps live clients updated
for every chunk while offline devices receive only one push alert for the
finished message.

### The order of updates

The broker may deliver any stored envelope again, and copies of one message's updates
arrive in any order. A receiver therefore orders the updates to a message itself; the shared vectors are `Bot/tests/update_order_vectors.json`
(run by the bot library's reference implementation, both Apple clients, Android and Windows):

- **The key** of an edit or a reaction is `(t, message_id)`: `t` is the payload's
  `edited_at` or `reacted_at`, else the envelope's signed `sent_at`, normalized to
  milliseconds as above; `message_id` is the envelope's transport id. Keys compare `t`
  first, then `message_id` byte for byte.
- **An edit** applies only when its key is above the key of the edit the message shows;
  an equal or lower key — the same edit delivered again, an older one late — changes
  nothing. The key is stored with the message, in the snapshot.
- **A reaction**: the message keeps, per reactor and emoji, the latest `add` or `remove`
  with its key; an older one changes nothing. A `remove` is kept as a tombstone, so an
  older `add` delivered again does not bring the reaction back.
- **A local change** (the user's own edit or reaction) is keyed by the time its payload
  carries, with an empty `message_id`: the copy of it that comes back is not older, and an
  older one delivered late is.
- **A stream**: deltas with `seq` apply in `seq` order from 1; one whose `seq` was
  applied or is waiting, or whose transport id was seen, is dropped; a gap waits for the
  missing delta (or for `done`, whose `text` is the whole answer). A delta without `seq`
  (an older sender) applies as it arrives, a repeat of its transport id dropped. `done`
  applies once; nothing of the stream applies after it. An edit after `done` follows the
  edit rule. The stream's progress is stored with the message.
- **A deleted message** stays deleted: its tombstone's ids are remembered, so a late or
  repeated copy of the message, or an update to it, does not bring it back
  ([Deleting Messages](#deleting-messages)).

The Python library numbers the deltas of every stream it sends.

## Deleting Messages

Deleting is always for both sides: a deleted message disappears from every device
of both accounts and from the broker. There is no "delete for me". Brokers that
support it list the capability `message-delete` (and `we-files` for We
attachments); clients offer deletion only then. Schema **22**,
`0022_message_delete_keys.sql`, `0022_message_thread_key.sql` and `0022_we_files.sql`
(each guarded by its own column), adds the deletion-key columns on
`encrypted_messages` and `encrypted_files.chat_id`;
`0022_message_delete_indexes.sql` indexes the keys and runs after the column migrations on
every start.

**Who may delete what.** In a direct chat either participant may delete any message
of that chat, theirs or the other's. In Saved Messages the owner deletes anything.
In [We](#we-the-servers-shared-chat) and in a [group](#read-state-and-deleting) a member
deletes only messages they wrote; the request names the chat as `"chat_id": "we"` or
`"chat_id": "grp_…"`.

**A thread goes with its root.** Deleting a message that roots a thread deletes the
whole thread: the root and every reply in it, whoever wrote the replies — in We too,
where the root's author takes everyone's replies with it. Deleting a reply deletes
that reply only.

**1. The tombstone.** The deleting client sends an ordinary encrypted envelope:

```json
{
  "version": "v1",
  "kind": "tao-silence-delete",
  "target_client_message_ids": ["uuid", "uuid"],
  "deleted_at": 1790000000000,
  "chat": "we",
  "sync_recipient_account_id": "present only on a self-sync copy"
}
```

`target_client_message_ids` (1 to 500) name the messages by the same id reactions
and edits target: the `client_message_id`, or the transport `message_id` of a
message that has none. For a thread root the deleting client lists the root and the
replies it knows; every device also takes the replies it has by the rule above. `chat` is present only in We. In a direct chat the tombstone
goes to the peer plus a self-sync copy; in Saved Messages only the self-sync copy
(`sync_recipient_account_id` = the owner); in We one copy per member through
`POST /v1/we/messages`. Every tombstone envelope uses `push_behavior: "suppress"`
and carries no deletion keys, so the broker keeps it: it is how offline devices and
history replay learn of the deletion.

**2. The broker deletes the stored copies.** Then the same client calls, signed by
an active device of its account (a delegate cannot):

```text
POST /v1/messages/delete
```

```json
{
  "peer_account_id": "base62",
  "chat_id": "we",
  "client_message_ids": ["uuid"],
  "message_ids": ["transport id of a message that has no client_message_id"],
  "file_ids": ["0123456789abcdef0123456789abcdef"]
}
```

Name the chat with `peer_account_id` (a direct chat; your own id for Saved Messages)
**or** `chat_id: "we"`. Each list holds at most 500 ids; at least one id is needed.
`file_ids` are the encrypted files ([below](#saved-messages-and-encrypted-lazy-files-schema-16))
the deleted messages referenced.

- **Direct chat** with participants `P = {signer, peer}`: the broker deletes every
  stored envelope with no `chat_id` whose sender and recipient are both in `P` and
  whose `client_message_id` or `target_client_message_id` is in `client_message_ids`
  — the message, both self-sync copies, its reactions, edits and stream chunks — and
  every envelope in `message_ids` that the signer sent or received. The thread goes
  too: envelopes of `P` whose `thread_root_id` is a listed id (the replies), and those
  whose `client_message_id` or `target_client_message_id` is one of those replies'
  ids. A file in `file_ids` is deleted when its owner and recipient are both in `P`.
  The peer's own self-sync copy (peer to peer), which the signer neither sent nor
  received, is taken only when the peer also sent the signer an envelope under the
  same key (the same `client_message_id`, `target_client_message_id` or, for a reply,
  `thread_root_id`): a key names a message of this chat, so knowing the id of the
  peer's message to somebody else deletes nothing.
- **We**: the signer must be a member. For each id in `client_message_ids` whose We
  copies were all sent by the signer, the broker deletes those copies, every We
  envelope whose `target_client_message_id` is that id (anyone's reactions to it),
  and the id's thread: every We envelope whose `thread_root_id` is that id, whoever
  sent it, and every We envelope whose `target_client_message_id` is one of those
  replies' `client_message_id`s (the reactions and edits that target them). A reply's
  copies are found by their transport ids, never by the reply's `client_message_id`,
  which its author chose. An id with a copy from someone else is refused.
  `message_ids` delete only We copies the signer sent. A file in `file_ids` is
  deleted when it is a We file the signer uploaded.
- **One author per id in a shared chat.** `POST /v1/we/messages` and
  `POST /v1/groups/{group_id}/messages` refuse a copy whose `client_message_id`
  already belongs to a message of that chat from another sender, as
  `rejected[].error` `"message id already exists with a different envelope"`, the
  same as a changed copy under a taken transport id. The sender's own retry is
  accepted. Clients use random UUIDs, so an honest client never meets it.
- Deleting an envelope removes its pending deliveries; deleting a file removes its
  bytes, its row and its readers. Pins that pointed at a deleted message are the
  clients' to remove.

```json
{
  "deleted_message_ids": ["transport ids the broker removed"],
  "deleted_file_ids": ["0123456789abcdef0123456789abcdef"],
  "refused_client_message_ids": ["uuid"]
}
```

The call is idempotent: deleting what is already gone answers with empty lists.
`400` for a malformed body, both or neither of `peer_account_id` / `chat_id`, or too
many ids; `403` for We when the signer is not a member. A message sent before
schema 22 has no deletion keys: its copies are found only through `message_ids`, so
the deleting client lists the transport ids it knows, and the other side's self-sync
copy of such an old message stays on the broker (its plaintext is gone from every
device all the same).

**3. Every device applies the tombstone.** A client takes a tombstone the same way
live, from the inbox and from history:

- A direct-chat tombstone belongs to the chat with its sender, or, on a self-sync
  copy, with `sync_recipient_account_id`. It removes the targets **in that chat
  only**, whoever wrote them. A We tombstone (broker `chat_id` and payload `chat`
  both `we`) removes only targets whose author is the tombstone's sender.
- Removing a message removes its bubble, reactions, edits, cached attachment bytes,
  search entry, any pin on it (the client that pinned it calls the pin `DELETE`) and,
  where the platform allows, its notification. Removing a thread root also removes
  every message whose `thread_root_id` is that root — the whole thread, whoever wrote
  the replies (in We as well, once the root's author deleted the root).
- The client remembers each deleted target per chat. A copy of it that arrives
  later (a slow inbox, history replay), a reaction, edit or stream chunk for it, and
  a reply whose `thread_root_id` is a deleted root are acknowledged and dropped, so
  nothing comes back.
- A tombstone naming a message the device never had is remembered all the same.

The deleting client removes the messages locally at once, sends the tombstones and
calls the route; it retries both from its outbox until the broker accepts them.

**Server-trusted bots** delete through `POST /v1/bot-api/messages/delete`, with the
same body and answer: the broker sends the tombstone from the bot to the peer itself,
then deletes the copies. Like every bot route it takes the bot's bearer token, and
only direct chats with the bot's own subscribers.

## Contact Cards

A contact card shares an account in a chat; the recipient adds it with one tap. It
is a `tao-silence-message` with a `contact` object, and an optional `text` comment:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "",
  "contact": {
    "account_id": "base62",
    "display_name": "Assistant",
    "kind": "bot",
    "signing_public_key": "base64url",
    "encryption_public_key": "base64url"
  }
}
```

`account_id`, `signing_public_key` and `encryption_public_key` are required;
`display_name` is the name the sender sees, `kind` is `person` or `bot` when the
sender knows it. A card carries no avatar: the recipient loads it from
`GET /v1/accounts/{account_id}/avatar`. Cards go to direct chats, Saved Messages and
We, and can be forwarded. Its notification reads like "Contact: Assistant".

The recipient shows a card with the avatar, the name and **Message** when the account
is already in its roster (it opens that chat), **Add** when it is not, and nothing to
press when it is the recipient's own account. **Add** reads
`GET /v1/accounts/{account_id}`; when either public key differs from the card's it
adds nothing and says the keys do not match. Otherwise it upserts the roster entry
(with the card's `kind`, when present) and sends `POST /v1/subscriptions/request`,
exactly as adding a contact by id does; a bot then accepts on its own, a person
answers the request.

## Locations

A location shares one point on the map. It is a `tao-silence-message` with a
`location` object:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "📍 50.45010, 30.52410 (±12 m)",
  "location": {
    "latitude": 50.4501,
    "longitude": 30.5241,
    "accuracy_m": 12,
    "captured_at": 1793280000000,
    "title": "Maidan Nezalezhnosti",
    "address": "Khreshchatyk St, Kyiv"
  }
}
```

`latitude` (−90…90) and `longitude` (−180…180) are required, with at most five
decimals (about a metre). `accuracy_m` (metres, ≥ 0), `captured_at` (ms since the
epoch, when the fix was taken) and `title` / `address` (a named place a bot or the
person chose, at most 200 characters each) are optional. A sender rounds to five
decimals; a receiver treats a missing, non-numeric or out-of-range coordinate as no
location at all.

`text` is a fallback line in the sender's language: `📍 {latitude}, {longitude}`
with five decimals, ` (±{accuracy} m)` when the accuracy is known, then the title
and the address on lines of their own. It carries no link. A client that renders
locations does not show it; an older client shows it, and a bot reads the point from
it even before it parses `location`. A location has no caption of its own.

Locations go to direct chats, Saved Messages and We, can be forwarded, reacted to
and answered in a thread like any message; they are not edited. Its notification
reads like "📍 Location" (or the place's title) and never carries coordinates.

A client shows a location as a card: a map of the point with a pin (see
[Maps](#maps)), the title and address when present, and an action that opens the
point in the platform's maps app. Without a map configuration the card shows the
coordinates instead of a map. A location can also be shared for a while, as it moves:
[Live locations](#live-locations).

### Live locations

A live location is a location shared for a fixed time — **15 minutes, 1 hour, 8 hours or
24 hours**, chosen when it starts. There is no "until I stop": every share ends by
itself. It is a location message whose `location` carries `live` (and may carry
`heading_deg` and `speed_mps`), followed by a stream of `tao-silence-location` updates that
move its point, the way a stream's deltas grow a message's text.

The start is an ordinary location message:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "📍 Live location: 50.45010, 30.52410 (±8 m)",
  "location": {
    "latitude": 50.4501,
    "longitude": 30.5241,
    "accuracy_m": 8,
    "captured_at": 1793280000000,
    "heading_deg": 270,
    "speed_mps": 1.3,
    "live": { "until": 1793283600000 }
  }
}
```

- `live.until` (ms since the epoch) is when the share ends: the start's `captured_at`
  plus the chosen period. A receiver never keeps a share live past **24 hours** after
  the start's `captured_at` (the envelope's `sent_at` when there is none), whatever
  `until` says; a `live` that is not an object with a numeric `until` makes the message
  an ordinary location.
- `heading_deg` (0 ≤ h < 360, degrees from north) and `speed_mps` (≥ 0) are optional on
  any location; a receiver drops one that is not valid.
- `text` is the fallback line: `📍 Live location: {latitude}, {longitude}` and
  ` (±{accuracy} m)` when known, in the sender's language. An older client shows it
  and a bot reads the starting point from it.
- The start notifies like any message; its notification reads "📍 Live location" and
  never carries coordinates or an end time.
- A live location goes to a direct chat with a person or a bot only: not to Saved
  Messages, not to We, never as a thread reply. Forwarding one forwards its current
  point as an ordinary location, without `live`.

Each move is a `tao-silence-location` envelope to the same chat:

```json
{
  "version": "v1",
  "kind": "tao-silence-location",
  "target_client_message_id": "uuid of the live location message",
  "seq": 17,
  "state": "update",
  "location": {
    "latitude": 50.4512,
    "longitude": 30.5226,
    "accuracy_m": 10,
    "heading_deg": 265,
    "speed_mps": 1.2,
    "stationary": false,
    "captured_at": 1793280960000
  },
  "sync_recipient_account_id": "present only on a self-sync copy"
}
```

- It applies only to a live location message whose author is the envelope's
  `sender_account_id` (on a self-sync copy, the client's own account), as edits and
  streams do. One for a message the client does not have, or one that is not live, is
  dropped.
- `seq` orders the updates of one share: the sender counts from 1, and a receiver applies
  an `update` only when its `seq` is greater than the last one it applied (history may
  come out of order). The start counts as `seq` 0.
- `state` is `update` (a new point, `location` required: the same fields as a
  location's, with `stationary: true` when the device has stopped moving) or `stopped`
  (the share ends now; `location` optional, the last point when the stopping device has
  one). `stopped` is final whatever its `seq`: it may come from another device of the
  author. After it, or after `live.until`, the message is an ordinary location at its
  last point, marked as ended.
- Senders mark every `tao-silence-location` `push_behavior: "suppress"`: only the start
  notifies.
- An update carries `target_client_message_id` as its deletion key, so deleting the live
  message takes all its updates with it. Each `update` also carries
  `supersede: "location"` ([Messages](#messages)): the broker keeps only the newest update
  of a share, and a device that was offline gets one fresh point instead of a backlog.
  A `stopped` carries no `supersede`, so the last point stays beside it.

**Who sends what.** The phones (iPhone and Android) start a share and send its updates:
when the device has moved at least 25 m (or its accuracy, when that is larger) and 15 s
have passed since the last update, and at least once every 5 minutes while the share
lasts, with `stationary: true` once when it stops moving. The start and the stop are
self-synced like any message; updates are not, so the author's other devices see the
starting point and the share's state, not each move. Any device of the author can stop
the share — the Mac and Windows show the author's own live locations with **Stop** —
and the sharing phone stops when it reads the self-synced `stopped`. A phone that loses
its share (the app was ended, the phone restarted) sends `stopped` when it next runs, if
the share has not ended by then.

**What a receiver shows.** While a share is live: the latest point on the map with a
"live" mark, how long ago it was taken ("updated 2 min ago") and when the share ends; the
card moves as updates come. A share whose latest point is older than 15 minutes and not
`stationary` shows that it has gone quiet. After `until` or `stopped`: the last point,
"Live location ended".

The broker sees that envelopes of one size keep coming from one account to another
under one `target_client_message_id`, so it can tell that a share runs and for how long,
but never where: the points are inside the sealed payload.

## Link Previews

A link preview is the card a client draws under a message for the first link in its
text: the page's title, description and picture, or a YouTube card that plays the video.
**The client that shows the message makes it**, from the link in `text`: it fetches the
page itself when the message is on screen (docs/client.md "Link previews"). Nothing about
the card travels in the message, and the broker takes no part: it never sees which links
are previewed.

Clients make previews only in direct chats (with people and with bots) and Saved
Messages, never in groups or in We, and only while the account's `link_previews`
setting is on ([Account Settings](#account-settings)).

**The sender's flag.** A `tao-silence-message` may carry `"link_preview": false`:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "My page https://example.org/private",
  "link_preview": false
}
```

A client that reads it makes no preview for that message and fetches nothing for its
link. Without the field (or with `true`) the reader's own setting decides. The field
goes in the real message, its self-sync copy and a Saved message; a forward copies it;
an edit (`tao-silence-edit`) does not change it. A client or bot that does not know it
ignores it, as any unknown field.

## Account Settings

A few settings belong to the account, not to one device: a change on one device applies
to all of them. A device sends its account's settings to itself as a
`tao-silence-settings` payload in a self-sync envelope (`sender_account_id` =
`recipient_account_id`, `POST /v1/messages`), which the broker hands to every other
device of the account and never announces ([Messages](#messages), self-sync):

```json
{
  "version": "v1",
  "kind": "tao-silence-settings",
  "settings": {
    "link_previews":  {"value": false, "updated_at": 1794410872882},
    "youtube_in_app": {"value": true,  "updated_at": 1794400000000}
  }
}
```

- Each entry is a key, a JSON `value` and `updated_at` (ms since the epoch, when a person
  last changed it on some device). The keys today:

  | Key | Value | Default | Meaning |
  |---|---|---|---|
  | `link_previews` | boolean | `true` | make [link previews](#link-previews) |
  | `youtube_in_app` | boolean | `true` | play YouTube links in the app's own player |
  | `self_sync_delegate:<account id>` | boolean | `false` | this account granted that bot [delegated self-sync](#delegated-self-sync) (the account's own record; a delegate never writes it) |

- A device sends **every** entry it holds whenever a person changes any of them, the
  entries it does not know included, unchanged; so a newer setting survives an older
  client of the same account.
- A receiver merges entry by entry: an entry replaces the one it holds when its
  `updated_at` is greater, or equal and the envelope's `sender_device_id` sorts after
  the device that set the held one (byte by byte in UTF-8). An `updated_at` must be a
  whole number ≥ 0. A malformed entry (no `updated_at`, a value of the
  wrong type for a known key) is skipped; the others still apply. A setting nobody has
  changed keeps its default.
- A device applies `tao-silence-settings` from history exactly as live ones, whatever
  order they come in: the merge does not depend on order.
- Only a person's change sends one: never a start, a sync or a new device.
- It is not a message: not shown, not counted unread, not notified, carries no deletion
  keys, and goes through the outbox, so a change made offline still arrives. Only an
  envelope of the account to itself is applied; one from anyone else is dropped.
- Clients and bots that do not know the kind skip it
  ([Payload kinds a client does not know](#payload-kinds-a-client-does-not-know)).

A device the account has just arrived on (a new install, a transfer) uses no setting
that guards privacy — today `link_previews` — until it has read the account's history
once: it makes no previews before, so a switch turned off elsewhere is never on for a
moment here. History holds every `tao-silence-settings` the broker keeps; if a history
limit dropped them all, the device starts from the defaults.

Vectors: `Client/tao-core/tests/vectors/link_preview.json` `settings_merge` (a copy is
`Bot/tests/link_preview_vectors.json`).

## Secret Requests

A secret request lets one side ask the peer to type sensitive text (a password,
a card number) that must not end up in the visible chat log. Two payload kinds
implement the flow; the broker stores and delivers both like any envelope.

The request is an ordinary visible message with a stable `request_id`:

```json
{
  "version": "v1",
  "kind": "tao-silence-secret-request",
  "request_id": "uuid",
  "client_message_id": "uuid",
  "prompt": "Enter your card number",
  "placeholder": "0000 0000 0000 0000",
  "sync_recipient_account_id": "present only on a self-sync copy"
}
```

Clients render it as a bubble showing `prompt` plus a button that opens a
secure text input. The requester self-syncs the request like a normal message,
so all of the requester's devices show it. `placeholder` is optional input
hint text. Send it with `push_behavior: "notify"`; the receiver's notification shows
the prompt.

The response carries the entered secret back to the requester:

```json
{
  "version": "v1",
  "kind": "tao-silence-secret-response",
  "request_id": "uuid",
  "text": "the secret value"
}
```

Responses follow stricter rules than any other payload:

- The responder sends the response only to the requester and sends **no
  self-sync copy**: the secret must not reach the responder's other devices.
- `push_behavior` is `"notify"` so an offline requester learns an answer
  arrived; the requester's notification reads "Secret received" — never the
  secret itself.
- Receiving clients never render the response in the chat timeline and never
  persist it in the local message store. They show it once in a transient
  surface (an alert with a copy action) and discard it on dismissal.
- On history replay, clients silently skip secret-response envelopes: the
  server retains the encrypted envelope like any other, but a secret must not
  resurface after an app restart or on a newly added device.
- The responder's client appends no local outgoing bubble for the response
  (the same hidden-send pattern as banner button replies) and remembers the
  answered `request_id` locally so the request button becomes inactive.

Note that "not in the chat log" is a client-side guarantee. The broker keeps
the encrypted response envelope in retained history (it is content-blind),
and for server-trusted bots the server can decrypt bot chat plaintext, so a
secret sent to a bot is readable by the bot's server operator.

<a id="system-messages"></a>
## System messages (schema 37)

What **the server itself** says to an account: that a device joined it, that its keys
were reissued, that a device is being erased or was removed, that someone joined the
server, or the admin's announcement. A system message is not an envelope and not
from an account — there are no keys, no contact, no bot: the broker writes it and
keeps it, so it is neither sealed nor signed, and it never carries anyone's words but
the admin's announcement. Clients trust it as they trust the roster or
`key_rotation_due`: the broker says it about itself. Brokers with system messages
list the capability `system-messages`.

They go to people only: bots (server-trusted or end-to-end) and
[technical accounts](#technical-accounts) get none.

### The messages

```text
GET /v1/system-messages?after=<id>&limit=<n>      (signed, any active device)
```

```json
{
  "messages": [
    {"id": 41, "code": "device.added", "severity": "security",
     "params": {"device_id": "iphone-2", "label": "iPhone"},
     "text": "A new device was connected to your account: iPhone.",
     "created_at_ms": 1795000000000}
  ],
  "has_more": false,
  "read_up_to_id": 40
}
```

Oldest first, after `after` (default 0); `limit` defaults to 100, at most 200. `id`
is one counter for the whole server, so it is also the cursor. `params` is an object,
`{}` when there is nothing. `text` is English, the parameters filled in: what a
client shows for a `code` it does not know. An account keeps its 200 newest; deleting
the account deletes them.

| `code` | To | `severity` | `params` | When |
|---|---|---|---|---|
| `device.added` | the account | security | `device_id`, `label` | a device registers (`POST /v1/devices`) and the account already had an active one; its first device is no news |
| `keys.rotated` | the account | security | `device_id`, `label` of the device that reissued them | [the keys are reissued](#key-rotation) |
| `device.wiped` | the account | security | `device_id`, `label`, `by` (`account` or `admin`) | a [wipe](#remote-wipe) is ordered (once per device) |
| `device.removed` | the account | security | `device_id`, `label`, `by` (`admin`) | the admin [removes a device](#server-admin-accounts-and-devices) |
| `device.signed_out` | the account | security | `device_id`, `label` | a device [signs itself out](#sign-out) and another active one is left |
| `devices.forgotten` | the account | info | `count`, and `devices`: their labels as one text, like `iPhone ×3, Mac` | the broker [forgets devices](#registration) not used for `TAO_DEVICE_FORGET_DAYS` |
| `device.app_lock_off` | the account | security | `device_id`, `label`, `by` (`admin`) | the admin [exempts a device from the app lock](#app-lock-exempt) |
| `device.app_lock_on` | the account | info | `device_id`, `label`, `by` (`admin`) | the admin ends that exemption |
| `chat.muted` | the account | info | `chat_id`, `name` (the group's title or the other account's own name; absent for We), `until_ms` or `forever: true`, `by` (`admin`) | the admin [mutes a chat](#muted-chats) for the account |
| `chat.unmuted` | the account | info | `chat_id`, `name` as above, `by` (`admin`) | the admin ends a mute of the account |
| `account.joined` | the admin | info | `account_id`, `display_name`, and `contact_added: true` when the newcomer is now the admin's contact ([the invitation's creator](#the-invitations-creator-schema-47)) | someone registers with an [invitation](#invites) |
| `admin_token.failures` | the admin | security | `count` | the [operator token](#admin-token) was refused too often (at most once an hour) |
| `announcement` | every person | info | `{}` | the admin's [announcement](#the-admins-announcement); `text` holds its words |

"The admin" is `TAO_ADMIN_ACCOUNT_ID`; without one those messages are not written.
New codes come later without a protocol change: a client shows `text` for those.

### Read

```text
PUT /v1/system-messages/read   {"up_to_id": 41}   ->   {"read_up_to_id": 41}
```

Shared by the account's devices. It only grows, and never past the account's newest
message: a smaller value answers the stored one, a larger one stops at the newest.

### How devices learn of them

- `GET /v1/inbox/{device_id}` carries `"system_revision"`, the account's newest
  message id, once it is above 0. A client reads `GET /v1/system-messages?after=…`
  when it grows.
- A live socket opened with `?system=1` (with `calls=1` and `groups=1` as it likes)
  gets `{"type": "system", "revision": 41}` when it connects (when above 0) and for
  each new message. One that lags skips frames: the next one names a newer revision.
- A `security` message also wakes the account's devices — but the one it is about
  (`params.device_id`: the new device, the one erased, the one that reissued the keys)
  — with a push of `kind` `system` ([What a push carries](#what-a-push-carries-schema-27)).
  `info` messages wake nobody. The message pushes' burst limit does not apply.

A client from before this ignores the inbox field and the frame.

<a id="the-admins-announcement"></a>
### The admin's announcement

```text
POST /v1/server-admin/system-messages   {"text": "…"}   ->   {"sent": 12}
```

Signed by the admin's active device or sent with the operator's token, like the other
[Server Admin](#server-admin) routes. `text` is 1 to 2000 characters after trimming
(`400` otherwise). Every person gets it — not bots, not technical accounts, not
[frozen](#frozen-accounts) accounts — the admin included; `sent` says how many. The
Server Admin app's command form is `{"type": "system.announce", "text": "…"}`.

Schema/user_version **37**, migration `0037_system_messages.sql`, adds the tables
`system_messages` and `system_message_reads` (every statement `IF NOT EXISTS`).

## Inbox and Live Delivery

- `GET /v1/inbox/{device_id}` returns pending deliveries for the signed device,
  and the account's current calls as `calls` when there are any ([Calls](#calls)),
  `read_state_revision` ([Read State](#read-state-schema-24)) and `groups_revision`
  ([Groups](#when-groups-change)) once each is above 0, and `"key_rotation_due": true`
  while the account's keys are due to be reissued ([Key rotation](#key-rotation)); the
  field is absent otherwise. `system_revision` ([System messages](#system-messages))
  and `mutes_revision` ([Muted chats](#muted-chats)) once the account has one.
- `POST /v1/inbox/{device_id}/ack` marks selected message IDs acked for that
  device only.
- `GET /v1/live/{device_id}` upgrades to a signed WebSocket and streams
  envelopes for that device; with `?calls=1` it also streams call changes
  ([Calls](#calls)), with `?groups=1` the account's groups revision
  ([Groups](#when-groups-change)), with `?system=1` the account's
  [system message](#system-messages) revision, with `?mutes=1` its [mutes](#muted-chats) revision; they
  combine (`?calls=1&groups=1&system=1&mutes=1`).
- `GET /v1/history/{device_id}` returns durable account history. The
  `{device_id}` path segment is an active-device authorization guard, not a
  history partition.
- `GET /v1/history/{device_id}/around/{message_id}` returns a chronological
  window centered on one retained transport message, plus server sequence
  metadata for causal replay.
- `GET /v1/roster` returns the shared server-side roster for the signed account.
- `GET /v1/chats/{peer_account_id}/pins` returns the signed account's pinned
  messages for one chat.
- `GET /v1/chats/{bot_account_id}/banner` returns the signed viewer's current
  banner for one bot chat, when present.
- `GET /v1/chats/{peer_account_id}/threads/{thread_root_id}/summary` returns
  the signed account's server-side thread summary, when present.
- `GET /v1/presence/{account_id}` returns online state for an account — only to a
  signer [close to it](#who-sees-an-accounts-devices); anybody else reads it as offline.
- `GET /v1/delegations` lists the bots the signed account lets write its own side
  of their chat ([Delegated Self-Sync](#delegated-self-sync)).

The WebSocket handshake uses the same signed-request headers with an empty body hash.

## History

The broker keeps accepted envelopes after delivery instead of dropping them on
ack, so a device can rebuild conversations on launch and a new device can pull
the backlog. History is account-scoped, not device-scoped. Every envelope
relevant to an account has `recipient_account_id` equal to that account:

- inbound messages from other accounts are addressed to the account.
- same-account self-sync copies of sent messages are also addressed to the
  account.

The current v1 HTTP route is:

```text
GET /v1/history/{device_id}?limit=200&before_sequence=42
```

It is a signed request whose path `{device_id}` must equal `x-tao-device-id`,
and that device must be active for `x-tao-account-id`. After that check, the
server ignores `device_id` for filtering and returns messages where
`recipient_account_id == x-tao-account-id`.

`limit` is clamped to 500 per page. `before_sequence` is the preferred stable
cursor for paging backwards by broker acceptance order. New clients send the
largest supported integer as `before_sequence` on the first page, then use the
returned cursor. The legacy `before` `sent_at` cursor remains supported for older
clients; requests without either cursor retain timestamp ordering. Do not send
both. Sequence-mode responses are newest-first by broker sequence, while legacy
responses are newest-first by `sent_at`. Every response also includes a
`server_sequences` map keyed by `message_id`. Clients should use these values for
replay/display order so rapid self-sync and bot-response pairs keep causal order
even when sender clocks drift:

```json
{
  "messages": [
    { "message_id": "uuid", "sender_account_id": "base62", "...": "envelope fields" }
  ],
  "has_more": true,
  "server_sequences": {
    "uuid": 42
  },
  "next_before_sequence": 42
}
```

When `has_more` is true, clients pass `next_before_sequence` as the next
request's `before_sequence`. This avoids gaps when multiple messages share the
same `sent_at` or sender clocks move backwards.

Clients decrypt each envelope, dedupe against locally known messages by
`client_message_id` (or transport `message_id`), and apply stored reaction, edit,
and stream envelopes the same way as live ones. **By default the broker keeps the
whole history** (`TAO_HISTORY_LIMIT` unset or `0`, since schema 27; it was 5000): this
is a server for a household or a small business, and quotas are left to whoever runs
it. An operator who wants a window sets
`TAO_HISTORY_LIMIT` to a positive number: the broker then retains the most recent that
many ordinary messages per account and prunes the oldest already-delivered envelopes
first, so undelivered messages are never lost to pruning. Saved Messages are excluded
from both this count and pruning.

History is not a roster discovery source. Clients should load the server roster
before hydrating history and only attach historical messages to known roster
contacts. Otherwise a retained old message could recreate a contact the user
deleted on another device.

To jump to a known transport message, use:

```text
GET /v1/history/{device_id}/around/{message_id}?limit=80
```

The route is signed the same way as the normal history route. It returns
messages in chronological order, centered on `message_id` when enough retained
history exists on both sides:

```json
{
  "target_message_id": "uuid",
  "messages": [
    { "message_id": "uuid", "sender_account_id": "base62", "...": "envelope fields" }
  ],
  "has_more_before": true,
  "has_more_after": false,
  "server_sequences": {
    "uuid": 42
  }
}
```

`limit` is clamped to 500. If the target message is not retained for the signed
account, the server returns `404`.

## Chat Metadata

Chat metadata is server-side account state attached to a chat, separate from
encrypted message history. It is signed like other account APIs and requires an
active device plus an accepted chat relationship.

### Pinned Messages

Pins are stored per signed owner account and peer account:

```text
GET    /v1/chats/{peer_account_id}/pins
POST   /v1/chats/{peer_account_id}/pins
DELETE /v1/chats/{peer_account_id}/pins/{pin_id}
```

Create a pin with a logical message reference:

```json
{
  "message_ref": {
    "client_message_id": "stable author id",
    "transport_message_id": "envelope message_id"
  }
}
```

At least one id is required. Clients should send both when both are known:
`client_message_id` lets clients match the logical message across self-sync
copies, while `transport_message_id` lets a client call `history/around` when
the pinned message is not loaded yet.

The response shape is:

```json
{
  "pin_id": "sha256-hex",
  "owner_account_id": "base62",
  "peer_account_id": "base62",
  "message_ref": {
    "client_message_id": "stable author id",
    "transport_message_id": "envelope message_id"
  },
  "pinned_by_device_id": "macbook",
  "pinned_at": 1790000000000
}
```

`GET` wraps the newest-first list as `{ "pins": [...] }`. Creating a duplicate
pin for an overlapping message reference replaces the older pin for that chat.
`DELETE` returns the removed pin, or `404` if the pin does not exist.

### Read State (schema 24)

How far the account has read each chat is account state on the broker, so every
device of the account shows the same unread counts: a chat read on the phone stops
counting as unread on the Mac, and a chat marked unread on the Mac is unread on the
phone. When someone reads is not treated as private: the broker stores it in the
clear. What was read stays encrypted — the broker only learns a position.

A chat's read position is a `server_sequence` (the broker's acceptance order, see
[Messages](#messages)). Everything in the chat at or below it is read: roots,
thread replies and the account's own messages alike. One row per signed account and
chat:

```json
{
  "peer_account_id": "base62 account id, \"we\" for We, or a group's \"grp_…\"",
  "server_sequence": 4211,
  "unread": false,
  "updated_at": 1790000000000,
  "updated_by_device_id": "iphone",
  "revision": 37
}
```

- `server_sequence` only grows. A device that reports a lower position than the
  stored one does not move it back; the response then carries the stored, higher one.
- `unread` is the manual **Mark as Unread** of the chat list. Any report of a read
  position clears it, even one that does not move the position (the chat was opened
  again on some device).
- `revision` is a per-account counter that grows by one with every change of any of
  the account's rows; a write that changes nothing keeps it.

Routes, signed like other account APIs and from an active device:

```text
PUT /v1/chats/{peer_account_id}/read     {"server_sequence": 4211}   read up to 4211
PUT /v1/chats/{peer_account_id}/read     {"unread": true}            marked unread
GET /v1/read-state                        every row of the account
```

`PUT` takes either field (`server_sequence` a non-negative integer, `unread` only
`true`), at least one; with both, the position moves and the chat is still marked
unread. It returns the stored row. `{peer_account_id}` is any account the broker
knows, the account's own (Saved Messages) included, `we`, or a group the account is or
was in (`404 {"error": "group not found"}` otherwise, [Groups](#read-state-and-deleting));
no roster or subscription check is made, so a chat keeps its position when its contact is
removed and added back. An unknown or malformed id gets `404 {"error": "account
not found"}`, as for pins. A bad body gets `400` with the first of these that
applies: "read report must be a JSON object", "server_sequence must be a
non-negative integer" (a JSON integer: not a bool, a float such as `2.0`, or a
string), "unread must be true", "read report needs server_sequence or unread"; a
field set to `null` counts as absent. Clients drop a report the broker refuses and
keep only the ones that could not reach it. `GET`
answers `{"revision": 37, "chats": [row, …]}` (`revision` 0 and no rows when the
account has never written one).

`GET /v1/inbox/{device_id}` adds `read_state_revision`, the account's current
`revision`, whenever it is above 0. A client keeps the last revision it applied and
calls `GET /v1/read-state` when the inbox shows another one, and once after it
starts. An older client ignores the field. The broker advertises `read-state` in the
`GET /v1/server-info` capabilities; clients use these routes only then.

Rows live in `chat_read_state` (schema **24**, migration `0024_chat_read_state.sql`)
and are deleted with their owner account. A row about a peer whose account was
deleted stays, so the owner's `revision` never goes down and a device never misses
a change behind a reused number.

How clients use it (docs/client.md "Unread across devices"):

- **Reading.** When a chat is read on a device (opened, or a new message shows in
  the open chat), the device reports the highest `server_sequence` of the chat's
  messages it holds. Reports are coalesced and retried with the next inbox poll
  while the broker is unreachable.
- **Applying.** For each row, a device counts the chat's incoming messages that
  would be unread (the usual rules: not the account's own, not `quiet`, roots and
  thread replies) with a `server_sequence` above the row's. When that is fewer than
  the device's own count, its count drops to it; at zero the chat's unread anchor,
  thread-reply notices and delivered notifications go too. A row never raises a
  count, except that `unread: true` keeps the chat at one unread at least.
- **Marking unread** on a device reports `{"unread": true}`.

<a id="muted-chats"></a>
### Muted chats (schema 48)

A person mutes one chat for an hour, until morning or forever, and none of their devices announces its
messages. The mute is account state on the broker, like the [read state](#read-state-schema-24), because the
broker is the one that sends the pushes; the person changes it on any device and the server admin in
[Server Admin](#server-admin). Brokers with it list the capability **`chat-mute`**.

```text
GET    /v1/mutes                                              -> {revision, mutes: [mute, …]}
PUT    /v1/chats/{chat_id}/mute     {"until_ms": 1798092000000}  -> {revision, mute}
PUT    /v1/chats/{chat_id}/mute     {"forever": true}            -> {revision, mute}
DELETE /v1/chats/{chat_id}/mute                               -> {revision, mute: null}
```

Signed requests of an active device, for its own account. `chat_id` is the other account's id for a direct
chat, `we`, or a group's `grp_…`. A mute:

```json
{
  "chat_id": "base62 | we | grp_…",
  "until_ms": 1798092000000,
  "forever": false,
  "set_by": "account",
  "set_by_device_id": "anna-iphone",
  "set_at_ms": 1798063200000
}
```

- `until_ms` is absent when `forever` is true. `set_by` is `account` or `admin`; `set_by_device_id` is absent for
  the admin.
- The end is **an absolute time the client computes**: the broker knows no time zone. "For an hour" is now
  and 3 600 000 ms; "until morning" is the next 08:00 of the device's local calendar, today's if it is not 08:00 yet, else
  tomorrow's (built from calendar parts, so that a change of clocks does not move it). "Now" is the server's: the
  device adds its [clock offset](#the-devices-clock).
- **The last word holds**, the person's or the admin's: either replaces or ends what the other set. The same end
  again changes nothing: not the revision, not who set it.
- **A mute ends by itself.** From `until_ms` on the broker announces again and `GET /v1/mutes` leaves the row
  out. That is no change: the revision stays, no frame comes. Every device ends it by its own clock.
- `DELETE` of a chat that is not muted, or that does not exist any more, answers `200` as well.
- `revision` counts the changes of the account's mutes. `GET /v1/inbox/{device_id}` carries it as `mutes_revision`
  once it is above 0; a live socket opened with `?mutes=1` gets `{"type": "mutes", "revision": 4}` when it connects
  (when above 0) and on every change. A client reads `GET /v1/mutes` when the revision differs from the one it applied,
  and replaces its whole list with the answer.

Errors:

| Status | `error` | When |
|---|---|---|
| `400` | `a mute needs until_ms or forever: true` | neither, both, or `forever` not `true` (`null` counts as absent) |
| `400` | `until_ms must be a time in Unix ms` | not a JSON integer |
| `400` | `until_ms must be in the future` | already over (seconds instead of ms, too) |
| `400` | `until_ms must be at most 366 days ahead` | longer is `forever` |
| `400` | `Saved Messages cannot be muted` | the account's own id |
| `400` | `only a person mutes chats` | the account is a bot |
| `404` | `account not found` / `group not found` | an unknown account; a group the account is not and was not in, or none |

**What a mute silences** is the announcement of the chat's messages. The broker asks when a message arrives and
again when it releases one it held in a [burst window](#messages):

- APNs: no push. An iPhone's app then reads the message when it is next open. No part of
  the Apple clients depends on a push to sync.
- FCM: only a token registered with [`accepts: ["muted"]`](#push-tags) is woken, quietly, so that a phone keeps
  collecting its messages in the background. The Android app registers so. Any other token gets nothing, and an
  older Android app is left with its own periodic sync.
- Muted messages have a rate-limit window of their own: the first message after the mute knocks at once.
- Delivery, history, unread counts and the app badge are as without a mute.

**What it never silences:** an incoming [call](#calls), a [system message](#system-messages), a
[wipe](#remote-wipe). Nothing else is known to the broker, and so not excepted:

- A **mention** in a group is inside the ciphertext. The broker cannot tell such a message from another, and there is no
  mention of people in TaoS yet; a muted group is silent whole.
- The **"Missed call" message** the caller's client writes into the chat is an ordinary message, so a muted
  chat does not announce it. The call itself rang.
- A mute is about the chat, not the person: with a direct chat muted, what that person writes in We or in a group is
  announced as ever, and the other way round.

**Privacy.** The broker, and so the server admin, knows which chats an account muted, when and until when, and which of
its devices did it. The other side of the chat is never told, and no other account can ask. Before this the broker knew only that a chat
was read. A person who does not want the server to know turns notifications off on the device instead.

**Server Admin.** The commands of the [Mini App](#server-admin):

```json
{"type":"chat.mute","account_id":"<person account id>","chat_id":"<account id, we or grp_…>","until_ms":1798092000000}
{"type":"chat.mute","account_id":"<person account id>","chat_id":"<account id, we or grp_…>","forever":true}
{"type":"chat.unmute","account_id":"<person account id>","chat_id":"<account id, we or grp_…>"}
```

The rules and errors are those of the routes, and `400` `chat_id must be a chat id` for a missing one. When the command
changed something the person gets the system message `chat.muted` or `chat.unmuted`
([System messages](#system-messages)), which is `info` and wakes nobody. A person's row in the snapshot carries
`mutes`, the mutes in force, latest first, each with `name` (as in the system message, `null` when there is none), and
`group_chats` `[{"chat_id": "grp_…", "title": "Family"}]`, the groups it is in, to choose from. The page
shows **Muted chats** on a person's card only when the broker lists `chat-mute`.

Schema/user_version **48**, migration `0048_chat_mutes.sql`: `chat_mutes (account_id → accounts ON DELETE CASCADE,
chat_id, until_ms NULL for forever, set_by, set_by_device_id, set_at_ms)`, primary key `(account_id, chat_id)`, and
`account_mute_state (account_id, revision)`. A row about an account that is deleted goes with it.

What the clients do: [client.md](client.md).

### Bot Chat Banners

A bot can store one always-visible banner per viewer chat:

```text
GET    /v1/chats/{bot_account_id}/banner
GET    /v1/bot/chats/{viewer_account_id}/banner
PUT    /v1/bot/chats/{viewer_account_id}/banner
DELETE /v1/bot/chats/{viewer_account_id}/banner
```

The viewer route reads the banner for the signed account. The bot routes let the
signed bot read, replace, or clear the banner it owns for one viewer.

`PUT` accepts a complete encrypted `MessageEnvelope`, a [v2](#envelope-v2) one like
every envelope sent. The envelope must be sent
by the signed bot device and addressed to `viewer_account_id`, and it must pass
the normal envelope signature check. A banner stored before schema 30 is a v1
envelope, handed out without `version` and read as one. The response is:

```json
{
  "bot_account_id": "base62",
  "viewer_account_id": "base62",
  "envelope": { "message_id": "uuid", "...": "normal envelope fields" },
  "updated_at": 1790000000000
}
```

`GET` and `DELETE` wrap that object as `{ "banner": ... }`, or return
`{ "banner": null }` when no banner exists.

Banner envelopes are chat metadata, not history entries: storing a banner does
not create inbox rows, live WebSocket deliveries, APNs alerts, or timeline
messages. Clients decrypt and render the envelope in a persistent top surface
for that bot chat. The banner is not a normal bubble: clients should not expose
reply, thread, reaction, edit, or delete actions for it.

Banner plaintext can use the normal client-owned button payload syntax. When a
viewer presses a banner button, clients send a normal encrypted button reply to
the bot, set `push_behavior` to `suppress`, and do not append that press as a
visible local chat bubble. The bot receives it through the ordinary message
handler path and may update the banner in response.

### Thread Summaries (removed in schema 30)

There are none. The routes `/v1/chats/{peer}/threads/{root}/summary` and
`/v1/bot/chats/{owner}/threads/{root}/summary` took a bot's summary of a thread as
**plain text** the broker stored and handed out, while no client showed it; schema 30
removed them with the `thread_summaries` table and everything in it (they now answer
`404`), and the bot library's `set_thread_summary`, `thread_summary` and
`chat.thread_summary()` went with them. Something a bot wants a person to see about a
thread goes in an ordinary sealed message, or in its [banner](#bot-chat-banners).

## Maps

`GET /v1/maps/config` (a [signed request](#signed-requests) from an active device)
tells clients how to draw a map:

```json
{
  "style_url": "https://tiles.stadiamaps.com/styles/alidade_smooth.json?api_key=…",
  "dark_style_url": "https://tiles.stadiamaps.com/styles/alidade_smooth_dark.json?api_key=…"
}
```

Both are [MapLibre style](https://maplibre.org/maplibre-style-spec/) URLs; the
client loads the dark one in a dark appearance. They may carry the map provider's
key, which is why they come from the server and are not built into clients: an
operator sets (and changes) them with `TAO_MAP_STYLE_URL` and the optional
`TAO_MAP_DARK_STYLE_URL` (default: the light one). The server advertises `maps` in
`GET /v1/server-info` capabilities only when `TAO_MAP_STYLE_URL` is set, and answers
`404` otherwise. Clients cache the answer for at most a day, never log the URLs, and
draw no map without them. A client draws only an `https` style with a host, and only the
one its own broker answered (not another server's after a switch); a plain-`http` style
draws no map, and a location card then shows its coordinates.

The server never learns which point is drawn: the client fetches tiles from the map
provider directly, and that provider sees the area being viewed.

## Calls

A call is a voice or [video](#video) conversation between two accounts. The media travels through a
[LiveKit](https://livekit.io) media server (an SFU) that the operator runs next to
the broker. The media itself is end-to-end encrypted: the caller makes a random key,
sends it to the callee inside an ordinary encrypted envelope, and both sides switch
on LiveKit's frame encryption with it. Neither LiveKit nor the broker can hear
or see a call. Both of them see who calls whom, when, for how long and whether with video, and LiveKit sees the
participants' IP addresses.

The broker does three jobs. It keeps the state of each call: ringing, active or
ended. It lets only the two parties into the call's LiveKit room, by issuing room
tokens to them alone. It rings the callee's devices. It never stores a call in
history: a call lives in the broker's memory while it rings and talks, and for a
minute after it ends.

### Configuration

An operator turns calls on with three settings:

| Setting | Meaning |
|---|---|
| `TAO_LIVEKIT_URL` | The URL clients connect to, `wss://…` (or `ws://…` on a test machine) |
| `TAO_LIVEKIT_API_KEY` | The LiveKit API key the broker signs room tokens with |
| `TAO_LIVEKIT_API_SECRET` | Its secret |

All three set: the server adds `calls` and `calls-video` to the `GET /v1/server-info` capabilities.
Otherwise every route below answers `404` (`calls are not configured`). A local
`livekit-server --dev` listens on `ws://127.0.0.1:7880` with key `devkey` and
secret `secret`.

### The invite

The caller makes a call id (a UUID) and a key (32 random bytes, base64url without
padding). It seals them into an ordinary [message envelope](#messages) from its
device to the callee, with this payload:

```json
{
  "version": "v1",
  "kind": "tao-silence-call",
  "call_id": "uuid",
  "media": "audio",
  "key": "base64url of 32 random bytes"
}
```

This invite envelope never goes to `POST /v1/messages`, and the broker never stores
it: it rides in the call. The callee accepts an invite only when the call id inside
it matches the call it came with, and the envelope's sender is the call's caller. So
the broker cannot move a key from one call to another. A client that sees the kind
anywhere else skips it ([Payload kinds a client does not know](#payload-kinds-a-client-does-not-know)).

The LiveKit shared key is the UTF-8 bytes of the `key` string as written: the Swift
SDK's `EncryptionOptions.sharedKey(key)` and Python's
`KeyProviderOptions(shared_key=key.encode())` give the same key. Every participant
uses LiveKit's default frame encryption: AES-GCM, PBKDF2 key derivation, the default
ratchet salt.

`media` is `audio` or `video`, the same as in the start request. A client from before video reads neither value and
answers with voice.

### The call object

The broker describes a call like this:

```json
{
  "call_id": "uuid",
  "media": "audio",
  "state": "ringing",
  "caller_account_id": "base62",
  "caller_device_id": "device",
  "callee_account_id": "base62",
  "created_at_ms": 1793280000000,
  "ring_expires_at_ms": 1793280060000,
  "answered_at_ms": 1793280004000,
  "answered_device_id": "device",
  "ended_at_ms": 1793280208000,
  "end_reason": "hangup",
  "ended_by_account_id": "base62",
  "revision": 17,
  "invite": { "message_id": "…", "…": "the invite envelope" }
}
```

- `state` is `ringing`, `active` or `ended`.
- `ring_expires_at_ms` is present while the call rings. A call nobody answers
  within 60 seconds ends as `missed`.
- `answered_at_ms` and `answered_device_id` are present once a callee device has
  answered. Only that device talks. The callee's other devices stop ringing when they
  see it.
- `ended_at_ms`, `end_reason` and `ended_by_account_id` are present once the call
  has ended. `ended_by_account_id` is absent when the broker ended the call itself:
  `missed`, or an active call that outlived 12 hours.
- `revision` grows with every change the broker makes to any call. A reader that
  has seen revision N of a call ignores an older copy of it.
- `invite` is present only in what the callee account's devices read, and only
  while the call has not ended.
- `media` is `audio` or `video`; an `audio` call becomes `video` once, with its first camera, and stays so.
  `caller_video` and `callee_video` are `true` when that side's device said it can show and send
  video, and absent otherwise ([Video](#video)).

The end reasons:

| `end_reason` | Who | When |
|---|---|---|
| `declined` | callee | refused a ringing call |
| `busy` | callee | a device already in a call refused it automatically |
| `cancelled` | caller | hung up before an answer |
| `missed` | broker | nobody answered in 60 seconds |
| `hangup` | either | ended an answered call |
| `failed` | either | could not connect, or lost the media connection for good |

A party never sends `missed`. The broker reads the other reasons by the call's
state: `hangup` from the caller of a ringing call is `cancelled`, `hangup` from the
callee of a ringing call is `declined`, and `declined`, `busy` or `cancelled` of an
active call is `hangup`.

### Routes

Every route is a [signed request](#signed-requests) from an active device.

```text
POST /v1/calls                     {call_id, media, invite, video?} -> {call, livekit}
POST /v1/calls/{call_id}/answer    {video?}                 -> {call, livekit}
POST /v1/calls/{call_id}/video     {}                       -> {call, livekit, camera_granted}
POST /v1/calls/{call_id}/end       {reason}                 -> {call}
GET  /v1/calls                                              -> {calls: [...]}
```

**`POST /v1/calls`** starts a call. `call_id` is 1 to 128 characters of
`[A-Za-z0-9._:-]`. `invite` is the invite envelope: the broker checks its signature
like `POST /v1/messages` does. Its sender must be the signed account and device, and
its recipient (the callee) another account that has an accepted subscription with
the caller. The broker answers `400` for a malformed request,
`403 subscription_required` without the subscription, `403 blocked` when the callee
[blocks](#blocking) the caller, and `409` when the call id is taken. It does not check
whether the callee is busy: a busy device ends the call itself.

**One ringing call per pair** (schema 27's broker). While a call between the same two
accounts rings — in either direction — a new `POST /v1/calls` (or `/v1/bot-api/calls`)
between them answers `409`
`{"error": "call_already_ringing", "call": {…the ringing call as this side sees it}}`
and pushes nothing, so a caller cannot ring a phone with a stream of VoIP pushes. The
caller's client leaves its room and shows "A call with <name> is already ringing."
(docs/client.md "Strings"); when the ringing call is the other side's, the device rings
for it as usual. An answered call does not count: the busy rule above covers it.

**`POST /v1/calls/{call_id}/answer`** comes from a device of the callee account
while the call rings. The call becomes `active`, answered by that device. Answering
again from the same device returns a fresh token. Another device, or a call that is
no longer ringing, gets `409 call_answered`, and an ended call gets `409 call_ended`
(never `410`, which only ever means that the signing account was deleted).
Only the parties see a call: any other account gets `404`.

**`POST /v1/calls/{call_id}/end`** comes from either party with a reason from the
table, read as described above. Ending an ended call returns it unchanged.

**`GET /v1/calls`** lists the calls of the signed account that ring or talk, and the
ones that ended less than a minute ago, so a device that was away learns how they
ended.

The answer to a start or an answer carries the room:

```json
{
  "call": { "…": "the call object" },
  "livekit": {
    "url": "wss://calls.example.com",
    "room": "call-uuid",
    "identity": "account_id:device_id",
    "token": "a LiveKit access token",
    "expires_at": 1793280600
  }
}
```

The token is a LiveKit access token (an HS256 JWT signed with the API secret). It
grants joining that one room as that identity, subscribing, and publishing the microphone (and
the camera, only as [Video](#video) says; never a screen), and
expires in **60 seconds** (`expires_at`, seconds; 10 minutes before December 2026). It
only has to be valid when the device connects: LiveKit refreshes it for a connected
participant. The caller connects at once and waits in the room. The callee connects
right after answering; a device that needs to join again later answers again (the
same device gets a fresh token). Only the caller's device and the answering device
ever get tokens for a call.

**The room closes with the call** (since December 2026). When a call ends — either party
ends it, it is missed, it runs past 12 hours — the broker deletes its LiveKit room
through the server API (`POST {TAO_LIVEKIT_URL as http(s)}/twirp/livekit.RoomService/DeleteRoom`
`{"room": "call-…"}`, with its own one-minute token for that room, `roomCreate` and
`roomAdmin`), which disconnects whoever is still in it. A call also ends, as `failed` and
by nobody (`ended_by_account_id` absent), when the device that placed or answered it is
erased (a wipe order, by the account or the admin) or removed, and every call of an
account ends when the admin freezes the account or the account is deleted. A failed
`DeleteRoom` is logged and not retried: the room's tokens expire within a minute anyway.
A self-hosted LiveKit does not revoke a token it already issued, so a device that kept an
unused token could still join the closed room within that minute — it would find
nobody there.

<a id="video"></a>
### Video

Brokers whose calls can have video list the capability **`calls-video`** beside `calls`. A client without the
code for it changes nothing and keeps talking.

**Who can.** A device says that it can show and send video with `"video": true`: the caller in
`POST /v1/calls` (with `media: "video"` it is implied), the callee's device in its answer. The call object shows it as
`caller_video` and `callee_video`. Both true: either side may turn its camera on. Otherwise the call is voice, and the
clients offer no camera button.

**The camera is granted per device.** Every token lets its device publish the microphone. The camera is added

- for the caller of a call started with `media: "video"`;
- for the callee's device that answers such a call with `"video": true` (whether its camera then starts is the
  person's choice, not the broker's);
- for a device that asked with `POST /v1/calls/{call_id}/video`.

A screen (`screen_share`, `screen_share_audio`) is granted to nobody.

**`POST /v1/calls/{call_id}/video`** turns a voice call into a video call, or adds the callee's camera to
it. It comes from the caller's device or the device that answered, while the call is `active`, and is about **that device's own camera
only**: the other side gets a call frame with `media: "video"`, keeps its camera off and is offered to turn it on, with its own
request. The broker tells LiveKit at once (`RoomService/UpdateParticipant`, permission
`canPublishSources` `["MICROPHONE", "CAMERA"]`), so the device stays in the room. The answer is

```json
{"call": {"…": "media is video"}, "livekit": {"…": "a fresh token that allows the camera"}, "camera_granted": true}
```

`camera_granted: false` means that LiveKit did not know the device or did not answer within 4 seconds: the device
leaves the room and joins again with the token of this answer. Asking again is allowed and tells LiveKit again. A device that comes back later through
`answer` gets the camera it already had.

| Status | `error` | When |
|---|---|---|
| `404` | `call not found` | not a party of the call |
| `409` | `call_not_active` | the call still rings |
| `409` | `call_answered` | another device of the account talks |
| `409` | `call_ended` | it is over |
| `409` | `video_unsupported` | one of the two devices did not say it can do video, or a bot is a party |

Turning the camera off, or on again, is the client's own business: it mutes the track (LiveKit's track mute, which the peer
sees) and tells the broker nothing. There is no way back to `media: "audio"`.

**Encryption** is as for the audio: every track is published with the room's frame encryption and the shared
key of the invite, and a client refuses to play a track that is not encrypted, video too. LiveKit sees resolutions,
bit rates and when a camera is on.

**The invite decides what rings.** The broker could change `media` of the call object; the invite's `media` is
sealed by the caller. A device shows "video call" for the invite's, and **never starts a camera because of what a server
said**: only the person's own tap does.

**Bots are voice only.** With a bot on either side `media: "video"` is `400` `a call with a bot is audio only`, on
the Bot API too, and `video: true` is taken as false.

An unknown `media` is `400` `media must be audio or video`. A call lives in memory, so there is no migration. The call
record in the chat has `"media": "video"` when the call was one at its end, and the text "📹 Video call · 3:24" (missed, declined and
failed ones: 📹 in place of 📞, "Missed video call", "Declined video call", "Video call failed").

What the clients do: [client.md](client.md).

### How devices learn about calls

**Polling clients.** `GET /v1/inbox/{device_id}` adds `calls`, the same list that
`GET /v1/calls` returns, when it is not empty. A client that polls its inbox sees a
new call on its next poll, with no extra request. An older client ignores the
field.

**Live sockets.** A socket opened as `GET /v1/live/{device_id}?calls=1` receives a
frame for every change of a call of its account, and the calls of the account right
after it connects:

```json
{"type": "call", "call": { "…": "the call object" }}
```

Envelope frames have no `type`. The [wipe](#remote-wipe) frame `{"type": "wipe", "by": "admin"}`
(with the signed `order` and its `signer` once there is one, [Signed orders](#signed-orders))
goes to every socket of a device being wiped, and the [freeze](#frozen-accounts) frame
`{"type": "account_frozen"}` to every socket of an account being frozen, whatever its query. Without `?calls=1` a socket gets no call frames, so
an older bot library is not confused by them. The query is not part of the request
signature.

**Pushes.** When a call starts, each active device of the callee is pushed once:

- A device that registered a **VoIP token** gets an APNs VoIP push: `apns-push-type: voip`,
  topic `{bundle_id}.voip`, priority 10, and an expiry at the end of the ring
  window. The payload is `{"call": {…}, "caller_display_name": "…"}`, the call as
  the callee sees it, invite included. iOS requires the app to report every VoIP
  push to CallKit as an incoming call, even one that ended meanwhile. The app then
  reads the call's state and ends the CallKit call at once if it is over.
- Otherwise a device with an APNs token gets an alert: the caller's name as the
  title, `Incoming call` (`Incoming video call`) as the body, `media`, the caller's [notification sound](#notification-sounds)
  (`tao-<id>.caf`), collapse id
  `taos-call-{call_id}`, and `call_id` in the payload. The message rate limit does
  not apply.
- An FCM device is rung only when its token was registered with `accepts: ["call"]` ([Push tags and extra
  pushes](#push-tags)); the Android app says it since it has calls; an older
  one, without them, does not and gets nothing. The push is a
  high-priority data message, `ttl` the rest of the ring:
  `{"kind": "call", "call_id": "…", "media": "audio", "caller_account_id": "…", "caller_display_name": "…",
  "ring_expires_at_ms": "1793280060000"}`. It has no invite (FCM's limit is 4 KB): the app reads `GET /v1/calls`.

A device registers its VoIP token (iOS PushKit) next to its ordinary push token:

```text
POST /v1/devices/{device_id}/voip-token   {"token": "…", "environment": "production", "bundle_id": "org.example.TaoS.iOS"}
```

The rules for `environment` and `bundle_id` are the same as for an APNs push token.
A device has at most one VoIP token, and a new one replaces it. The token is stored
in `device_voip_tokens` (schema **23**, migration `0023_voip_tokens.sql`), and is
deleted with its device.

### The call in the chat

After a call ends, the caller's client writes it into the chat. It sends an ordinary
`tao-silence-message` to the callee, plus the self-sync copy, with a `call` object:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "📞 Call · 3:24",
  "call": {
    "call_id": "uuid",
    "media": "audio",
    "outcome": "answered",
    "duration_ms": 204000
  }
}
```

`outcome` is `answered`, or the `end_reason` of a call that never got an answer:
`missed`, `cancelled`, `declined`, `busy` or `failed`. `duration_ms` is the talk
time from the answer to the end, and is present only for `answered`. `text` is a
fallback in the sender's language, for clients that do not render calls:
`📞 Call · 3:24`, `📞 Missed call`, `📞 Declined call`, `📞 Busy` or
`📞 Call failed`. A cancelled call reads as missed to the callee.

A client that renders calls shows the line from its own side: an outgoing or
incoming call with its length, or "No answer", "Cancelled", "Missed call",
"Declined". It does not show `text`.

When the callee did not answer (`missed` or `cancelled`), the message to the callee
uses `push_behavior: "notify"`, and the callee's notification reads "Missed call", so
it works as the missed-call notification. Any other outcome, and every self-sync copy, uses
`suppress`. A call message is not edited. It can be deleted, reacted to and
answered in a thread like any message.

### Messages in a call

A party of a call can send things to the other while the call is on, to be shown on
the call screen: a bot that answered a call shows a picture, a file, a link or a card.
Such a message is an ordinary
`tao-silence-message` with `in_call` inside its payload:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "Here is the route",
  "attachments": [{"kind": "image", "filename": "route.png", "mime_type": "image/png", "data": "base64url"}],
  "in_call": {"call_id": "uuid"}
}
```

- It goes with `push_behavior: "suppress"` and no `push_preview`: the person is on
  the call screen. A bot that signs its own requests also sends the self-sync copy.
- A client honours `in_call` only when the call is its current call **and** the
  sender is that call's peer; the call screen then shows the message as tiles.
  Otherwise, and on a client without calls (Windows, older apps), it is an ordinary
  message.
- It is always an ordinary message too: it sits in the chat's main timeline (no
  `thread_root_id`), and can be deleted, reacted to, forwarded and threaded.
- It never goes together with `call` (a call record) or `call_summary`.
- The broker sees nothing new: the field is inside the ciphertext.

Clients do not send `in_call` themselves yet: what a person writes during a call is
an ordinary message to the bot.

### The call summary

After a call it answered, a bot may send one summary of it:

```json
{
  "version": "v1",
  "kind": "tao-silence-message",
  "client_message_id": "uuid",
  "text": "**What we covered**\n- Tomorrow's weather in Kyiv: sunny, 14°\n- …",
  "call_summary": {
    "call_id": "uuid",
    "duration_ms": 204000,
    "artifacts": ["client_message_id of artifact 1", "client_message_id of artifact 2"]
  }
}
```

- It is sent once, after the call ended, with `suppress` (and the self-sync copy for
  a bot that signs its own requests). A call in which the caller said nothing and
  the bot showed nothing gets none.
- `duration_ms` is the broker's talk time, as in the call record, and is optional.
- `artifacts` lists the `in_call` messages of that call, by `client_message_id`, in
  the order they were sent: at most 50, possibly none. A client that renders the
  summary shows them as chips that lead to the messages, and leaves out the ones it
  does not have.
- `text` is the whole summary, in markdown, in the person's language. It does not
  list the artifacts, which sit right above it in the chat. A client that does not
  render summaries (Windows, older apps) shows `text`.
- The call record is still written by the caller's client, as for every call.

### Call data packets

The parties of a call can exchange small messages in the call's LiveKit room, next to
the audio: a call agent (a bot that talks) tells the caller's client what it does,
and the client can interrupt it. They are LiveKit data packets, sealed by the
parties with a key derived from the call key, so LiveKit relays them without being
able to read them. The seal does not rely on LiveKit's own data encryption, though
it is on as well: the Apple clients (`EncryptionOptions.sharedKey`), Android
(`E2EEOptions(sharedKey = …)`) and the Python library
(`RoomOptions(encryption=…)`) all join with the call key as the room's
shared key, which also encrypts their data packets, so each side can read the
other's. A participant joined without that key cannot read them at all.

**Transport.**

- Reliable data packets on topic **`tao.call`**, addressed to the peer's identity
  (`destination_identities`).
- A receiver takes packets only from the call's peer, whose identity starts with
  `peer_account_id:`. It drops a packet that does not open, and one whose `seq` is
  not above the last one it took from that sender.
- A sealed packet is at most 4 KiB.

**Sealing.**

```text
data_key  = HKDF-SHA256(ikm = base64url_decode(call key), salt = UTF-8(call_id),
                        info = "tao-silence:call-data:v1", length = 32)
aad       = UTF-8("tao-silence:call-data:v1\n" + call_id + "\n" + sender_identity)
packet    = 0x01 || nonce (12 random bytes) || AES-256-GCM(data_key, nonce, plaintext, aad)
plaintext = UTF-8 JSON object with an integer "seq" (from 1, per sender) and a string "type"
```

`sender_identity` is the sender's LiveKit identity (`account_id:device_id`), so a
packet cannot be replayed as another participant's. Swift has
`HKDF<SHA256>.deriveKey` and `AES.GCM.seal`, Python `cryptography`'s `HKDF` and
`AESGCM`. A version byte other than `0x01` is refused.

**Test vector** (both sides test against it):

```text
call key        AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8      (bytes 0x00..0x1f)
call_id         0b9a6f2e-4f7c-4d1a-9a57-2f1d3c4b5a69
sender identity BotAccountId:bot-device
data_key (hex)  6d7c5f29e9d61892d294f6ffc94de0806747f2815dad1e8ecce83210b003f653
nonce (hex)     101112131415161718191a1b
plaintext       {"seq":1,"type":"state","state":"listening","turn":0}
packet (b64url) ARAREhMUFRYXGBkaG9tn37JclpTFBf_XEUfE15JIqq0vm4GbGi2NHhP2EfYkdYtEJB6I95lZSYDC_HaYcFHnrxzEZGryXWUvJGRxWwx9cl9WXA
packet length   82 bytes
```

**Events.** Unknown `type`s and unknown fields are ignored.

| Direction | `type` | Fields | When |
|---|---|---|---|
| agent → client | `hello` | `agent` (`"tao_bot/call_agent v1"`), `features` (`["state", "caption", "interrupt"]`) | first, right after the agent answers; again whenever the peer joins or rejoins the room, followed by the current `state` |
| agent → client | `state` | `state` (`listening`, `thinking`, `speaking`), `turn` | on every change |
| agent → client | `caption` | `role` (`user` or `agent`), `turn`, `text` (at most 500 characters), `interrupted` (only `true`, only for `agent`) | `user`: the final transcript of what the caller said, which is what the agent heard. `agent`: each sentence as it starts playing; after the caller cut the agent off, the part that was heard, with `interrupted` |
| client → agent | `interrupt` | `turn` | the person tapped the agent while it spoke or thought; an `interrupt` for another turn is ignored |

`turn` counts the caller's utterances from 1; the agent's greeting is turn 0. A
client knows the peer is an agent from its first valid `hello` or `state`. Until
then, and in every call with a person, the call screen is the one it always was.
The Apple clients and Android read the packets and send `interrupt`. Windows has no working calls
yet, so it never sees them.

### Bots

A bot that signs its own requests calls like any client: the routes above, and a
live socket with `?calls=1`. The Python library does this for you
([python-bot-library](python-bot-library.md#calls)), including a call agent that
talks: it hears the caller through speech recognition, answers with the bot's own
words and speaks them, shows [messages in the call](#messages-in-a-call), sends
[data packets](#call-data-packets) and a [summary](#the-call-summary) after the
call. A bot that takes calls sets [`accepts_calls`](#accepts-calls), or clients
offer no call button for it.

A server-trusted bot uses the [Bot API](#bot-api-server-trusted-bots). The server
builds and opens invites for it, so the bot sees the key in plain:

```text
POST /v1/bot-api/calls                    {recipient_account_id, media? (audio)} -> {call, livekit, key}
GET  /v1/bot-api/calls?after=0&wait=25                                   -> {calls: [...], cursor}
POST /v1/bot-api/calls/{call_id}/answer   {}                             -> {call, livekit, key}
POST /v1/bot-api/calls/{call_id}/end      {reason}                       -> {call}
```

`GET /v1/bot-api/calls` long-polls: it answers with the bot's calls whose `revision`
is above `after`, or after `wait` seconds (at most 25) with an empty list. `cursor`
is the highest revision the bot has been shown: pass it as the next `after`. In this
list, a call that rings for the bot carries `key`, opened from its invite, instead
of `invite`.

### LiveKit for operators

LiveKit is open source (Apache 2.0). A self-hosted server is free; LiveKit Cloud is
the hosted service. It needs a TLS endpoint for `wss://` signalling (port 7880
behind a TLS proxy), TCP 7881 and UDP 7882 (or a UDP port range) reachable from
clients for media, and the same key and secret as the broker. Rooms are created
on the first join. The broker calls LiveKit's server API to delete the room of
an ended call and to let a device publish its [camera](#video), at the same host as `TAO_LIVEKIT_URL` (`wss://` read as `https://`), so
that address must reach LiveKit's HTTP API from the broker too.

## AI Gateway

The server exposes a separate chat-completion gateway under `/v1/ai`,
advertised as `ai-gateway` in `GET /v1/server-info` capabilities. Both routes
require the standard signed HTTP headers and an active account device.
The request signature covers the exact JSON body as usual.

The operator chooses the provider and the model; clients choose neither:

| Variable | Meaning |
| --- | --- |
| `TAO_AI_PROVIDER` | `openrouter` or `openai`. Empty: no gateway, authenticated requests receive `503`. |
| `TAO_AI_API_KEY` | That provider's API key. Required with a provider; never returned to callers. |
| `TAO_AI_MODEL` | The model every completion uses, in the provider's naming. Defaults to `openai/gpt-4o-mini` (OpenRouter) or `gpt-4o-mini` (OpenAI). |
| `TAO_AI_DAILY_LIMIT` | Completions per account per UTC day; `0` or empty means no limit. Counted in memory, so a restart starts the day afresh. The compose files set **200** unless the operator says otherwise: the provider is paid per request. |
| `TAO_AI_MAX_TOKENS` | The most one completion may generate, reasoning included; empty means **4096**. Sent as `max_tokens` to OpenRouter and `max_completion_tokens` to OpenAI (which deprecated the other for it). |
| `TAO_AI_DAILY_LIMIT_OUTER` | Completions per [`outer`](#account-circles) account per UTC day, in place of `TAO_AI_DAILY_LIMIT`; `0` or empty (the default) means **none**: outer accounts get no completions. Counted the same way. |

Both providers speak the same `chat/completions` API (`https://openrouter.ai/api/v1/`,
`https://api.openai.com/v1/`). Because the model is the operator's, switching provider never
leaves clients asking for a model the other provider does not have.

This API is deliberately separate from encrypted message delivery. The server
and the provider **can read** the supplied prompt, text, and generated response.
The gateway does not store or log them, create chat messages, or attach conversation
history. Each completion is independent.

`GET /v1/ai/models` returns the configured provider's model catalog, for the
operator picking `TAO_AI_MODEL`:

```json
{
  "models": [
    {"id": "gpt-4o-mini", "name": "gpt-4o-mini", "context_length": null}
  ]
}
```

`name` is the provider's display name, or the id when it gives none (OpenAI);
`context_length` is `null` if the provider does not supply it. The broker asks the
provider at most once in ten minutes and answers from that copy in between; a failed
answer is not kept.

`POST /v1/ai/complete` accepts exactly the following required inputs (additional
fields are ignored, as on other broker routes — including a `model`, which older
clients still send):

```json
{
  "prompt": "Translate the supplied text into English. Return only the translation.",
  "text": "Привет, мир!"
}
```

Both fields must be nonempty strings, not just whitespace. The two text blocks are
preserved verbatim: `prompt` becomes a `system` message, `text` a `user` message.
The provider receives a non-streaming `chat/completions` request with the operator's
model. The first choice's text and the provider's model id are returned synchronously:

```json
{"model": "gpt-4o-mini", "text": "Hello, world!"}
```

`prompt` and `text` together may be at most **64 KiB** (65,536 bytes of UTF-8); more is
`413 {"error": "AI input too large"}`, before the day's quota is counted and without
asking the provider. The normal 6 MiB request body limit applies to the request as a
whole. The provider receives the operator's cap on the answer's length
(`TAO_AI_MAX_TOKENS`). The provider HTTP client uses a 10-second connection timeout
and a 120-second request timeout.

Errors use the standard `{"error":"message"}` shape:

- `400`: missing, malformed, or invalid input.
- `401`, `404`, `409`: the normal signature, device, and replay errors.
- `413`: request body exceeds the server limit, or `prompt` and `text` exceed 64 KiB
  (`"AI input too large"`).
- `429`: the account reached `TAO_AI_DAILY_LIMIT` (`"daily AI limit reached"`), an
  `outer` account reached `TAO_AI_DAILY_LIMIT_OUTER` (the same message; with the
  default `0`, its first completion), or the provider's rate limit was exceeded.
- `502`: provider HTTP/network failure or invalid/empty completion response.
- `503`: no AI provider configured.
- `504`: provider timeout.

Provider error bodies are not returned, since they may contain sensitive data.
The gateway does not retry paid requests automatically.

## Admin Moderation API

The admin API is an operator surface for moderation and support tools. It is not
signed by a user device. Set `TAO_ADMIN_TOKEN` on the server and send the same
value as `x-tao-admin-token`; when the env var is absent or empty, admin routes
return `503`.

<a id="admin-token"></a>
**The token (schema 37).** It must be at least **32 characters** after trimming (`openssl
rand -hex 32` gives 64). A shorter one counts as unset: the token routes answer `503
{"error": "admin API disabled"}`, the broker says at start `TAO_ADMIN_TOKEN is shorter
than 32 characters: the admin API is off` and runs on, and the Server Admin snapshot's
`TAO_ADMIN_TOKEN` row carries `"problem": "shorter than 32 characters: the admin API is
off"` (the value stays hidden). A token that still starts with `replace-` (the
placeholder of an example file) counts as unset the same way: the start line says
`TAO_ADMIN_TOKEN is an example's placeholder (replace-...): the admin API is off` and the
snapshot row's `problem` says the same. The token is compared (in constant time) before
anything else: the right token always passes and starts the count of refused tokens over.
More than **10** refused tokens within a minute and every further *wrong* token answers
`429 {"error": "too many admin token attempts", "retry_after": N}` with `Retry-After: N`
until that minute is over (or until the right token comes); the right token is never held
off, so nobody can lock the operator out by guessing, and requests the admin's device signs
are not affected either. The admin hears of it in a [system message](#system-messages)
(`admin_token.failures`), at most once an hour. The count is in memory: a restart starts it
over.

```text
GET    /v1/admin/accounts
GET    /v1/admin/chats
GET    /v1/admin/messages?sender_account_id=<id>&recipient_account_id=<id>&limit=200&before_sequence=42
GET    /v1/admin/messages?account_a=<id>&account_b=<id>&limit=200&before_sequence=42
POST   /v1/admin/messages/send
DELETE /v1/admin/messages/{message_id}
DELETE /v1/admin/chats/{account_a}/{account_b}/messages
GET    /v1/admin/backup
```

`GET /admin` serves a browser moderation panel backed by these routes (all but the backup).
The same token also reads the admin's [report queue](#reports) and orders
[remote wipes](#remote-wipe) through the `/v1/server-admin` routes.

`GET /v1/admin/accounts` returns accounts with public signing/encryption keys,
device summaries, push-token metadata, sent/received message counts, and pending
delivery counts. It does not return raw push tokens.

`GET /v1/admin/chats` groups stored envelopes into account pairs and returns
message counts, pending delivery counts, and first/last `sent_at` timestamps.

`GET /v1/admin/messages` returns encrypted envelopes newest-first, including
server acceptance sequence and delivery states, and no `push_preview` (retired in
schema 27, [Messages](#messages)): the operator sees no text of any message. Use `sender_account_id` and
`recipient_account_id` for directional filtering, or `account_a` and `account_b`
for a bidirectional chat filter. `limit` is clamped to 1000 per page. The
optional `before` cursor filters by `sent_at`.
The preferred `before_sequence` cursor filters by stable server acceptance
sequence; responses expose `next_before_sequence` for the next page.

`POST /v1/admin/messages/send` accepts a complete `MessageEnvelope` JSON object
and stores/delivers it with normal inbox, live WebSocket, history, APNs, and
pruning behavior. Admin auth replaces the signed HTTP request headers, but the
server still verifies that the envelope is signed by the sender account and that
`sender_device_id` is an active device on that account. This route intentionally
does not accept plaintext.

The delete routes remove encrypted envelopes from durable history and remove any
associated delivery rows. They are the supported server-side history edit for
moderation. The server cannot rewrite message plaintext: message contents live
inside client-encrypted ciphertext, and changing that ciphertext would invalidate
the original envelope signature.

The bot package includes a scriptable posting tool:

```bash
uv run python -m tao_bot.moderation send \
  --base-url http://127.0.0.1:1033 \
  --admin-token "$TAO_ADMIN_TOKEN" \
  --state-file /private/tmp/tao-echo-bot-1033.json \
  --recipient-account-id "<account-id>" \
  --text "moderator message" \
  --self-sync
```

`--transfer-payload` can be used instead of `--state-file` when posting as a
copied user account. The tool builds and signs encrypted envelopes locally, then
sends them through `POST /v1/admin/messages/send`.

### Backup

`GET /v1/admin/backup` gives the operator a copy of everything the broker keeps, made
while it goes on serving: `200` with `Content-Type: application/x-tar`, an
**uncompressed** tar stream (chunked, no `Content-Length`; `Cache-Control: no-store`,
`Content-Disposition: attachment; filename="tao-silence-backup-<created_at_ms>.tar"`).
Its entries, in this order:

1. `manifest.json`:

   ```json
   {"format":1,"created_at_ms":1794059232356,"schema":25,"db_bytes":30470144,"files":2,"files_bytes":301234}
   ```

   `format` is this layout's version; `created_at_ms` when the snapshot was started (Unix
   ms); `schema` the snapshot's `user_version`; `db_bytes` the size of the next entry;
   `files` and `files_bytes` how many files the store held when it was listed and their
   total size.
2. `tao-silence.sqlite3` — a consistent snapshot of the database, whatever `TAO_DB` names
   it. It is made with `VACUUM INTO` on a read-only connection of its own, so the broker's
   connection is never held (in WAL mode a reader does not stop writers) and the copy needs
   no `-wal` beside it. It is written to `<TAO_DB>.backup-<random>.tmp` next to the database
   (the same volume), streamed, and deleted — also when the backup fails or its client goes
   away; one a stopped broker left behind is removed when the next backup starts.
3. `files/<path>` — every file of the file store ("Opaque file transport": `<DB
   parent>/files`, or `TAO_FILE_DIRECTORY`) by its path below the store's root, as it is on
   disk (still encrypted). Uploads still being written (`*.tmp`) are left out, and so is a
   file deleted after the store was listed — then the archive holds fewer files than
   `files` says. The database is snapshotted before the store is listed, so every file a
   row of the snapshot names is in the archive unless it was deleted meanwhile; a file
   uploaded after the snapshot may be there without its row, which is harmless.

Entries are ustar (a pax header carries a path ustar cannot hold), mode `0644`, owner
`0`, with no directory entries; two zero blocks end the archive. The snapshot is made
before the answer starts, so a failure there is a `500` with a JSON error; a failure
while streaming aborts the response (the connection closes before the last chunk), so a
body that ends cleanly holds the whole archive. The broker reads the snapshot and the
files from disk in chunks off the async workers, and a slow client keeps at most about
2 MiB of the archive in memory.

The admin token rules above apply (`503` while `TAO_ADMIN_TOKEN` is unset, `401` for
any other token). One backup runs at a time: a request while one is running gets `409`
(`{"error":"a backup is already running"}`) until that one's body has been sent or its
client has gone away. A broker without a database file answers `503`.

A broker refuses a database whose schema is newer than its own (it exits with the two
numbers), so going back to an older broker means restoring a backup from before the update.

To restore, stop the broker, put `tao-silence.sqlite3` at `TAO_DB` (with no `-wal` or
`-shm` left beside it) and the contents of `files/` at the file store's root, and start
it.

## Server Admin

A server has at most **one** admin: the account named by `TAO_ADMIN_ACCOUNT_ID`.
It must be an existing person account; an unknown id or a bot (one that declared
itself a bot, or a server-trusted bot) means the server has no admin. While it has
one, `GET /v1/server-info` lists the capability `server-admin`. The admin runs
the server from the **Server Admin** Mini App and through the API below: who is in
We, which accounts and devices the server keeps, the invitations it registers new
accounts with, and each account's circle. The moderation API above stays
the operator's, behind `TAO_ADMIN_TOKEN`.

### The Server Admin Mini App

The broker publishes the app itself, with no bot behind it. It is the Mini App
row `app_id` **`tao-server-admin`**, owned by the admin account
(`bot_account_id` is the admin), with one instance whose recipient is the admin.
An app owned by its own recipient needs no subscription (the launchpad and
launch already accept `bot_account_id` = recipient), so nothing appears in the
admin's roster. The broker reconciles the app at start-up and whenever the admin
calls `GET /v1/mini-apps`: it is created pinned, its title `Server Admin`, page
and icon follow the broker's own copies (`Server/web/server-admin.html`,
`Server/web/server-admin-icon.png`), and an instance of a previous admin is
deleted with its events. With no admin the app is deleted. The We member list
(below) is kept either way.

Clients need nothing new: the app appears pinned in the admin's launchpad and
opens through the ordinary ticketed launch, page bridge and sandbox. Its instance
differs from a bot's in three ways:

- **State is a live view.** `GET /v1/mini-apps/{instance_id}/state` computes the
  snapshot below on every read; nothing is stored, and `version` stays the
  instance's stored version (0).
- **Events are commands.** `POST /v1/mini-apps/{instance_id}/events` applies the
  command before it answers, keeps the event row already acked (the record of
  the change) and answers the usual event object. The same `event_id` with the
  same event changes nothing again; with a different event it is `409`. A
  refused command is not kept: `400` (`"bots cannot join We"`,
  `"outer accounts cannot join We"`, a deletion the rules below refuse, an unknown
  `type`, a malformed field) or `404` (an unknown account or invitation). The page
  reads the state again after each command: `sendEvent()` resolves without the
  command's result on every client, so whatever a command makes (a new invitation's
  code and links) the page finds in the next snapshot.
- **It is part of the server.** `PUT .../state` and `DELETE /v1/mini-apps/{instance_id}`
  answer `403`; pinning and ordering work as for any app. Clients recognise it as the
  app whose `bot_account_id` is the viewer's own account: they name no bot for it and
  do not offer to delete it.

Commands:

```json
{"type":"we.add","account_id":"<person account id>"}
{"type":"we.remove","account_id":"<account id>"}
{"type":"we.set","account_ids":["<person account id>", "..."]}
{"type":"account.delete","account_id":"<account id>"}
{"type":"device.remove","account_id":"<account id>","device_id":"<device id>"}
{"type":"invite.create","label":"Petya","circle":"outer","expires_in_hours":168,"max_uses":1}
{"type":"invite.revoke","code":"<code>"}
{"type":"invite.list"}
{"type":"circle.set","account_id":"<account id>","circle":"member|outer"}
{"type":"device.wipe","account_id":"<account id>","device_id":"<device id>"}
{"type":"device.wipe","account_id":"<account id>","all_devices":true}
{"type":"device.app_lock","account_id":"<account id>","device_id":"<device id>","exempt":true}
{"type":"chat.mute","account_id":"<person account id>","chat_id":"<account id, we or grp_…>","forever":true}
{"type":"chat.unmute","account_id":"<person account id>","chat_id":"<account id, we or grp_…>"}
{"type":"report.resolve","report_id":"<report id>","note":"optional","action":"frozen"}
{"type":"account.freeze","account_id":"<account id>"}
{"type":"account.unfreeze","account_id":"<account id>"}
{"type":"files.scan"}
```

`account.delete`, `device.remove` and `device.wipe` are described under
[Accounts and devices](#server-admin-accounts-and-devices) below, the `invite.*` and
`circle.set` commands under [Invites and circles](#server-admin-invites-and-circles),
`device.app_lock` under [Devices that do not lock](#app-lock-exempt), `chat.mute` and `chat.unmute` under
[Muted chats](#muted-chats), `report.resolve` under [Reports](#reports), `account.freeze` and `account.unfreeze` under
[Frozen accounts](#frozen-accounts) and `files.scan` under [Orphan files](#orphan-files).

The snapshot (also `GET /v1/server-admin`):

```json
{
  "kind": "tao-server-admin",
  "admin": {"account_id": "...", "display_name": "Anna"},
  "viewer_device_id": "anna-iphone",
  "server": {"name": "TaoS", "implementation": "rust", "version": "1.0.0",
             "protocol_version": "v1", "server_time": 1792562866, "capabilities": ["..."],
             "public_url": "https://chat.example.org"},
  "stats": {"account_count": 12, "...": "the stats of GET /v1/server-info"},
  "config": [
    {"group": "general", "name": "TAO_HISTORY_LIMIT", "value": "0", "is_set": false, "secret": false},
    {"group": "access", "name": "TAO_ADMIN_TOKEN", "value": null, "is_set": true, "secret": true}
  ],
  "we": {"member_count": 2},
  "registration": "invite",
  "invites": [{"code": "7Gx2kQ9mPz4LwT1vRb8N", "label": "Petya", "circle": "outer",
               "...": "the invitation object of Invites and circles"}],
  "people": [{"account_id": "...", "display_name": "Anna", "created_at": 1792562866670,
              "last_seen_at": 1792562900000, "device_count": 2,
              "devices": [{"device_id": "anna-iphone", "label": "Anna's iPhone",
                           "created_at": 1792562866670, "last_seen_at": 1792562900000,
                           "dormant": false, "online": true, "push": "apns", "wipe": null, "app_lock_exempt": false,
                           "request_canon": "v2",
                           "request_canons": [{"canon": "v2", "request_count": 5120, "last_at": 1792562900000}]}],
              "wiped_devices": [{"device_id": "old-pixel", "label": "Pixel", "ordered_at": 1793100000000,
                                 "acknowledged_at": 1793100060000, "by": "admin"}],
              "contact_count": 4, "contact_of_count": 3, "message_count": 1250,
              "file_count": 12, "file_bytes": 48211, "circle": "member",
              "we_member": true, "we_added_at": 1792562870000, "we_signed": true,
              "mutes": [{"chat_id": "we", "forever": true, "set_by": "account",
                         "set_by_device_id": "anna-iphone", "set_at_ms": 1798063200000, "name": null}],
              "group_chats": [{"chat_id": "grp_…", "title": "Family"}],
              "frozen_at": null}],
  "bots": [{"account_id": "...", "display_name": "Echo", "created_at": 1792562866670,
            "last_seen_at": 1792562866670, "device_count": 1, "devices": ["..."],
            "contact_count": 0, "contact_of_count": 2, "message_count": 40,
            "file_count": 0, "file_bytes": 0, "circle": "member", "server_trusted": true,
            "frozen_at": null}],
  "reports_open": 1,
  "reports": [{"report_id": "...", "...": "the report object of Reports, the 50 newest open ones"}],
  "files_report": null,
  "hand_over": {"we": null,
                "groups": [{"chat_id": "grp_…", "title": "Family", "revision": 3,
                            "admin_account_id": "...", "admin_display_name": "Boris",
                            "admin_deleted": false}]},
  "requests": {"min_version": "v1", "recent_days": 7,
               "canons": [{"canon": "v1", "request_count": 310, "device_count": 2,
                           "recent_device_count": 0, "first_at": 1790000000000,
                           "last_at": 1792000000000},
                          {"canon": "v2", "request_count": 98120, "device_count": 14,
                           "recent_device_count": 12, "first_at": 1792000000000,
                           "last_at": 1792562900000}]}
}
```

- `requests` and a device's `request_canon` / `request_canons` are the
  [request canon floor](#request-canon-floor) and its counters; the `access` group of
  `config` carries `TAO_REQUEST_MIN_VERSION` with the floor in effect (`v2` when only
  `TAO_REQUEST_V1=off` is set).

- `config` rows come in the groups `general`, `files`, `access`, `app_lock` (the
  [App lock interval](#app-lock-interval) `TAO_APP_LOCK_MIN_INTERVAL_SECONDS`), `push`, `ai`,
  `maps` and `calls`; the app names them in its language and adds a value in words to a
  `…_SECONDS` row ("3600 (1 hour)") and a `…_BYTES` one.
- `server.public_url` is the broker's [public address](#the-brokers-public-address), `null`
  when it has none; the `TAO_PUBLIC_BASE_URL` row of `config` (group `access`) carries the same
  address in effect, `null` when the variable is unset or not an https origin. The app shows it as **Address** at the top, or, without one,
  "No address set. Invitation links and notification avatars need TAO_PUBLIC_BASE_URL."
- A device's `wipe` is `null` or `{"state": "ordered", "ordered_at": …, "by": "admin"}`;
  `wiped_devices` are the wipes its devices acknowledged in the last 30 days
  ([Remote wipe](#remote-wipe)). `frozen_at` is when the admin
  [froze](#frozen-accounts) the account, `null` while it is not: the app lists the frozen
  accounts with **Unfreeze**, and offers **Freeze…** on every other account it may freeze.
  `reports_open` counts open [reports](#reports);
  `files_report` is the latest [orphan-file scan](#orphan-files).
- `hand_over` is what an earlier server admin signed and has not handed over yet
  ([Handing over to a new admin](#handing-over-to-a-new-admin)): `we` (`chat_id` `we`, or `null`)
  and `groups`, each with the latest revision, the admin who signed it, and `admin_deleted` when
  that account is gone (then nobody can hand it over: it stays as it is). The app lists them under
  **Waiting for hand-over**; the hand-over itself is done by that admin's own TaoS.

- `admin` is `null` only on the token-authenticated `GET /v1/server-admin` of a
  server without an admin. `implementation` is `rust`.
- `config` lists every variable this broker reads, grouped `general`, `files`,
  `access`, `push`, `ai`, with the value in effect as a string (`null` when
  unset). `is_set` says whether the environment sets it, rather than a default.
  A `secret` row never carries its value, only `is_set`. The configuration is
  read-only: it changes in the environment and takes effect on restart.
- `viewer_device_id` is the admin's device that read the snapshot (the app marks it
  and offers no removal for it); `null` with the token.
- `people` are the person accounts, `bots` the bot accounts, both ordered by
  name. `device_count` counts active devices; `last_seen_at` is the latest of
  their `last_seen_at` (or `created_at`), `null` without devices. Times are ms.
- `devices` are the active devices, most recently seen first. A device's
  `last_seen_at` moves once a minute at most, so a new device has `null` there;
  `dormant` says it [sleeps](#registration), `online` that it holds a live socket
  now, `push` which push token it registered (`apns`, `fcm`, or `null`).
- What a deletion would take: `contact_count` (its contacts), `contact_of_count`
  (the other accounts that keep it as a contact), `message_count` (stored envelopes
  it sent or that are addressed to it, a self-sync copy counted once) and
  `file_count` / `file_bytes` (the encrypted files it uploaded).
- `circle` is each account's [circle](#account-circles), `member` or `outer`, for bots
  too (a declared kind does not change it). `registration` is `TAO_REGISTRATION` in
  effect, `open` or `invite`; `invites` is every invitation, newest first, with its
  uses (the list of `GET /v1/server-admin/invites`).

### We members

Who is in **We**, the server's shared chat (`docs/we-chat.md`), is the admin's
explicit list: exactly the accounts on it; everyone else is not, and a new
account is not on it until the admin adds it. Only person accounts can be
members. Schema **18** keeps the list in `we_members (account_id PRIMARY KEY
REFERENCES accounts ON DELETE CASCADE, added_at)`; `added_at` is Unix ms and
stays the first one when a member is added again.

These routes take a request signed by the admin's active device, or the
operator's `x-tao-admin-token`. Signed by anyone else they answer `403`; signed
on a server without an admin, `503`; with the token header, the token rules of
the moderation API.

```text
GET    /v1/server-admin                         -> the snapshot above
GET    /v1/server-admin/we/members              -> {"members":[{"account_id","display_name","added_at"}]}
PUT    /v1/server-admin/we/members              {"account_ids":[...]} -> {"members":[...]}
PUT    /v1/server-admin/we/members/{account_id} -> {"account_id","display_name","added_at"}
DELETE /v1/server-admin/we/members/{account_id} -> {"account_id","removed":true|false}
```

`members` are ordered by name. `PUT /v1/server-admin/we/members` replaces the
whole list in one transaction (duplicates count once, at most 10,000 ids); one
unknown id (`404`), bot (`400` `"bots cannot join We"`) or `outer` account (`400`
`"outer accounts cannot join We"`) refuses the whole request; the commands `we.add`
and `we.set` refuse them the same way. Adding a member twice keeps it; removing a
non-member answers `"removed":false`. Making a member `outer` takes it off the list
in the same transaction ([Invites and circles](#server-admin-invites-and-circles)).

Since schema 34 this list is what the admin's **client signs**: a person added here is
in We once that client signs the list, and a person taken off is out at once
([We's signed member list](#wes-signed-member-list-schema-34)). Every change here takes
the admin's groups revision up, so its client hears it and signs.

<a id="server-admin-invites-and-circles"></a>
### Invites and circles

The admin makes the invitations new accounts register with ([Invites](#invites)) and
puts each account in its [circle](#account-circles). The routes take what the We
routes take: a request signed by the admin's active device, or the operator's token.

```text
POST   /v1/server-admin/invites                       {"label","circle","expires_in_hours","max_uses"} -> invitation
GET    /v1/server-admin/invites                       -> {"invites":[invitation, ...]}
DELETE /v1/server-admin/invites/{code}                -> {"code","revoked":true|false}
PUT    /v1/server-admin/accounts/{account_id}/circle  {"circle"} -> {"account_id","circle","set_at","we_removed"}
```

An invitation, as every route and the snapshot show it:

```json
{
  "code": "7Gx2kQ9mPz4LwT1vRb8N",
  "label": "Petya",
  "circle": "outer",
  "created_at": 1792562866670,
  "expires_at": 1793167666670,
  "max_uses": 1,
  "use_count": 1,
  "revoked_at": null,
  "status": "used",
  "link": "taos://invite?server=https%3A%2F%2Fchat.example.org&code=7Gx2kQ9mPz4LwT1vRb8N",
  "https_link": "https://chat.example.org/invite/7Gx2kQ9mPz4LwT1vRb8N",
  "token": "taos1:…",
  "created_by": "the admin's account id",
  "uses": [{"account_id": "...", "display_name": "Petya", "used_at": 1792563000000}]
}
```

`token` is the sealed invitation token (left out without a public address); `created_by`
is the invitation's [creator](#the-invitations-creator-schema-47), `null` for one without.

- **Creating** (`POST`, or the command `invite.create` with the same fields):
  `circle` is required, `member` or `outer`. `label` is an optional note for the admin
  (who it is for), at most 120 characters, trimmed; empty means none (`null`).
  `expires_in_hours` is a whole number from 1 to 720 (default 168, a week);
  `max_uses` from 1 to 50 (default 1). Anything else is `400`. The broker picks the
  code. The answer is the new invitation (`uses` empty). Its creator is the admin whose
  device signed the request or the command; with the operator's token it is the server
  admin account when `TAO_ADMIN_ACCOUNT_ID` names one, otherwise nobody (no automatic
  contact). Server Admin shows, for an active invitation, a ready message to send by
  email or SMS — the `https_link` and the `token` (the link alone without a token; only
  the code without a public address) with the clients' "I Have an Invitation" button
  named — in English, Russian or Ukrainian; Share sends that message. Under it is the
  invitation's [Baukode](#baukode), made from `link`; only an invitation whose `link` has no short
  form there shows a QR code of `https_link`.
- **Listing** (`GET`): every invitation, newest first, whatever its status. `status`
  is `revoked` (revoked, whatever else), `used` (`use_count` reached `max_uses`),
  `expired` (`expires_at` passed) or `active` (it registers an account now), in that
  order. `uses` are the accounts that registered with it, oldest first, with their
  current profile `display_name` (`null` without one). Deleting such an account takes
  its use row with it, while `use_count` keeps counting the use. The command
  `invite.list` changes nothing: the snapshot's `invites` is the list.
- **Revoking** (`DELETE`, or `invite.revoke` with `code`): the invitation stops
  working at once; accounts that already registered with it stay. `revoked` is `true`
  when this request revoked it and `false` when it already was. An unknown code is
  `404` `{"error": "invite not found"}`.
- **Setting a circle** (`PUT …/circle`, or `circle.set` with `account_id` and
  `circle`): `circle` is `member` or `outer` (`400` otherwise); any existing account,
  person or bot (an unknown one is `404`). The server admin's own account cannot be
  `outer` (`400` `"the server admin (TAO_ADMIN_ACCOUNT_ID) cannot be outer"`).
  Making a member of We `outer` takes it out of We in the same transaction;
  `we_removed` says whether that happened. `set_at` is when the circle was set (Unix
  ms); setting the same circle again keeps the account where it is and moves
  `set_at`.

<a id="server-admin-default-contacts"></a>
### Default contacts

The operator gives an account the contacts everyone on this server should have — the
server's bots — without a request, a notification or anything to accept: the
**default contacts**. The broker keeps no list; whoever runs the server
decides, per account, who belongs in it and sends it whenever it changes and once a
day. Each call is applied at once and is idempotent.

```text
PUT /v1/server-admin/accounts/{account_id}/default-contacts  {"account_ids":[...]} -> {"account_id","contacts":[{"account_id","outcome"}, ...]}
```

Like the other server-admin routes it takes a request signed by the admin's active
device or the operator's token. `account_ids` is required, at most 100 ids; duplicates
are dropped, first-seen order is kept, and the answer lists each once in that order.
An unknown `{account_id}` is `404`. For each listed contact, in one transaction:

| `outcome` | When | What the broker does |
| --- | --- | --- |
| `added` | no roster entry of the account for it | creates the roster entry (no `display_name` override; `kind` `bot` when the contact [declared itself a bot](#declaring-a-bot) or is a [server-trusted bot](#bot-api-server-trusted-bots), else `person`) and an accepted subscription |
| `present` | a live roster entry exists | keeps the entry as it is (the owner's own name for it stays) and makes the subscription accepted when there was none or only a request |
| `removed` | the account removed it (a roster tombstone) | nothing: a contact the person deleted is not brought back |
| `revoked` | the subscription between them is revoked | nothing |
| `blocked` | either account blocks the other | nothing |
| `frozen` | the contact is [frozen](#frozen-accounts) | nothing |
| `unknown` | no such account, or the account itself | nothing |

Nothing is ever taken away: a contact that drops out of a later list stays where it
is. What an existing contact looks like is never stored by this call either — the
roster carries each contact's current public profile (name, avatar, video avatar,
keys), so a client that pulls `GET /v1/roster` already shows the bot as it is now
(docs/client.md "Default contacts"). The bot learns of the new contact as of any
accepted subscription; it sends nothing by itself.

<a id="technical-accounts"></a>
### Technical accounts (schema 36)

A **technical account** is one the server runs for its own work — the bot that
carries the operator's Mini Apps, for instance — and that people should not see as a
contact. To the broker it is an account like any other: it registers, signs, sends and
receives, is a roster contact with subscriptions, and its Mini Apps work as before. The
mark only tells clients how to show it (docs/client.md "Technical accounts").

```text
PUT /v1/server-admin/accounts/{account_id}/technical  {"technical": true|false} -> {"account_id","technical","technical_at"}
```

Like the other server-admin routes it takes a request signed by the admin's active
device or the operator's token. Any existing account may be marked, person or bot (an
unknown one is `404`); `technical` is required and boolean (`400` otherwise). Marking an
account that is marked keeps its `technical_at` (Unix ms); `false` clears the mark
(`technical_at: null`). The command form is
`{"type":"technical.set","account_id":...,"technical":true|false}`, and every account
row of the snapshot carries `technical` (boolean); the Server Admin app shows a
**Technical** mark on such an account with a switch to set or clear it.

`GET /v1/accounts/{account_id}` and every [roster](#roster) contact carry
`"technical": true` for a technical account; the field is absent otherwise. Brokers
with technical accounts list the capability `technical-accounts` in
`GET /v1/server-info`.

Schema/user_version **36**, migration `0036_technical_accounts.sql`, adds the nullable
column `accounts.technical_at` (Unix ms); every existing account is not technical.

<a id="server-admin-accounts-and-devices"></a>
### Accounts and devices

The admin can delete any account but the ones the configuration names, and remove
any device but the one it signs with. The routes take what the We routes take: a
request signed by the admin's active device, or the operator's token.

```text
DELETE /v1/server-admin/accounts/{account_id}                       -> {"account_id","deleted":true}
DELETE /v1/server-admin/accounts/{account_id}/devices/{device_id}   -> {"account_id","device_id","removed":true|false}
```

- **Deleting an account** is [Deleting an account](#deleting-an-account), as if the
  account had asked: everything the server keeps for it goes, its live sockets
  close, and its id stays deleted (`410` for its keys from then on). An unknown
  account is `404`; the admin's own account and the file vault's are `400`. The
  command form is `{"type":"account.delete","account_id":...}`.
- **Erasing a device** (`device.wipe`, and the routes of [Remote wipe](#remote-wipe))
  orders the device to erase everything TaoS keeps on it, then forgets it once it says it
  has. Unlike removing, it locks the device out: its id is refused from the order on.
  The app offers **Erase…** beside **Remove** on every device but the admin's signing one,
  and **Erase all devices…** on an account, each behind a confirmation.
- **Removing a device** forgets one device of an account: its row, push token,
  deliveries and request nonces; its live sockets close, and what it signs is `404`
  `device not found` from then on. The account and everything else stay. Since schema
  32 removing is a lock too: it makes the account's keys due
  ([Key rotation](#key-rotation)) when the account has another active device, which
  reissues them; until then the removed device cannot register again (`409
  key_rotation_due`), and after that it holds only refused keys. An account's only device
  is removed as before and registers again when it next connects. A device
  the account does not have answers `"removed":false`; an unknown account is
  `404`. The device that signs the request cannot remove itself (`400`
  `"a device cannot remove itself"`), nor can a server-trusted bot's own device be
  removed (`400`). The command form is
  `{"type":"device.remove","account_id":...,"device_id":...}`.
- **Exempting a device from the app lock** ([Devices that do not lock](#app-lock-exempt)):
  the command `{"type":"device.app_lock","account_id":...,"device_id":...,"exempt":true|false}`,
  the app's switch **Do not lock this device** on each device of a person. It has no route
  and no operator-token form. The snapshot's devices carry `app_lock_exempt`.

<a id="we"></a>
## We, the server's shared chat

We is one chat for the people the server admin listed (`we_members`, see
[Server Admin](#server-admin)) and signed ([We's signed member list](#wes-signed-member-list-schema-34));
`docs/we-chat.md` is the product plan. Being on the list is the whole membership:
there is no invite, join or leave, and nothing goes into anybody's roster or
subscriptions. Messages stay end-to-end encrypted: a member seals each message once
for every member, and the broker stores and delivers the copies without reading
them. Brokers that support We list the capability `we-chat`.

### Who is in We

`GET /v1/we`, signed by an active device:

```json
{
  "chat_id": "we",
  "member": true,
  "members": [
    {"account_id": "...", "display_name": "Anna", "signing_public_key": "base64url",
     "encryption_public_key": "base64url", "added_at": 1792562870000}
  ],
  "document": {"group_id": "we", "revision": 4, "…": "the latest signed list"},
  "after_sequence": 4211,
  "admin": {"account_id": "...", "display_name": "Boris", "kind": "person",
            "signing_public_key": "...", "encryption_public_key": "...", "key_bundle": {…}},
  "manager": false
}
```

A member the admin [froze](#frozen-accounts) carries `"frozen": true` (left out
otherwise): it stays on the list, but no copy for it is stored.

Only a member sees the list (ordered by name, the caller included); anyone else
gets `{"chat_id": "we", "member": false, "members": [], "document": null,
"admin": null, "manager": false}` — except the server admin, below. An
[`outer`](#account-circles) account is never on the list: the admin cannot add it,
and becoming `outer` takes a member off it. A client reads it when it
starts and syncs, and again whenever a send names missing members or refuses some.

`document`, `after_sequence` and `admin` are the signed list, below: `document` is
`null` (and `after_sequence` left out) until the admin's client signed one. Brokers
before schema 34 send none of the three, and `admin` is `null` on a server without an
admin. An earlier server admin that signed the latest list gets `"hand_over": true` with
`document`, `after_sequence` and `admin` (the server admin now), member or not
([Handing over to a new admin](#handing-over-to-a-new-admin)); the field is left out
otherwise.

<a id="wes-signed-member-list-schema-34"></a>
### We's signed member list (schema 34)

Who is in We is signed by the server admin, as a group's members are
([Groups](#groups-schema-33)): the broker cannot add a reader
to We, because members' clients seal We copies only to the people of the list the
admin signed. Brokers with it list the capability `we-signed`.

- **The We document** is a [group document](#the-group-document) with the group id
  `we`: the same canon (`tao-silence:group:v1`), JSON form, signature and checks, with
  `title` `We`, `archived` `false`, no `bot_account_id`, and `members` the people of We,
  sorted by bytes — possibly none. `revision` starts at 1 and grows by 1, `previous` is
  the SHA-256 of the previous revision's canon, and the signer is the server admin's
  account key. There are no leave statements: nobody leaves We.
- **The admin's list and the signed list.** Server Admin still edits the admin's list
  (`we_members`: the Mini App, `/v1/server-admin/we/members`, the operator's token),
  and the admin's client signs it. **We is whoever both name**: until the admin's
  client signs an addition, the person is on the list but not in We (no copies, cannot
  write, not shown We); a removal from the list holds at once, before its signed
  revision. Before the first signed list, We is the admin's list alone, as before
  schema 34. The Server Admin snapshot marks each person `we_signed` (the latest
  signed list names it), and the page says "waits for your signature in TaoS" for one
  on the list but not yet signed.
- **`GET /v1/we` for the server admin** has `"manager": true`, the latest `document`
  and `admin` even when the admin is not in We, and `list` — the admin's list as
  Server Admin keeps it, `[{"account_id", "display_name", "added_at"}]` — which its
  client signs.
- **The admin's client** compares `list` with the latest document it checked. Only
  removals (a person taken off the list, deleted, or made `outer`): it signs the next
  revision without asking. Additions: it asks the admin first — the names with short
  account ids, since a name is the broker's word — and signs only on the admin's yes.
  It signs only a chain it started or continues, never over another admin's
  (docs/client.md "We's signed member list").
- **Members' clients** check the document with the group rules (the admin's key, the
  server admin pinned with groups, revisions only growing, `previous` chaining) and
  seal copies only to the people of the latest document they applied, the sender
  included, among the `members` the broker names. Once a device applied a document it
  never goes back to the broker's word: `document: null` or a document that fails the
  checks keeps the applied one. A device that never saw a document
  seals nothing: it does not know who is in We. Only on a broker without `we-signed` does it seal
  to `members`, as before.
- **The chain and the authors.** `GET /v1/we/revisions` (below) lists every signed list
  with its `after_sequence`. A client reads it when the applied list is new to it, checks
  each list as above (a hand-over under the previous admin's key), and counts a We copy
  by the signed list its payload names ([The chat's revision in a payload](#the-chats-revision-in-a-payload)).
  A copy that names none is counted, until that section's date, only when its author was
  in We by those lists at the copy's `server_sequence`: the list in force is the latest one
  accepted before the copy, and before the first list the broker's word stood
  (`we_member_at` of the shared code, docs/group-chats.md §6.1). Its chat draws the changes
  between lists, as a group draws its revisions.

`PUT /v1/we/document`, signed by a device of the server admin:

```json
{"document": {"group_id": "we", "revision": 2, "previous": "hex", "admin_account_id": "…",
              "title": "We", "archived": false, "members": ["…"], "bot_account_id": null,
              "issued_at": 1792600000000, "signature": "base64url"}}
```

It answers `GET /v1/we` as the admin now sees it, or the first of these that applies:

| Status | `error` | When |
|---|---|---|
| `400` | `the We document's group_id is we`, `the We document's title is We`, `We is never archived`, `We has no bot`, and a group document's shape errors (`revision starts at 1`, `previous is empty for revision 1 only`, `members must be sorted by bytes, without repeats`, …) | The document's shape |
| `403` | `only the server admin signs We's members` | The signer is not the server admin |
| `403` | `the document's admin_account_id must be the server admin` | The document names another admin |
| `403` | `another admin signed We's members` | The latest revision is an earlier server admin's: after `TAO_ADMIN_ACCOUNT_ID` changes, We's signed list stays as that admin signed it until that admin hands it over ([Handing over to a new admin](#handing-over-to-a-new-admin)) |
| `400` | `a hand-over changes only the admin and moves nobody in` | The earlier admin's hand-over adds somebody |
| `401` | `invalid signature` | The signature does not hold under the server admin's key |
| `409` | `we revision conflict` | `revision` is not the latest + 1 (1 when there is none), or `previous` is not the latest's hash; the client reads We again and signs anew |
| `404` | `account not found` | A member is not an account |
| `400` | `bots cannot join We`, `outer accounts cannot join We` | A member may not be in We |

The same revision sent again is answered as it was. Every accepted revision takes the
groups revision ([When groups change](#when-groups-change)) one up for the admin (and, for
a hand-over, the earlier admin that signed it) and
everyone it or the revision before lists, so their clients read We again; every change
of the admin's list (`we.add`, `we.remove`, `we.set`, `circle.set`, `account.delete`
and the `/v1/server-admin/we/members` routes) takes the admin's one up, so its client
signs. Schema **34** (`0034_we_documents.sql`, also in `schema.sql`) keeps every
revision in `we_documents` (with `after_sequence`), the latest one's people in
`we_signed_members`, and the view `we_participants` — who is in We now — that delivery,
`GET /v1/we`, We files and deletes read.

`GET /v1/we/revisions`, signed by an active device, answers the signed lists the account
may see, oldest first, each the document with its `after_sequence`:

```json
{"revisions": [{"group_id": "we", "revision": 1, "…": "…", "after_sequence": 0}]}
```

A member of We, the server admin, and whoever the latest list names or signed see every
list; someone a list took off sees them up to that one; anyone else gets `{"revisions": []}`.

### Writing to We

`POST /v1/we/messages`, signed by an active device of a member, carries the copies
of **one** message:

```json
{"copies": [{"message_id": "...", "sender_account_id": "...", "...": "an envelope"}]}
```

- Each copy is an ordinary [message envelope](#messages), sealed for its recipient
  and signed by the sender, with a transport `message_id` of its own. There is one
  copy per member, the sender's own account included: that copy is how the
  sender's other devices and history get the message, and like every self-sync
  copy it is never pushed.
- A request holds 1 to 1,000 copies; a bigger We takes several requests for the
  same message.
- Every copy's `sender_account_id` and `sender_device_id` are the signer's, and a
  recipient appears once (otherwise `400`). A bad signature is `401`. A signer
  outside We gets `403` `"only members of We can write to it"`.
- The broker checks each recipient against the list as it is at that moment. A
  copy for an account outside We is not stored and comes back in `rejected` with
  `"not a member of We"`. A member that got no copy is named in
  `missing_account_ids`, so the client reads the list again and sends that member's
  copy (the same `client_message_id`, a new transport id).
- Copies are idempotent by transport id: the same copy again is accepted with its
  first `server_sequence` and stored once, and another envelope under a stored id
  is rejected with `"message id already exists with a different envelope"`.

```json
{
  "accepted": [{"message_id": "...", "recipient_account_id": "...", "server_sequence": 42,
                "accepted_at_ms": 1792562900000}],
  "rejected": [{"message_id": "...", "recipient_account_id": "...", "error": "not a member of We"}],
  "missing_account_ids": []
}
```

A member the admin removes gets no new copies and can no longer write; what its
devices already have stays there.

### Copies on the way in

A stored copy carries `chat_id: "we"` on inbox, live, history and admin reads. Schema
**21** keeps it in `encrypted_messages.chat_id` (`NULL` for a direct message). Since
[envelope v2](#envelope-v2) the sender puts `"chat_id": "we"` on each copy before sealing
it — it is in the signed canon and the AAD — and the broker refuses a copy without it
(and a direct message with it) as `400 chat_id_mismatch`; on a stored v1 copy the broker
set it, unsigned.

A We copy is announced like any message, and the push rate limit per recipient
device and sender counts We apart from direct messages. The alert is the same neutral one
(["What a push carries"](#what-a-push-carries-schema-27)): it names neither We nor the author.
APNs: `thread-id` and `apns-collapse-id` are `taos-we`, and the payload has
`"chat_id": "we"`. FCM: `data.chat_id` is `we` and the collapse key `taos-we`.

### The payload

Inside the ciphertext a We message is a `tao-silence-message` payload that says
`"chat": "we"`, with a `client_message_id` that all its copies share:

```json
{"version": "v1", "kind": "tao-silence-message", "chat": "we",
 "client_message_id": "uuid", "text": "Hello, everyone"}
```

A client puts a copy in We only when **both** say so: the envelope's `chat_id` (signed
on v2) is `we` and the decrypted `chat` is `we`. A copy where only one of them does is
acknowledged and dropped, so neither the broker nor a member can move a message
between We and a direct chat. The author is the envelope's `sender_account_id`,
whose signature the broker checked; clients name the author from `GET /v1/we`, or
from the account lookup once that person has left. The copies of one message
share `client_message_id`, and a device shows the message once.

### Message features in We (schema 22)

Everything a direct chat sends as a message or a change to one goes to We as copies
through `POST /v1/we/messages`, each payload with `"chat": "we"` and the deletion keys
on every copy:

- **Messages** with attachments (images, files, video, voice), a thread reply's
  `thread_root_id`, `forwarded_from`, a [contact card](#contact-cards). Binary
  attachments are uploaded once as a We file (`POST /v1/files` with
  `"chat_id": "we"`) and every copy carries the same descriptor.
- **Reactions** (`tao-silence-reaction` with `chat: "we"`): anyone's, on any message.
- **Edits** (`tao-silence-edit` with `chat: "we"`): applied only when the sender is the
  message's author.
- **Deletes** (`tao-silence-delete` with `chat: "we"`): the author's own messages,
  [Deleting Messages](#deleting-messages).

Messages notify (the receiving device writes the notification); reaction,
edit and delete copies use `push_behavior: "suppress"`. Not in We: read receipts,
streaming, live locations, buttons, `mini_app_action`, secret requests and pins.

## Groups (schema 33)

A group is a chat whose member list the server admin signs. It rides We's transport —
one sealed copy per member, all sent in one request, stored and delivered by the
broker without being read — and adds one thing: **the member list is a document the
admin's account key signs**, so clients and bots seal copies only to the accounts a
checked document lists, and the broker cannot add a reader. `docs/group-chats.md` has
the design and the reasons behind it. Brokers with groups list the capability
`groups`; there is no other switch, because only the admin makes a group.

- **Only the server admin** (`TAO_ADMIN_ACCOUNT_ID`, a person account) makes groups,
  chooses and changes their members, renames and archives them. Members add or remove
  nobody; a member may leave by itself.
- **Members** are people the admin picks, guests of the `outer`
  [circle](#account-circles-schema-25) included, and at most **one bot**: the group bot
  `TAO_GROUP_BOT_ACCOUNT_ID` (below). There is no limit on members or on the size of a
  group's files.
- A group is outside the roster and the contact snapshot, like We. **It is not a
  subscription**: members write to each other through the group without one, and a
  group adds none ([Subscriptions](#subscriptions)).
- A group's id is `grp_` and 22 base62 characters from a CSPRNG, chosen by the admin's
  client before the first signature. `_` is not base62, so a group id is never an
  account id, nor `we`.

### The group document

The admin's client builds every revision of a group and signs it with the admin
account's Ed25519 signing key. The canon is these lines joined by `\n`, with no
trailing newline:

```text
tao-silence:group:v1
group-id:{group_id}
revision:{revision}
previous:{previous}
admin-account-id:{admin_account_id}
title:{title}
archived:{true|false}
members:{account_id,account_id,...}
bot-account-id:{bot_account_id or empty}
issued-at:{issued_at}
```

On the wire it is JSON, with the signature (base64url, Ed25519 over the canon):

```json
{"group_id": "grp_…", "revision": 3, "previous": "hex", "admin_account_id": "…",
 "title": "Family", "archived": false, "members": ["…", "…"], "bot_account_id": "…",
 "issued_at": 1792600000000, "signature": "base64url"}
```

- `revision` starts at 1 and grows by 1. `previous` is the SHA-256 (lowercase hex) of
  the previous revision's canon, and empty for revision 1.
- `title` is 1 to 120 characters once trimmed, with no control characters and no line
  breaks.
- `members` are the people, account ids sorted by bytes, without repeats; empty only
  in an archived group. The admin is a member only when listed: it manages a group it
  is not in.
- `bot_account_id` is the group's bot, apart from the people, or `null` (an empty
  string reads the same) for none: that an account is the group's bot is the admin's
  signed word, not the broker's or the account's own.
- `issued_at` is in milliseconds.

**Leaving.** A member signs its own statement with its account key:

```text
tao-silence:group-leave:v1
group-id:{group_id}
account-id:{account_id}
revision:{revision}
issued-at:{issued_at}
```

```json
{"group_id": "grp_…", "account_id": "…", "revision": 3, "issued_at": 1792600100000,
 "signature": "base64url"}
```

`revision` is the revision it leaves (the latest its client saw). The statement holds
against that revision; the admin decides the next one afresh.

**A group's members** at revision *r* are the accounts revision *r* lists (people and
the bot), less those with a valid leave statement against *r*, less deleted accounts.
The broker, the clients and the bot all count it so. A [frozen](#frozen-accounts-schema-29)
member stays a member, but no copy for it is stored.

Clients and bots check documents with the same rules (the admin's
key by the rules of [Key bundle v2](#key-bundle-v2-schema-26), the group's admin and
the server's admin pinned, revisions only growing, `previous` matching the applied
revision when it is exactly the next one; docs/group-chats.md §4.1). The broker checks
the same signatures when it accepts a revision or a statement, so what it stores is
what clients check; but trust does not rest on it: a client seals no copy to an
account the checked document does not list, whatever the broker says.

### The group bot

`TAO_GROUP_BOT_ACCOUNT_ID` names the one bot a group may have. It
counts only while it names an existing account that declared `kind: bot` and is not
one of the broker's [server-trusted](#account-trust) bots: the broker would read what
is addressed to those. While it counts, `GET /v1/server-info` carries it for the
admin's client to offer:

```json
{"group_bot": {"account_id": "…", "display_name": "Assistant"}}
```

and leaves the field out otherwise. Members learn a group's bot only from its signed
document. The bot gets only what is addressed to it ([The payload](#group-payloads)):
it is never named in `missing_account_ids`.

### Reading groups

Every route here is signed by an active device. A group the account never was in, or
one that does not exist, is the same answer: `404 {"error": "group not found"}`.

`GET /v1/groups`:

```json
{"revision": 7, "admin": {…} | null, "manager": false, "groups": [Group, …]}
```

- `groups` are the groups the account is in or was in, oldest first; for the server
  admin (`"manager": true`) every group of the server, those it is not in and
  archived ones included.
- `revision` is the account's groups revision (below), 0 before its first change.
- `admin` is the server admin, with the keys that check its documents (an account as
  in `members` below), or `null` without one.
- `hand_over` lists the groups an earlier server admin signed the latest revision of, for
  that account only, while another account is the server admin: its client hands them over
  ([Handing over to a new admin](#handing-over-to-a-new-admin)). Those groups are in
  `groups` too, whether it is in them or not; the field is left out when empty.

`GET /v1/groups/{group_id}` answers one `Group`:

```json
{
  "group_id": "grp_…", "member": true, "archived": false,
  "document": {"…": "the latest revision the account may see"},
  "leaves": [{"group_id": "grp_…", "account_id": "…", "revision": 3,
              "issued_at": 1792600100000, "signature": "…"}],
  "members": [{"account_id": "…", "display_name": "Anna", "kind": "person",
               "signing_public_key": "…", "encryption_public_key": "…",
               "key_bundle": {…}}],
  "after_sequence": 4211
}
```

- `member` says whether the account is among the group's members now.
- `document` is the latest revision for whoever it lists and for the server admin;
  for a former member, the revision that stopped listing it: a former member sees
  nothing after that. Someone who left by statement is still listed until the admin's
  next revision, so it sees the latest revision and its own statement.
- `leaves` are the leave statements against `document`'s revision (none for a former
  member).
- `members` are the names and keys of everyone the document names — its members, its
  bot and its admin — so a client needs no account lookups; a deleted account has no
  keys and is left out. It is a hint: who is in the group is the document alone. A
  frozen account carries `"frozen": true`.
- `after_sequence` is the highest `server_sequence` the broker had stored when it
  accepted `document`: where a client draws the change in the chat.

`GET /v1/groups/{group_id}/revisions` answers the whole chain the account may see,
oldest first — every revision up to `document`'s, and every leave statement before
it — each with its `after_sequence`:

```json
{"revisions": [{"group_id": "grp_…", "revision": 1, "…": "…", "after_sequence": 0}],
 "leaves": [{"group_id": "grp_…", "account_id": "…", "revision": 1, "…": "…",
             "after_sequence": 4100}]}
```

A client reads it for a group whose revision it sees for the first time on this
device: it draws the changes in the chat and tells who was a member when (an
author must be a member at the time of its copy, docs/group-chats.md §4.3).

### Changing a group

`PUT /v1/groups/{group_id}`, signed by a device of the server admin:

```json
{"document": {"…": "the signed revision"}, "readd": ["account_id"]}
```

Revision 1 makes the group; every later one replaces the latest. The broker answers the
`Group` as the admin now sees it, or the first of these that applies:

| Status | `error` | When |
|---|---|---|
| `400` | `a group id is grp_ and 22 base62 characters`, `the document's group_id must be the route's`, `revision starts at 1`, `previous is empty for revision 1 only`, `previous is the SHA-256 of the previous revision's canon, lowercase hex`, `title must be 1-120 characters, without control characters or line breaks`, `members are account ids`, `members must be sorted by bytes, without repeats`, `a group that is not archived has members`, `admin_account_id is an account id`, `bots go in bot_account_id`, `issued_at is in milliseconds` | The document's shape |
| `403` | `only the server admin manages groups` | The signer is not the server admin |
| `403` | `the group's admin_account_id must be the server admin` | The document names another admin |
| `403` | `another admin manages this group` | The group was made by an earlier server admin: after `TAO_ADMIN_ACCOUNT_ID` changes, old groups keep their members until that admin hands them over ([Handing over to a new admin](#handing-over-to-a-new-admin)) |
| `400` | `a hand-over changes only the admin and moves nobody in` | An earlier admin's hand-over that adds somebody, renames, archives or names another bot, or lists accounts in `readd` |
| `401` | `invalid signature` | The signature does not hold under the server admin's key |
| `404` | `group not found` | A revision above 1 for a group that does not exist |
| `409` | `group exists` | Another revision 1 for an id that is taken |
| `409` | `group revision conflict` | `revision` is not the latest + 1, or `previous` is not the latest's hash: another edit came first; the client reads the group again and retries |
| `409` | `member left; list it in readd to add back` | The document lists an account that left against the latest revision, and `readd` does not name it: a stale admin client must not undo a leave it has not seen |
| `404` | `account not found` | A member is not an account (or was deleted) |
| `400` | `bots go in bot_account_id` | A member is a bot |
| `400` | `only the group bot can join groups` | `bot_account_id` is not the group bot that counts (above) |

The same revision sent again — a retry — is answered as it was, without a change.
Two edits made at once from the same revision: one passes, the other gets `409`.

<a id="handing-over-to-a-new-admin"></a>
### Handing over to a new admin

A group and We's signed list belong to the admin that signed them. When the operator
changes `TAO_ADMIN_ACCOUNT_ID`, they stay as they are — messages go on, nobody changes who
is in them (`403 another admin manages this group`, `another admin signed We's members`) —
until the earlier admin's own client hands them over. That is the next revision, signed by
the earlier admin, that names the server admin:

- exactly the latest revision + 1, `previous` its hash, the same `group_id`, `title` and
  `archived`, the same bot or none, and only people the latest revision lists (those who
  left against it and deleted accounts may go; nobody comes in);
- `admin_account_id` is the server admin now; the signature is the earlier admin's account
  key over the canon, as for any revision.

The earlier admin's device sends it as any revision — `PUT /v1/groups/{group_id}` (with no
`readd`) or `PUT /v1/we/document` — and the broker takes it from the account that signed
the latest revision, when that account is no longer the server admin and the document names
the one who is. From then on the server admin signs the next revisions. A retry is answered
as it was. An earlier admin whose account is deleted can hand nothing over: those groups and
We stay as they are.

- **Telling the earlier admin.** `GET /v1/groups` lists its groups in `hand_over`, and
  `GET /v1/we` says `"hand_over": true`, while it signed the latest revision and is not the
  server admin. At start-up, while anything waits, the broker takes the groups revision one
  up for each earlier admin concerned and for the server admin, so their clients read again.
  Its client asks first — "Hand over to the new admin?", with the new admin's name and short
  id, since a name is the broker's word — and on **Hand Over** signs one hand-over per group
  and one for We.
- **Server Admin** shows what waits under **Waiting for hand-over** (`hand_over` in the
  snapshot); it cannot hand anything over itself.
- **Members' clients** take a hand-over by the shared code's decision (`hand_over`, with the
  previous admin's key) or, on a device that did not see it come, through the chain: each
  revision is signed by its own admin, or — a hand-over — by the admin of the revision before
  it, and another admin's revision counts only right before its hand-over. The group's admin
  pin moves to the new admin, and so does the server admin pin when the previous admin held
  it; the earlier admin stays one whose groups are not another admin's (rule 3). The chat
  draws "{name} now manages the group" (or We), and while a group or We waits for its
  hand-over, a line at the end of its chat and in Group Info says it is frozen. A document of
  another admin that is no hand-over is not applied.

### Leaving a group

`POST /v1/groups/{group_id}/leave`, signed by a device of the member:

```json
{"statement": {"…": "the signed leave statement"}}
```

The statement's `group_id` is the route's and its `account_id` the signer's (`400`
otherwise), its signature holds under the signer's key (`401`), and its `revision` is
the group's latest (`409 group revision conflict`: the client reads the group and
signs again). The admin does not leave by statement: it issues a revision without
itself (`400 the admin leaves with a revision without itself`). An account not among
the members gets `403 only members can leave this group`. The broker answers the
`Group`; leaving again against the same revision is answered as it was.

From then on the account gets no copy and cannot write; the admin's client issues the
next revision without it when it next starts (docs/group-chats.md §6.2).

### Writing to a group

`POST /v1/groups/{group_id}/messages`, signed by an active device of a member (people
and the bot), carries the copies of **one** message, exactly as
[Writing to We](#writing-to-we):

```json
{"copies": [{"message_id": "...", "sender_account_id": "...", "...": "an envelope"}]}
```

- Each copy is an ordinary [v2 envelope](#envelope-v2-schema-30) sealed for its
  recipient, with `"chat_id": "grp_…"` — the group's id, signed — on every copy. A copy
  whose `chat_id` is another chat's is `400 chat_id_mismatch`; a group copy sent to
  `POST /v1/messages` is refused the same way.
- 1 to 1,000 copies per request, up to 32 MiB of body; a bigger group takes several
  requests for the same message. That is transport, not a limit of the group.
- Every copy's `sender_account_id` and `sender_device_id` are the signer's, and a
  recipient appears once (otherwise `400`). A bad signature is `401`.
- A signer that never was in the group gets `404 group not found`; one that is not a
  member now (it left, the admin removed it, or the admin who is not in it) gets
  `403 only members can write to this group`; an archived group gets
  `403 group is archived`. Nothing is stored then.
- A copy for an account that is not a member is not stored and comes back in
  `rejected` with `"not a member of this group"`; one for a frozen member with
  `"account_frozen"`. A **person** among the members without a copy is named in
  `missing_account_ids`, so the client reads the group, checks the document and seals
  the missing copies under the same `client_message_id`. **The bot is never named
  there**: it gets only what is addressed to it.
- Copies are idempotent by transport id, as in We; the answer is We's
  (`accepted`, `rejected`, `missing_account_ids`).

The broker checks every copy's Ed25519 signature with its database unlocked: it reads
the signer's key, checks the copies, and only then stores them in one transaction,
in which it checks the members again. A thousand copies do not hold up anyone else's
request. (`POST /v1/we/messages` does the same.)

### Group copies on the way in

A stored group copy carries `chat_id: "grp_…"` on inbox, live, history and admin
reads, in `encrypted_messages.chat_id` as We's. A new member sees messages from the
time it started getting copies. History follows `TAO_HISTORY_LIMIT` as for any chat.

### Group payloads

Inside the ciphertext a group message is a `tao-silence-message` (a reaction, edit or
delete its own kind) that says `"chat": "grp_…"` with a `client_message_id` all its
copies share, exactly as in We ([The payload](#the-payload)). One field is new:

```json
{"version": "v1", "kind": "tao-silence-message", "chat": "grp_…",
 "client_message_id": "uuid", "text": "@Assistant what's the weather tomorrow?",
 "addressed_to": ["<the bot's account id>"]}
```

- **`addressed_to`** are the accounts the message is addressed to, set by the sender's
  client: whoever the user picked in the composer's `@` suggestions (while the `@Name`
  token stays in the draft), and the group bot when the message replies in a thread
  whose root the bot wrote or whose root was addressed to it, or quotes a message of the bot. A recipient guesses
  nothing: a message is addressed to it when its own account id is in the list. Only
  `tao-silence-message` has it; a reaction, edit or delete is addressed by its target.
  Addressing a person only addresses; the group notifies everyone anyway.
- **`history`** is only in the bot's copy of a message addressed to it: the group's
  messages since the previous message addressed to the bot, in order, each
  `{client_message_id, author_account_id, sent_at, text, thread_root_id?,
  attachments?}` as they stand now (edits applied, deleted ones left out;
  `attachments` with the group files' keys). The broker never sees it.
- **Who seals to the bot** (`sealsForBot`, docs/group-chats.md §7.1): a message only
  when the bot is in `addressed_to`; a reaction when its target is the bot's message or
  one addressed to the bot; an edit when its target was addressed to the bot; a delete
  always; nothing else.

The features are We's ([Message features in We](#message-features-in-we-schema-22)):
attachments as group files only, thread replies, forwarding, contact cards,
reactions, and edits and deletes of one's own messages. A client applies an edit or a
delete only from the message's author. Messages `notify` the receiving device;
reactions, edits, deletes and the sender's own copy are `suppress`. Not in groups:
read receipts, streaming, typing, buttons, `mini_app_action`, secret requests, pins
and calls.

### The chat's revision in a payload

Whether the author of a group or We copy was in the chat is decided by the member list
the **sender** sealed under, which it names inside the ciphertext — not by the broker's
`server_sequence` and `after_sequence`, which the broker sets. Every payload a client or a bot sends into a group or We — a message, a
reaction, an edit, a delete — carries:

```json
{"version": "v1", "kind": "tao-silence-message", "chat": "grp_…",
 "client_message_id": "uuid", "text": "Hello",
 "chat_revision": {"revision": 7, "hash": "<hex SHA-256 of revision 7's canon>"}}
```

- `revision` and `hash` are the latest checked [group document](#the-group-document) the
  sender applied when it sealed (for We, the latest [signed list](#wes-signed-member-list-schema-34));
  `hash` is the lowercase hex SHA-256 of its canon, as `previous` is. Each round of a send
  (a member the broker names missing, a refused copy) reads the group again and stamps the
  revision it now seals under. In We before the first signed list there is no field.
- The broker cannot see or change it. It is not in the envelope canon: the envelope's
  signature already covers the ciphertext.

**The receiver** judges another author's copy against the chain it checked (the applied
revision `a` the highest; leave statements with it) — `chat_revision_verdict` of the shared
code, docs/group-chats.md §6.1, the same in tao-core, the bot library and both Apple clients:

| The payload | Verdict | What happens |
|---|---|---|
| no field, and no list is held (We before its first) | `legacy` | judged by `server_sequence` as before |
| no field, envelope `sent_at` before 2026-12-28T00:00:00Z | `legacy` | judged by `server_sequence` as before |
| no field, `sent_at` at or after it | `outdated` | dropped, with the line "A message from {name} is not shown: their TaoS needs an update" |
| `revision` < 1, or `hash` not 64 lowercase hex digits | `mismatch` | dropped |
| revision `r` held, `hash` not `r`'s | `mismatch` | dropped, and the device reads the chat again (a forked member list) |
| `r` held, its members and bot do not list the author | `not_member` | dropped |
| `r` held, the author left against `r`, or is not in `a`'s effective membership | `removed` | dropped, with the line "A message from {name}, sent before they were removed from the group (We), is not shown" |
| `r` held, otherwise | `accept` | shown |
| `r` not held, `r` > `a` | `hold` | the device reads the chat; until `r` is applied the copy is kept aside, acknowledged and unseen, with the line "A message is waiting for the member list to update"; it is judged again whenever the groups or We change, and dropped after 7 days with "A message was not shown: the member list it names never arrived" |
| `r` not held, `r` < `a` | `accept` when the author is in `a`'s effective membership, else `removed` | as above |

The lines are drawn only for messages (`tao-silence-message`), one per copy, where the copy
would have stood; reactions, edits and deletes are dropped or held silently. The sender's
own copies are its own and are not judged. A tombstone (`tao-silence-delete`) carries the
field but is applied before the chat's route, by its author's own messages alone, so a
removed member can only delete what it wrote. An `accept` whose author the old rule would
not have counted makes the device read the chat's members again; `server_sequence` stays
only the order in the chat.

The date is two weeks after the clients that send the field. A sender
whose `sent_at` is older than it still counts by the old rule; `sent_at` is the author's
signed word, so a client that writes an old `sent_at` on purpose is judged by
`server_sequence`, which is no worse than before.

### Group files

A group's file is uploaded **once**, by a member, as a group file:
`POST /v1/files/raw/{group_id}` or `POST /v1/files` with `"chat_id": "grp_…"`
([Opaque file transport](#opaque-file-transport)). It is stored with
`encrypted_files.chat_id` the group's id and the uploader as its recipient, under
`.../<owner account>/group/<file_id>.enc`. Its uploader and the group's members now
read it, the bot included (which has its key only when a copy addressed to it carried
it); an account that left or was removed no longer reads what it had not downloaded.
Uploading takes a member of a group that is not archived (`404`/`403` as for
writing). A server-trusted bot's file routes never take a group (`400`).

The file's AES-256-GCM key is never in the upload or the database: it is in the
descriptor's `blob` inside each copy's text, and each copy is sealed to its member,
so every member's copy is its own wrap of the key. A file above 64 MiB goes in parts,
each an ordinary group file with a `file_id` of its own, all under the file's one key
and each with its own nonce ([Big files in parts](#big-files-in-parts)): the
descriptor's `parts` list them in order, the top `size_bytes` counts the whole
plaintext and a part's its ciphertext. A file up to 64 MiB keeps one `file_id` and no
`parts`. The broker is the same for both.

### Read state and deleting

- `PUT /v1/chats/{group_id}/read` keeps the account's position in a group, and
  `GET /v1/read-state` lists it with `"peer_account_id": "grp_…"`
  ([Read State](#read-state-schema-24)), for a member or a former member; anyone else
  gets `404 group not found`. Groups have no read receipts.
- `POST /v1/messages/delete` with `"chat_id": "grp_…"` deletes the signer's own
  messages, as in We ([Deleting Messages](#deleting-messages)): another's message is
  refused (`refused_client_message_ids`), a root takes its thread. The signer must be
  a member now (`404`/`403` as for writing; an archived group allows it).

### When groups change

Every accepted revision and leave statement takes the groups revision
(`account_group_state`) one up for everyone it touches: whoever the latest revision
listed before it, whoever it lists now, and the server admin, for a revision; the
group's members and the admin, for a leave. A deleted account's groups count as
changed for their other members and the admin.

- `GET /v1/inbox/{device_id}` adds `groups_revision` once it is above 0; a client
  reads `GET /v1/groups` when it grows, as it reads the read state on
  `read_state_revision`.
- A live socket opened with `?groups=1` gets the account's revision when it connects
  (once it is above 0) and then `{"type": "groups", "revision": n}` on every change.
  Older clients do not ask and see no such frame.
- A change of members sends no push.

### Group pushes

A group copy is announced as a We copy is, by the group
([What a push carries](#what-a-push-carries-schema-27)): the APNs alert is the
neutral one the device localizes, `thread-id` and `apns-collapse-id` are
`taos-grp_…`, and the payload has `"chat_id": "grp_…"`; FCM carries `data.chat_id`
`grp_…` and the collapse key `taos-grp_…`. Neither carries the group's title or the
author's name: the device writes them from its own copy of the signed document.
Reactions, edits, deletes and the sender's own copy push nothing. The push rate limit
counts a group's messages per recipient device **and group**, whoever wrote them, so a
group of ten talking wakes a phone once per window, not ten times. A bot gets no push. A member who
[muted](#muted-chats) the group gets none.

### Schema

Schema **33** (`0033_groups.sql`, also in `schema.sql`): `groups` (each group's latest
revision), `group_revisions` (every revision as signed, with `after_sequence`),
`group_members` (everyone a revision listed, with `removed_revision` — `NULL` while
the latest lists it — and `is_bot`; no foreign key to `accounts`, a deleted account
stays in the documents), `group_leaves` (the statements, with `after_sequence`),
`account_group_state` (the groups revision) and the view `group_participants` (the
members now). Copies and files are ordinary rows with `chat_id` `grp_…`. Every
statement is `IF NOT EXISTS`, so the migration runs on every start.

## Bot API (server-trusted bots)

The Bot API is a simpler, non-E2E surface for bots. A bot is still an ordinary
`accounts` row (so humans add it by account id and clients render its messages
unchanged), but the server generates and holds the bot's Ed25519 + X25519 private
keys and does all crypto on its behalf. Bot authors only ever send and receive
plaintext, authenticated by a bearer token — no signatures, key files, prekeys, or
WebSockets. **Bot chats are deliberately not end-to-end encrypted.**

Key custody: bot private keys are encrypted at rest under `TAO_BOT_MASTER_KEY`
(base64url of 32 bytes; the server refuses bot operations if it is unset). A
DB-only leak without the master key does not expose bot keys; a full server
compromise does. Human-to-human E2E is unaffected.

Provisioning is admin-gated (`x-tao-admin-token`, same as the moderation API):

```text
POST   /v1/bot-api/bots                              -> {account_id, device_id, token, signing_public_key, encryption_public_key}
POST   /v1/bot-api/bots/{account_id}/tokens          -> mint an additional token (rotation)
GET    /v1/bot-api/bots/{account_id}/tokens          -> list token metadata (never the raw token)
DELETE /v1/bot-api/bots/{account_id}/tokens/{token_id}
```

The raw token is shown once at creation; only its sha256 is stored. Multiple
active tokens allow zero-downtime rotation; revoked tokens stop authenticating.

The bot then uses `Authorization: Bearer <token>` (or `x-tao-bot-token`):

```text
GET    /v1/bot-api/whoami                             -> {account_id, device_id, display_name}
PUT    /v1/bot-api/profile        {display_name, avatar, accepts_calls?}
POST   /v1/bot-api/mini-apps     {recipient_account_id, title, html, pinned?: false, icon?: {mime_type, data_b64}} -> {app_id, instance_id, title, url}
PATCH  /v1/bot-api/mini-apps/{instance_id}      {title?, icon?: {mime_type, data_b64} | null, html?} -> instance summary
GET    /v1/mini-apps/{instance_id}/icon        signed recipient -> raster image bytes
DELETE /v1/bot-api/mini-apps/{instance_id}      bot-owned instance -> {deleted_instance_id}
GET    /v1/mini-apps                          signed recipient -> {instances: [...]}
PUT    /v1/mini-apps/{instance_id}/pin         signed {pinned: boolean} -> instance summary
GET    /v1/bot-api/mini-apps/{instance_id}/state
PUT    /v1/bot-api/mini-apps/{instance_id}/state {expected_version, state}
GET    /v1/bot-api/mini-apps/{instance_id}/events
POST   /v1/bot-api/mini-apps/{instance_id}/events/ack {event_ids}
GET    /v1/bot-api/mini-apps/events?wait=0&limit=100  every owned instance -> {events: [...]}
POST   /v1/bot-api/mini-apps/events/ack {acks: [{instance_id, event_id}]} -> {acked: [...]}
GET    /v1/mini-apps/{instance_id}/state        signed recipient request
PUT    /v1/mini-apps/{instance_id}/state        signed recipient request
POST   /v1/mini-apps/{instance_id}/events       signed {event_id, event}
POST   /v1/mini-apps/{instance_id}/launch       signed -> {ticket, expires_at, url}
GET    /mini-apps/{instance_id}?ticket=…        consumes one-use launch ticket; serves sandboxed HTML
POST   /v1/bot-api/messages       {recipient_account_id, plaintext_b64, push_behavior?, push_image_url?}
POST   /v1/bot-api/broadcast      {plaintext_b64, push_behavior?, push_image_url?} -> {recipient_count, message_ids, blocked, frozen}
GET    /v1/bot-api/updates?wait=25                    -> {updates: [{message_id, sender_account_id, sender_display_name, sent_at, plaintext_b64, ...}], cursor?}
POST   /v1/bot-api/updates/ack    {message_ids}
POST   /v1/bot-api/calls          {recipient_account_id, media?} -> {call, livekit, key}   (see Calls)
GET    /v1/bot-api/calls?after=0&wait=25                -> {calls: [...], cursor}
POST   /v1/bot-api/calls/{call_id}/answer               -> {call, livekit, key}
POST   /v1/bot-api/calls/{call_id}/end   {reason}       -> {call}
```

`POST /v1/bot-api/messages` takes base64url plaintext; the server encrypts it for
the recipient's `encryption_public_key`, signs the envelope as the bot, and fans
it out through the normal delivery path (inbox, live, history, APNs, pruning). It
requires an accepted subscription with the recipient — **open consent**: a bot may
message anyone who has added it. Adding a bot (calling `request_subscription`
toward a bot account) is auto-accepted server-side, so there is no bot-side accept
step; revoking the subscription mutes the bot. Set `push_behavior` to
`suppress` for a quiet message (or broadcast): the server still stores and
delivers it through inbox, live delivery and history, but does not create an
APNs alert. Omitting the field keeps the normal notification behavior, whatever
the plaintext's kind: a server-trusted bot marks its reactions, edits, read
receipts and deletes `suppress` as any sender does ([Messages](#messages)). The
admin send endpoint accepts the same delivery hint.

`POST /v1/bot-api/broadcast` sends one plaintext to every account that has
added the bot, that is every account with an **accepted** subscription to it.
It is a fan-out over the same 1:1 path, not a channel: the server encrypts and
signs a separate envelope per subscriber, so each copy has its own `message_id`
and is stored, delivered, pushed and pruned like a `POST /v1/bot-api/messages`
send. The push fields apply to every copy. A subscriber whose subscription or
account disappears between the audience query and its send is skipped, and the
response counts only the copies that were sent: `recipient_count` and
`message_ids` in audience order. The audience is capped at 5000 subscribers; a
larger one is refused as a `400` before anything is sent. Unlike the two
message-send routes, this route keeps the default 6 MiB request-body limit.

`GET /v1/bot-api/updates` long-polls (`wait` seconds) and returns the bot's
pending inbox as server-decrypted plaintext. Delivery is at-least-once: messages
stay pending until acked via `POST /v1/bot-api/updates/ack`.

### Mini Apps (initial broker API)

#### Launchpad and pins

Brokers supporting discovery and persistent pins advertise **`mini-apps-launchpad`**
in addition to `mini-apps`. Clients hide the launchpad and pin controls when this
capability is absent; the existing ticketed launch remains unchanged.

`GET /v1/mini-apps` is signed by the recipient account (no account ID parameter).
It returns only that account's instances with a currently accepted subscription
to the owning bot. With `mini-apps-order`, pinned entries come first, sorted by
`position` then pin time (descending); unpinned entries sort by `position`, then
creation time/insertion order (newest first). Older brokers use newest-first order:

```json
{"instances":[{"instance_id":"opaque-instance-id","title":"Pi status","bot_account_id":"bot-account-id","created_at":1792482222000,"pinned_at":1792482222000,"icon_sha256":null,"position":0}]}
```

`created_at` and `pinned_at` are Unix milliseconds (legacy brokers: seconds); `pinned_at` is explicitly `null`
when unpinned. An empty list is `{"instances":[]}`. Clients show pinned entries
first and the other entries below them, preserving the broker's order within each
section. Native clients use a springboard grid of app icons and two-line titles;
bot identity remains available in accessibility labels, tooltips, or context menus.
An open app owns its gestures: phones show it over the whole screen (a full-screen
cover on iOS, a full-size dialog on Android) with no swipe that closes it — a finger
drawing or panning inside the page must never dismiss it — and it closes with its
Close button. Its header leads with the app's icon: on iOS the icon alone stands at
the top left, since an inline title beside the buttons had room for one letter;
Android and Windows put the name beside it.

`PUT /v1/mini-apps/{instance_id}/pin` takes `{"pinned":true}` or
`{"pinned":false}` and returns the same single summary object as above (no
wrapper). It checks recipient ownership and the active subscription atomically
with the write. Re-pinning preserves the existing timestamp; unpinning clears it.
Pins are account-wide across devices and do not change the app's state version.
Unavailable, foreign, revoked, or missing instances return HTTP 404 without
revealing whether another account owns them. Missing authentication is rejected;
non-boolean `pinned` is invalid input.

Bot publish accepts optional `pinned` (default `false`); `true` initializes the
new instance's pin timestamp. A bot cannot change a user's pin afterward through
the bot API. `DELETE /v1/bot-api/mini-apps/{instance_id}` requires the owning bot's
bearer token, returns `{"deleted_instance_id":"opaque-instance-id"}`, deletes
its instance/state/events, and removes the HTML app row only when no instance
remains. Missing or foreign instances (including a repeated deletion) return 404.
Deletion remains available after a subscription is revoked, so bots can clean up
finished panels; stale buttons and tickets cannot recover deleted content.

Schema version **12** adds nullable `mini_app_instances.pinned_at` via
`0012_add_mini_app_pinned_at.sql` in both implementations, preserving old instances
as unpinned.

#### Reordering and recipient deletion

Brokers advertise **`mini-apps-order`** for these signed client APIs; clients hide
reorder and delete actions without it. Schema **14**, migration
`0014_add_mini_app_position.sql`, adds `mini_app_instances.position INTEGER NOT NULL
DEFAULT 0`, initializing existing entries in their previous launchpad order per
account. Summary responses (list, pin and bot PATCH) include integer `position`;
clients accept its absence on older brokers.

`PUT /v1/mini-apps/order` takes `{"instance_ids":["second-id","first-id"]}` and
returns `{"instances":[...]}` in launchpad order. The account is the signer, never
a supplied account ID. Listed IDs form an ordered prefix; omitted own instances
retain their relative launchpad order after it. Pinned/unpinned grouping still
takes precedence over rank. Empty input preserves order. At most 1000 unique IDs
are accepted; duplicates/oversized arrays return 400, unknown/foreign IDs return
404. Validation and all rank writes are atomic: a rejected prefix changes nothing.
Every newly published instance and every transition from unpinned to pinned gets
`max(position)+1` for that recipient. A newly pinned/published-pinned app therefore
appears at the end of the pinned group (an unpinned publication ends its own group).
Repeated pin=true preserves both timestamp and rank. Unpinning is not deletion.

`DELETE /v1/mini-apps/{instance_id}` is signed by the recipient and returns
`{"deleted_instance_id":"opaque-instance-id"}`. It deletes this account's instance,
state and pending/acknowledged events, removing the app document/icon only when
its last instance disappears. It works after unsubscribing; missing/foreign IDs
return 404. Native clients require confirmation that the app and its data are
removed for this account on all devices. An old message button/ticket cannot
restore it. All later bot calls for the removed instance (state, event polling,
ack, PATCH, DELETE) return **404**: bots must treat this as **the person removed
it**, discard the old binding, and not automatically republish/re-pin it. The Bot
SDK needs no new method: its existing HTTP error exposes status 404.

The launchpad does not grant new WebView capabilities: pin controls
are native chrome, HTML still needs a single-use launch ticket, and the bridge
remains bound to the opened instance.

#### Icons and editable app metadata

Brokers advertise **`mini-apps-icons`** separately. Without it, clients do not
fetch icons and show a stable colored initial tile instead. Existing launchpad
brokers may omit `icon_sha256`; clients treat that as null.

Publish accepts optional `icon`:

```json
{"mime_type":"image/png","data_b64":"<canonical standard base64 or unpadded base64url>"}
```

Allowed types are exactly `image/png`, `image/jpeg`, `image/webp`; magic bytes
must match the MIME type, and the image must decode successfully. SVG, URLs,
corrupt images, non-square images, and oversized payloads are rejected with 400.
The decoded **file bytes** must be at most **65536** bytes (64 KiB), with a
maximum base64 length of 87384 characters. **256×256 is recommended**; a side may
be 1–1024 pixels (the pixel bound protects native decoders from expansion bombs).
Stored bytes are not transcoded; the hash is their lowercase hexadecimal SHA-256.
Icons are server-readable app metadata, not encrypted message attachments.

`PATCH /v1/bot-api/mini-apps/{instance_id}` requires the owning bot's bearer token:

```json
{"title":"New title","icon":{"mime_type":"image/webp","data_b64":"..."}}
```

All fields are optional. Omitted fields are preserved; `icon:null` clears the
icon. `title:null`, blank titles, and titles longer than 120 characters are
invalid. `{}` is a no-op returning the current summary. Updates are atomic and
return the same summary shape as list/pin, including `icon_sha256` (or null).
A valid request for a missing/foreign instance returns 404. The metadata belongs
to the app row, so all its instances share it; instance IDs, pins, creation time,
state/version, and events are unchanged. An owning bot may update after unsubscribe.
HTML is unchanged unless explicitly provided as below.

The same PATCH also accepts **`html`**, replacing the existing app document
without republishing, allocating a new instance, or invalidating posted buttons:

```json
{"html":"<!doctype html><html><body style=\"color:blue\">Updated board</body></html>"}
```

It uses exactly the publish validation: at most **262144 UTF-8 bytes** (256 KiB),
and a case-insensitive `<html` or `<!doctype` document marker. This is the same
bounded document check, not a full HTML parser. Explicit `html:null`, non-strings,
empty strings, fragments without a document marker, and oversized HTML return
400. If any field fails validation, all title/icon/HTML changes roll back.
Omitting `html` preserves the current page. The response remains the summary,
without an HTML field. No schema migration beyond version 13 is needed.

The next ticketed page GET reads the current app row and returns the replacement
with `Cache-Control: no-store`; launch tickets do not snapshot the HTML. All four
native clients request a fresh ticket URL on each open and do not reuse HTML
across launches (Apple: ephemeral WebView + reloadIgnoringLocalCacheData;
Android: LOAD_NO_CACHE + a fresh WebView; Windows: fresh WebView2 and ticket URL,
respecting no-store). An already-open page is not hot-swapped: close and reopen
the Mini App, without restarting the messenger. Icon hash caching is separate.
This extension requires the updated broker; earlier PATCH implementations can
ignore unknown `html` fields, so deploy the broker update before using it.

`GET /v1/mini-apps/{instance_id}/icon` uses the normal signed client headers and
same recipient/accepted-subscription authorization as list/pin. It returns raw
image bytes and their `Content-Type`, `Cache-Control: private, no-store`,
`X-Content-Type-Options: nosniff`, and a sandbox CSP. Missing icon/instance,
another recipient, or revoked subscription returns 404; unsigned requests fail.
No public icon URL is introduced. Native clients maintain bounded, account/server
scoped memory caches keyed by hash and verify the returned bytes against it;
a changed hash triggers a new signed fetch, a null hash displays the fallback.
The page never fetches the icon or receives signing material.

Schema/user_version **13** adds nullable `mini_apps.icon_mime_type`, `icon_data`
(BLOB), and `icon_sha256` via the `0013_add_mini_app_icon_*` migrations. Existing
apps start without an icon. The broker validates images with the `image` crate,
with only PNG/JPEG/WebP enabled, for bounded image validation.

#### Publishing, state, and launch

A token-authenticated bot can publish one bounded HTML document for an account
that has accepted its subscription. `POST /v1/bot-api/mini-apps` creates a
server-readable app and a recipient-scoped instance. The response URL is an
opaque locator, not authorization: the page is served only after the recipient
obtains a signed launch ticket with `POST /v1/mini-apps/{instance_id}/launch`.
Launch tickets are bound to the recipient account and device, expire after 30
seconds, and can be consumed once. The broker only returns the page; clients
must open it in an isolated sandbox and must not expose account keys or bot
credentials to the document.

Published HTML is limited to 256 KiB and is served with a restrictive CSP
(`sandbox allow-scripts`, no network connections, no forms, no navigation base).
The broker stores it in plaintext. Do not put secrets in the document. Initial
state is `{}`. Bot-authenticated state reads and writes are scoped to the
publishing bot and instance. The signed recipient state routes are scoped to the
instance recipient and also require the accepted bot subscription; clients call
them only through the native Mini App bridge, never by exposing signing material
to app JavaScript. Writes include `expected_version`; stale writes return `409
mini_app_state_conflict`. State is JSON object data capped at 64 KiB.

`POST /v1/mini-apps/{instance_id}/events` stores a recipient-authenticated
JSON event for the owning bot. Event ids make retries idempotent; reusing an id
with different content returns `409 mini_app_event_conflict`. Bot-authenticated
GET returns up to 100 pending events, and POST `/events/ack` acknowledges up to
100 ids. Events are capped at 16 KiB. They are not injected into visible chat.

#### One event stream per bot

Brokers advertise **`mini-apps-events`** for two bot-token routes that read and
acknowledge the events of **every** instance the calling bot owns, so a bot with an
instance per person per app does not poll each instance. The per-instance routes
above stay; both see the same pending events.

`GET /v1/bot-api/mini-apps/events?wait=<seconds>&limit=<n>` returns the bot's pending
(unacknowledged) events, oldest first (`created_at`, then `instance_id`, then
`event_id`), each in the per-instance shape, which carries its `instance_id`:

```json
{"events":[
  {"event_id":"e1","instance_id":"instance-a","sender_account_id":"alice-account-id","event":{"type":"toggle"},"created_at":1792482222000},
  {"event_id":"e2","instance_id":"instance-b","sender_account_id":"bob-account-id","event":{"type":"toggle"},"created_at":1792482223000}
]}
```

`limit` is an integer from 1 to 100 (default 100). `wait` is a number of seconds
from 0 to 30 (default 0), plain digits with an optional decimal fraction (`25`,
`0.5`). Anything else — out of range, a sign, an exponent, empty — is `400` with
`{"error":"limit must be an integer from 1 to 100"}` or
`{"error":"wait must be a number of seconds from 0 to 30"}`. When events are pending
the answer is immediate. Otherwise the request is held until an event is stored for
one of the bot's instances (`POST /v1/mini-apps/{instance_id}/events` wakes it at
once, in process) or the wait runs out, and then answers `{"events":[]}`. Another
bot's events are never returned and never end the wait. A held request re-reads at
least every 5 seconds as a fallback. Missing or invalid bearer tokens are `401`.

`POST /v1/bot-api/mini-apps/events/ack` acknowledges across instances by pair: an
event is named by its instance and its id, as the per-instance ack names the
instance in its path.

```json
{"acks":[{"instance_id":"instance-a","event_id":"e1"},{"instance_id":"instance-b","event_id":"e2"}]}
```

At most 100 pairs: more is `400 {"error":"at most 100 mini-app events may be
acknowledged"}`, and a pair missing either field is `400`. Like the per-instance ack
skipping unknown ids, a pair of an instance the bot does not own (another bot's, or
one the person removed), an unknown event or one already acknowledged is skipped,
not an error, so one removed instance never blocks a batch. The answer lists exactly
the pairs this call acknowledged, in request order, each once:

```json
{"acked":[{"instance_id":"instance-a","event_id":"e1"}]}
```

**Events do not pile up** (schema 27's broker). The broker deletes an acknowledged event
7 days after `acked_at` and an event nobody acknowledged 30 days after `created_at` —
the Server Admin app's command records included — sweeping at start and every hour. A
replay of an `event_id` older than that is a new event. Nothing else changes: there is
no limit on how many events a page sends.

Delivery stays at-least-once: an event is returned by every read until it is
acknowledged. There is no schema or `user_version` change: `schema.sql` adds the
partial index `idx_mini_app_events_bot_pending` on `mini_app_events (bot_account_id,
created_at, instance_id, event_id) WHERE acked_at IS NULL`, which the broker creates
on start in an existing database too, since every column is as old as the table.

A bot launches an instance from a `tao-silence-message` plaintext by adding a
structured action; the broker never interprets this client-only payload field:

```json
"mini_app_action": {
  "type": "mini_app",
  "title": "Open Pi",
  "instance_id": "<opaque instance id>"
}
```

Clients render an explicit button and, on tap, request a device-bound launch
ticket. They must validate the action type and instance id, never navigate to a
URL supplied in a message, and must not auto-open an app when the message arrives.

`GET /v1/server-info` advertises `"server-trusted-bots"` and `"mini-apps"` in
its `capabilities` list when those APIs are available, and `"mini-apps-events"`
with the per-bot event stream; `"ai-gateway"` is added
when configured. The wire protocol version is unchanged (`v1`) — bot envelopes
are byte-identical to human ones.

## Browser Clients

The signing headers (`x-tao-*`) work from a browser `fetch`, but a browser
`WebSocket` cannot set custom headers, and a browser-hosted client calls the API
cross-origin. The broker therefore:

- Serves permissive CORS on every route (safe because each request is
  individually signed — there is no cookie or ambient authority for CORS to
  protect).
- Mints single-use, short-lived live tickets so a browser can open the live
  WebSocket without signing headers.

Mint a ticket with a normal signed request:

```text
POST /v1/live-tickets
```

```json
{
  "ticket": "base64url",
  "account_id": "base62",
  "device_id": "browser-device",
  "expires_at": 1790000030
}
```

Then open the live socket with the ticket in the query string:

```text
GET /v1/live/{device_id}?ticket=<ticket>
```

The ticket is bound to the signing account and device, expires in 30 seconds,
and is consumed on first use. Native clients and bots keep using the signed
WebSocket handshake; the `?ticket=` form is an alternative, not a replacement.
The browser-only reference client is served at `GET /app`.

Presence response:

```json
{
  "account_id": "base62",
  "online": true,
  "online_device_ids": ["echo-bot-device"]
}
```

Send-message response:

```json
{
  "message_id": "uuid",
  "delivered_device_ids": ["macbook", "iphone"],
  "server_sequence": 41,
  "accepted_at_ms": 1790000000123
}
```

`server_sequence` is assigned once and remains unchanged for idempotent retries.
When mirroring an outbound message to sibling devices, clients put this original
sequence into encrypted `sync_server_sequence`; the self-sync envelope's later
transport sequence must not move the outbound message behind a fast reply.

The server emits each accepted envelope over live WebSockets for matching online
recipient devices and leaves pending inbox rows for every recipient device until
each device acks. Same-account self-sync envelopes are delivered only to sibling
devices, not back to the sending device.

## Account Transfer QR

Moving an account to another device uses a passwordless transfer payload. The raw private keys
travel in the clear inside the payload — there is no passphrase, so whoever scans it can copy the
account. The QR code encodes a `taos://transfer-account?payload=<base64url>` URL (too long for a
[Baukode](#baukode), so this one stays a QR code) whose payload is:

```json
{
  "version": "v1",
  "kind": "tao-account-transfer",
  "created_at": 1718764800,
  "device_id": "new-device",
  "label": "MacBook",
  "account_id": "base62",
  "server_url": "https://chat.example.org",
  "account": {
    "version": "v1",
    "signing_private_key": "base64url",
    "encryption_private_key": "base64url"
  }
}
```

On a broker that lists `transfer-v2` this QR code is no longer shown: the same payload travels sealed
through the broker instead ([Account transfer v2](#account-transfer-v2-schema-46)), and everything
below about the payload holds for it there too.

The server never receives this payload. Importers accept either the full `taos://transfer-account`
URL or the bare base64url body, and reject it if the embedded keys don't reproduce `account_id`.

**A reissued account** ([key rotation](#key-rotation)) is no longer named by the hash of its signing
key, so nothing in the keys alone ties them to the id — and the id is public: anyone could write a
payload with someone else's `account_id`, their own keys and `"key_generation": 1`. Such an account's
payload therefore carries, besides `"key_generation": N` (above 0) and
`"previous_encryption_private_keys": ["base64url", …]` (oldest first) in `account`, its **`key_chain`**
at the top level — the N rotation records exactly as the broker serves them (`GET /v1/accounts/{id}`,
`GET /v1/devices`):

```json
{
  "account_id": "base62",
  "key_chain": [
    {"generation": 1, "previous_signing_public_key": "…", "signing_public_key": "…",
     "encryption_public_key": "…", "issued_at": 1793000000000,
     "previous_signature": "…", "signature": "…"}
  ],
  "account": {"version": "v1", "signing_private_key": "…", "encryption_private_key": "…",
              "account_id": "base62", "key_generation": 1,
              "previous_encryption_private_keys": ["…"]}
}
```

The importer takes the payload's `account_id` only when the chain holds for it as a contact's chain
does (the first record starts at the key the id names, each record signed by the key it replaces and
by its own) and ends at the public keys of the signing **and** encryption private keys carried, and the
chain has exactly `key_generation` records. A payload with `key_generation` above 0 and no (or an empty)
`key_chain` is refused with the same words as one without `server_url` — "This transfer code is from an
older TaoS. Update TaoS on the other device and show a new code." — since only an older TaoS makes one;
a chain that does not hold, a generation it does not match, or a `key_chain` on an account that never
reissued its keys is an invalid payload. The exporting device sends the chain it holds for its own
account, fetching it (`GET /v1/accounts/{id}`) when it has none yet; without one that ends at its own
keys it makes no code and says the chain has not come from the server yet. A payload of an account that
never reissued its keys carries no `key_chain`, as before. The importer keeps the earlier encryption
keys so the history sealed to them opens. The device key never travels: the new device makes its own,
and its own [request key](#device-request-keys), and joins under an id it picks itself — the payload's
`device_id` is not used.

**`server_url`** (required since schema 27's clients) is the server the account lives on: the
exporting device's current server address, normalized as the broker's
[public address](#the-brokers-public-address) is (`https://` origin; `http://` only for
`localhost`, `127.0.0.1`, `[::1]` and the Android emulator's `10.0.2.2` in debug builds). The
importer takes the account **and its server** from the payload; this is how a device with no
account learns where to connect, since no client has a built-in server. A payload without
`server_url`, or with one that is not such an origin, is refused with "This transfer code is from an
older TaoS. Update TaoS on the other device and show a new code." (docs/client.md "Strings") — a
payload lives ten minutes and every client gains the field at once, so there is nothing older to
accept. tao-core (`AccountTransferPayload`, Android and Windows), `TaoCore.swift` and the bot library
read and write it; the shared vectors (`Bot/tests/envelope_vectors.json`, `transfer_payload`) hold
one good payload (read at `check_at`) and three refused ones: without the field, with a path, and
`http://` on a host that is not local. The reissued-account cases (another account's id with one's
own keys, with no chain, the victim's chain or one's own; the right chain at both generations) are
built in each client's tests from the `key_rotation` vectors.

**Ten minutes.** A transfer payload moves the account for ten minutes after `created_at` (Unix
seconds, the showing device's clock). Every importer — tao-core (Android, Windows), the Apple clients,
the bot library — refuses one made more than 600 s ago or later than now, with 120 s of leeway either
way for the two devices' clocks, and says it has expired. A client hides a transfer code it shows once
its ten minutes are up; showing it again makes a new one.

**Confirmation.** Every client reads the payload before anything else — an expired, serverless or
otherwise refused one fails without a question — and then asks first, on every client, whenever the
transfer would:

- replace **another account** on the device (it names the account here and that its keys leave the
  device);
- bring **other keys for the account already here** — the same `account_id` with a signing key other
  than the one the device holds: a reissue made on another device, or someone else's keys under this id;
- move the account here to **another server** than the device's current one (normalized origins
  compared);
- set up an account on a device **with no account** when the payload came through a **link** (an
  opened `taos://transfer-account` URL, or one pasted into onboarding) rather than the client's own
  scanner (or a picture of the code picked on its import page).

The question names the account — the name here, or the incoming account's short id — and the host of
the server the payload brings, with **Replace** (for another account or other keys) or **Continue**
(another server, a link on an empty device) and **Cancel**. Only a code scanned in the app on a device
with no account, or a payload with the same account, the same signing key and the same server as the
device already has, imports at once.

> The earlier passphrase-protected `tao-silence-key-export` (PBKDF2 + AES-GCM) is retired; use the
> transfer code instead.

### Account transfer v2 (schema 46)

The QR code above carries the account's private keys in the clear: a screenshot, a photo over a shoulder
or a saved picture is the account until its keys are reissued. Brokers that list the capability **`transfer-v2`** carry a transfer through a **rendezvous**
instead: the code on the screen is a [Baukode](#baukode) of an **invitation** with no keys in it, the new device answers it with a one-time key
of its own, both devices show the same **six-digit code**, and the account's payload goes through the
broker sealed to the new device's one-time key. Who scans whom is as before: the new device (**N**)
reads the screen of the device that has the account (**A**).

**On a broker with `transfer-v2` a client offers only v2**: it shows no v1 QR code
there. On a broker without it, it shows the v1 QR code as before. Every client still **reads**
v1 QR codes and links (an older client, an older broker), and v2 links drawn as a QR code.

**The link.** The Baukode (and a link one can copy and paste, for a device with no camera) is

```text
taos://link-device?v=2&server=<origin>&t=<transfer_id>&s=<secret>&k=<offer_public_key>
```

- `v` is `2`;
- `server` is the server the account lives on — A's current server address, normalized as the
  [public address](#the-brokers-public-address) is (as `server_url` in the payload); percent-encoded
  when written, read with or without the encoding;
- `t` is the broker's id of the rendezvous: 1–64 base64url characters;
- `s` is the **secret**: 32 random bytes A makes for this transfer, base64url without padding. The
  broker never sees it;
- `k` is A's **offer key**: the public half of an X25519 pair A makes for this transfer only and
  forgets when it ends, 32 bytes, base64url.

A client writes them in this order, `server` percent-encoded with capital hex digits, so that the
Baukode has its short form. A reader takes any order; a parameter that is not named here is ignored. A reader refuses the link —
"This is not a TaoS transfer code." — when any of the five is missing, `v` is not `2`, `s` or `k` is
not 32 bytes, `t` is not 1–64 base64url characters, or `server` is not such an origin.

**The rendezvous**, step by step (all bodies JSON; the broker's errors are `{"error": "<code>"}`):

1. **A offers.** After the [owner check](client.md#confirming-the-devices-owner) A sends
   `POST /v1/transfers`, signed as any request of the device (body `{}`), and gets
   `{"transfer_id": "…", "expires_at": <Unix ms>}`: ten minutes from now. A device has one rendezvous
   open at a time: a new one cancels the device's earlier one that has not been delivered. A makes the
   secret and the offer pair and shows the link as a Baukode.
2. **N joins.** N reads the link, makes an X25519 **join pair** (`N_pub`) and a **fetch token** — 32
   random bytes, base64url — and sends, **unsigned** (N has no account yet),
   `POST /v1/transfers/{t}/join`:

   ```json
   {"public_key": "<N_pub>", "label": "MacBook", "fetch_token_hash": "<hex SHA-256>", "proof": "<base64url>"}
   ```

   `label` is N's device name: 1–64 Unicode code points (not grapheme clusters), none of them a
   control character (category Cc) (`400` otherwise);
   `fetch_token_hash` is the lowercase hex SHA-256 of the token's base64url **text** (its UTF-8
   bytes); `proof` is base64url of HMAC-SHA256 keyed with the secret's 32 bytes over

   ```text
   tao-silence:transfer-join:v2
   transfer-id:{t}
   public-key:{N_pub}
   label:{label}
   ```

   (lines joined by `\n`, no newline at the end, `label` exactly as sent). The first join wins:
   `200 {"transfer_id", "expires_at"}`; the same join again (the same key, token hash and proof) is
   `200` too, so N may retry; a different one is `409 transfer_taken`. Unknown — `404
   transfer_not_found`; past its ten minutes — `410 transfer_expired`; cancelled by A — `410
   transfer_cancelled`; delivered — `410 transfer_delivered`.
3. **A sees the join and the code.** A polls `GET /v1/transfers/{t}` (signed; only the device that
   made the rendezvous reads it — `404 transfer_not_found` for anyone else):

   ```json
   {"transfer_id": "…", "expires_at": 1795000600000, "state": "joined",
    "joiner": {"public_key": "…", "label": "MacBook", "proof": "…", "joined_at": 1795000042000}}
   ```

   `state` is `waiting` (no join yet, no `joiner`), `joined`, `sealed` (A has sent the payload),
   `delivered` (N fetched it; `joiner` keeps only `label` and `joined_at`) or `cancelled`; past its
   ten minutes it is `410 transfer_expired`. A checks `proof` with the secret: the broker does not know
   it and cannot put a key of its own in N's place. A proof that does not verify means somebody else
   answered: A cancels the rendezvous (`DELETE`, below) and says "Somebody else answered this transfer
   code. Nothing was sent. Show a new code." Otherwise both devices compute the **code**:

   ```text
   shared = X25519(offer private, N_pub) = X25519(join private, offer public)
   code   = HKDF-SHA256(ikm = shared, salt = secret, info = "tao-silence:transfer-code:v2" || offer public || join public, 8 bytes)
            as a big-endian unsigned 64-bit number, mod 1 000 000, six digits with leading zeros
   ```

   (the public keys are their raw 32 bytes; an all-zero `shared` is refused). N shows "123 456" and
   waits; A asks **Add “MacBook”?** with the code it computed and **Add** / **Cancel**
   ([docs/client-ui.md §4.22.15](client-ui.md)).
4. **A seals.** On **Add**, A makes the [transfer payload](#account-transfer-qr) exactly as for a v1
   QR code — `created_at` now, `server_url`, `key_chain` for a reissued account; `device_id` and `label`
   stay in it, since older readers require them, and the importer ignores them — and seals its JSON
   bytes:

   ```text
   key    = HKDF-SHA256(ikm = shared, salt = secret, info = "tao-silence:transfer:v2" || offer public || join public, 32 bytes)
   sealed = base64url(nonce (12 random bytes) || ChaCha20-Poly1305(key, nonce, payload JSON,
                                                aad = "tao-silence:transfer:v2\ntransfer-id:{t}"))
   ```

   and sends `PUT /v1/transfers/{t}/payload` (signed, the device that made it) with
   `{"sealed": "…"}` → `200 {"state": "sealed"}`. `sealed` is at most 256 KiB once decoded. Before a
   join — `409 transfer_not_joined`; the same `sealed` again — `200`; another one — `409
   transfer_sealed`. On **Cancel**, A sends `DELETE /v1/transfers/{t}` (signed, the device that made
   it) → `200 {"state": "cancelled"}` (again: the same; a delivered one — `410 transfer_delivered`),
   and the broker drops the join and any sealed payload. `sealed` must be longer than a nonce and a
   tag (28 bytes) — `400` otherwise.
5. **N fetches, once.** N polls `GET /v1/transfers/{t}/payload?token=<fetch token>` (unsigned; the
   broker compares the SHA-256 of `token` with the join's hash in constant time): `200 {"state":
   "joined"}` while A has not sealed, then `200 {"state": "sealed", "sealed": "…"}` — once: the broker
   forgets the ciphertext and N's key as it answers, and the rendezvous is `delivered`. A wrong or
   missing token is `403 transfer_token_invalid` (before any join every token is wrong); after
   **five** wrong tokens the rendezvous is cancelled. Cancelled, expired or delivered — the `410`s above. N opens `sealed` with the key above
   (a payload that does not open is "This transfer did not come through. Show a new code on the other
   device.") and reads it as any [transfer payload](#account-transfer-qr): its ten minutes, its
   `server_url`, which must also be the link's `server` (normalized origins compared; else the
   payload is invalid), its `key_chain`, and the [confirmation](#account-transfer-qr) (a scanned code
   is the scanner; an opened or pasted link is a link). Then N joins the account under its own device
   id with its own [request key](#device-request-keys) — `POST /v1/devices`, as after a v1 transfer.

A polls about every 2 s while the rendezvous is open and stops when it is `delivered` ("The account
is on “MacBook” now."), `cancelled`, gone or past its ten minutes; N polls about every 2 s while it
waits and stops the same way, saying "The other device cancelled the transfer." for
`transfer_cancelled` and "This transfer code has expired. Show a new one on the other device." for
`transfer_expired` and `transfer_not_found` (a rendezvous an hour past its end is gone). A client that leaves the transfer screen cancels its rendezvous (A) or stops
waiting (N).

What this gives: a photo of the Baukode without the code is no account — the most a thief can do is join
first, and then A shows a device name and a code the person's new device does not show, and the
person cancels (N meanwhile gets `409 transfer_taken`: "This transfer code was already used. Show a
new one on the other device."). The broker sees only ciphertext and cannot sit in the middle (no
secret). The payload rule is unchanged, so everything a v1 import checks, a v2 import checks too.

**Broker.** Schema **46** (migration `0046_account_transfers.sql`) adds the table `account_transfers`
(the id; A's account and device, whose deletion takes the row along; `created_at`, `expires_at`;
`state`; N's key, label, proof, token hash and `joined_at`; the ciphertext; the count of wrong
tokens). A rendezvous answers `410 transfer_expired` after `expires_at` and is deleted an hour later;
a delivered or cancelled one keeps no key, proof, token hash or ciphertext. The two unsigned routes
(`join` and the payload fetch) are limited per caller: at most **20** answers that are not a success
(`400`, `403`, `404`, `409`, `410`) per address a minute — the address is the last hop of
`X-Forwarded-For` (the proxy's), else the connection's — and **600** a minute for all callers
together; past either, `429 {"error": "too_many_attempts", "retry_after": <seconds>}`. A waiting poll
with the right token is a success and is not counted. This guards the open routes; it is not a quota.

**Vectors.** `Bot/tests/transfer_v2_vectors.json` (written by `Bot/tests/make_transfer_v2_vectors.py`,
copied to `Client/tao-core/tests/vectors/`) holds a link, its proof, token hash, code and sealed
payload from fixed keys, the links, proofs and sealed payloads every reader refuses, and the payload
inside, read at `check_at`. tao-core (Android, and Windows through its C ABI in the interop smoke),
the Apple clients and the bot library check them.

**Bots.** The bot library is N as a person's device is: `tao_bot.link_device(link, label=…)` joins,
prints the code for its operator, waits and returns the payload (`python -m tao_bot.link`).


## Baukode

A **Baukode** is TaoS's own code for a screen and a camera: squares, circles and triangles in four
colors, in a square or a rectangle of 7 to 24 cells a side. Everything a client or a page of the broker
shows to be scanned **by TaoS** is one. The figure, the bytes, the reference encoder and reader and the
shared test data are in [`Baukode/README.md`](../Baukode/README.md); this section says what the figures mean
here.

| Kind | Stands for | Where it is shown | Usual size |
| --- | --- | --- | --- |
| contact | `taos://contact-bundle/<code>`, a code of 16 characters ([Contact Bundle Invites](#contact-bundle-invites)) | a person's own code | 9 × 9 |
| invite | `taos://invite?server=<url>&code=<code>` ([Invites](#invites)) | the landing page, Server Admin | 12 × 12, 16 × 10 |
| transfer | `taos://link-device?v=2&server=…&t=…&s=…&k=…` ([v2](#account-transfer-v2-schema-46)) | the device that has the account | 20 × 20 |
| safety | `taos://safety-code/<own id>/<contact id>/<60 digits>` | Contact Info, a group's member card | 19 × 19 |
| text | any other text, up to about 180 bytes | nothing in TaoS today | |

- **It is the link.** Reading a Baukode gives exactly the text that was encoded, and a client handles it
  as the same link scanned in any other way: the same parser, the same questions, the same refusals. A kind
  only makes the link shorter. A link that is not written the way the short form writes it (a contact link with
  `?server=`, another order of parameters) is carried as text and means the same.
- **Untrusted input.** Anybody can draw a Baukode with any text in it. The kind proves nothing, the check
  inside only finds reading errors, and a reader validates the text as it would a pasted link.
  Text that is no TaoS link gets the client's "unsupported code" answer; it is never opened as a web address.
- **The server mark.** A contact code does not name its server. Its Baukode carries one more byte, the first
  byte of SHA-256 of the server's origin (`Baukode/README.md` "Content"). The client that shows the code
  writes the mark of the account's server; the client that reads it compares it with the servers of the
  accounts on the device: the account whose server has this mark looks the code up, several are asked about,
  and with none the client says that the contact is on another server (docs/client.md,
  `baukode_other_server`) and asks no server.
  It is a hint, not a check: one other server in 256 has the same mark, and then the lookup
  answers `404` as for any unknown code. While a server
  [moves to another address](#the-brokers-public-address), two clients agree on the mark once both have followed it;
  the link itself, copied, works in between.
- **Old QR codes are read for good.** Every reader, camera or picture, takes a Baukode and a QR code of any of
  these links: an older client still shows QR codes, and printed or saved ones stay valid as long as
  their code does.
- **What stays a QR code.** The v1 `taos://transfer-account` link, which holds private keys and a key chain
  and does not fit into a Baukode; a client shows it only on a broker without `transfer-v2`. And the
  landing page's own `https://` address, meant for the ordinary camera of a phone that has no TaoS yet: no
  other app reads a Baukode.
- **Camera or picture.** The rule for [safety codes](client.md#key-pinning-and-the-safety-code) is the one
  for QR codes: only a code read by the app's live camera may mark a contact verified; one from a picture, a file or a
  link outside the app opens the contact's card for the person to compare. A transfer counts a picture chosen on
  its import page as the scanner ([Confirmation](#account-transfer-qr)).

The broker neither makes nor reads Baukodes. Its pages (`Server/web/invite.html`, `Server/web/server-admin.html`)
carry a small encoder for the kind *invite*, which `node --test Server/web/test/*.test.js` holds to the shared vectors.

## Saved Messages and encrypted lazy files (schema 16)

The broker advertises `saved-messages` and `encrypted-files`. Schema/user_version
**16**, numbered migration `0016_saved_messages_and_files.sql`, adds
`encrypted_messages.is_saved INTEGER NOT NULL DEFAULT 0`, `encrypted_files`,
`account_file_vault_settings` and `encrypted_file_readers` (see File vault below).
Existing envelopes, signatures and millisecond message clocks are unchanged.

### Saved Messages

Signed `POST /v1/saved-messages` takes the same `MessageEnvelope` and returns the
same send response as `/v1/messages`. The active signer must equal both sender
and recipient, and the signed device must equal `sender_device_id`. Delegates
cannot save into another account. The broker verifies the envelope normally,
marks it saved **before** pruning and fans out to siblings, excluding the sending
device. Like self-sync, it never pushes. Retrying the identical envelope on this
endpoint is idempotent; reusing an ID across ordinary/Saved retention classes is
`409`, not a way to promote an ordinary message.

The encrypted client payload sets `sync_recipient_account_id` to its own account
ID. Send only this one envelope, not a second ordinary self-sync. Saved envelopes
remain in the existing account-scoped signed history API; ordinary self-sync
copies for other chats still have normal retention. There is no plaintext server
search: search indexes decrypted text/captions/filenames/transcripts locally,
without downloading referenced file bytes.

### Opaque file transport

Signed `POST /v1/files` requires an active account device:

```json
{"recipient_account_id":"account-id","ciphertext":"base64url-combined-AES-GCM"}
```

The recipient must be self or a currently accepted subscription peer (`403` for
an unrelated/revoked peer). A **We file** names the chat instead of a recipient —
`{"chat_id":"we","ciphertext":"..."}` — and needs the uploader to be a We member
(`403` otherwise); any current We member may then read it, as may its uploader
(schema **22**, `encrypted_files.chat_id = 'we'` with the uploader as `recipient_account_id`; capability `we-files`). It lives under
`.../<owner account>/we/<file_id>.enc`. A member the admin removes no longer reads We
files it had not downloaded. A **group file** is the same with the group's id,
`{"chat_id":"grp_…","ciphertext":"..."}`, from a member of a group that is not
archived; the group's members now read it, and it lives under
`.../<owner account>/group/<file_id>.enc` ([Group files](#group-files)). Each file uses a fresh random 32-byte AES-256-GCM key
and random 12-byte nonce. Combined content is nonce + ciphertext + 16-byte tag,
matching CryptoKit. The key **never** appears in the upload request or server DB.
The response has only:

```json
{"file_id":"0123456789abcdef0123456789abcdef","sha256":"64-lowercase-hex-digest","size_bytes":123,"created_at":1788517898667}
```

Here `sha256` hashes the encrypted combined bytes, `size_bytes` counts encrypted
bytes and `created_at` is Unix ms. Encrypted content must be 28 bytes (including a valid empty plaintext file) through
64 MiB; a bigger file goes [in parts](#big-files-in-parts). The JSON body is bounded before full decode to base64 expansion of the
configured maximum plus 4096 bytes. Decoded-size and aggregate per-owner checks
are separate; oversize/quota errors are `413`, malformed base64/undersize `400`.
**There is no owner quota by default** (since schema 27; it was 2 GiB):
`TAO_FILE_OWNER_QUOTA_BYTES` unset or `0` means none, and a positive value sets one for
an operator who wants it. `TAO_FILE_MAX_BYTES` may lower (not raise) the 64 MiB
maximum of one file. Concurrent
uploads serialize the quota check and insertion. The broker writes and syncs the
bytes to a temporary file before it takes the database lock, so a large upload does
not hold up other requests; only the checks, the quota, the atomic publication and
the row run under the lock.

**Raw upload** (capability `raw-file-upload`). Signed
`POST /v1/files/raw/{recipient}` takes the encrypted combined bytes themselves as
the body (`Content-Type: application/octet-stream`), with no JSON or base64 around
them: a quarter fewer bytes on the wire and no base64 copies on either side.
`{recipient}` is an account id, `we` for a We file, or a group's `grp_…` for a group
file (an account id is never `we` and never has `_`);
it sits in the path because the signature covers the path and the body, not the
query string. Everything else is the JSON form's: the same recipient and We rules,
sizes (`400` under 28 bytes, `413` over the maximum — the body limit is the
configured maximum itself), quota, storage and receipt. The body streams to disk and
the signature over its hash is checked once it is in; a refused upload leaves nothing
behind ([Limits](#limits)). Clients use it when
`GET /v1/server-info` lists `raw-file-upload` and send the JSON body otherwise.

Files live under `<DB parent>/files/<owner account>/saved/<file_id>.enc` for self,
or `.../<owner account>/chat/<file_id>.enc` for peers. `TAO_FILE_DIRECTORY` may
replace the `files` root. No caller-provided filename forms a path. Completed
content is published atomically without overwriting; DB-write failures remove the
new file. The table stores only IDs, owner/recipient ACL, ciphertext digest/size
and ms creation time, never filenames, keys, MIME types or plaintext. There is
no automatic expiry/deletion/GC: delivered references must not become dangling
merely because ordinary message history was pruned. A file goes only when the message
that carries it is [deleted](#deleting-messages) with its `file_ids`, or with its
account; the admin sees the rest in the [orphan report](#orphan-files).

<a id="orphan-files"></a>
**Orphan files** (schema 27). The broker deletes no file on its own, but tells the
admin which files look abandoned. The Server Admin command `{"type": "files.scan"}`
(or `POST /v1/server-admin/files/scan`, the admin's signature or the operator token)
walks the file store and the tables, and the latest result is in the snapshot as
`files_report` (and `GET /v1/server-admin/files/report`; `null` before the first scan
since the broker started):

```json
{
  "scanned_at": 1793280000000,
  "unreferenced": {"count": 3, "bytes": 1048576, "files": [
    {"file_id": "…", "owner_account_id": "…", "recipient_account_id": "…", "chat_id": null,
     "size_bytes": 524288, "created_at": 1793000000000}]},
  "untracked": {"count": 120, "bytes": 73400320},
  "missing_blobs": {"count": 0, "files": []},
  "stray_blobs": {"count": 1, "bytes": 4096, "paths": ["<owner>/chat/<file_id>.enc"]}
}
```

- `unreferenced`: files uploaded since schema 27, more than 24 hours old, that no
  stored envelope points at through [`file_ids`](#messages) — the message was deleted
  without them, never sent, or pruned under a history window. A client that does not
  send `file_ids` makes its files look unreferenced; the list names the owner, so the
  admin sees whose they are.
- `untracked`: files uploaded before schema 27, whose references the broker never saw;
  counted, not judged.
- `missing_blobs`: rows whose file is not on disk; `stray_blobs`: `.enc` files on disk
  with no row (uploads still being written, `*.tmp`, are skipped).

Lists hold at most 500 entries each; counts and bytes are complete. One scan runs at a
time (`409` while one runs). Nothing is deleted: the admin acts through the account
(asking the person, or deleting the account). Schema 27 adds
`encrypted_file_refs (file_id → encrypted_files ON DELETE CASCADE, message_id →
encrypted_messages ON DELETE CASCADE, PRIMARY KEY (file_id, message_id))` and
`encrypted_files.refs_tracked INTEGER NOT NULL DEFAULT 0`, set to 1 for every file
uploaded from schema 27 on.

Signed `GET /v1/files/{file_id}` returns raw `application/octet-stream` with
`Cache-Control: private, no-store`, `X-Content-Type-Options: nosniff`,
`Accept-Ranges: bytes` and `Content-Length`. Only the
uploader, declared recipient, or explicitly added file reader may read, including
after unsubscribe (a We file: its uploader and the current We members). Unknown,
foreign and malformed IDs return `404`; IDs are exactly 32 lowercase hex digits.
The broker checks who may read under the database lock and then streams the file
from disk with the lock released. It checks the stored size before serving (`500`
when the blob's size differs); a whole file is hashed as it streams, and when the
bytes no longer match the stored digest the broker ends the response before its
`Content-Length` (the connection closes), so a client never receives a complete
body that differs from the upload. Clients must also verify digest, AEAD
authentication and decrypted length before use.

**Ranges.** A single `Range: bytes=a-b`, `bytes=a-` or `bytes=-n` returns `206 Partial
Content` with `Content-Range: bytes a-b/size` and only those bytes; a range that
starts at or past the end is `416` with `Content-Range: bytes */size`; several
ranges, another unit or a malformed header get the whole file (`200`). The broker
does not hash a range. A client whose download breaks off resumes it with a fresh
signed request (nonces are single-use, so it never replays the first one) carrying
`Range: bytes=<bytes received>-`, appends a `206` whose `Content-Range` starts there
(a `200` starts the file over), and verifies the assembled ciphertext as above.
Files never change after upload, so no validator (`If-Range`) is needed.

### Encrypted attachment descriptor

Metadata remains **inside the encrypted message**, not the upload:

```json
{
  "kind":"file", "filename":"private.pdf", "mime_type":"application/pdf",
  "document_type":"com.adobe.pdf", "data":"",
  "blob":{
    "file_id":"0123456789abcdef0123456789abcdef",
    "key_b64":"base64url-32-byte-key",
    "sha256":"64-lowercase-hex-encrypted-content-digest",
    "size_bytes":95
  }
}
```

Descriptor `size_bytes` counts **plaintext** bytes (unlike the upload response).
Keep `data:""` for Codable compatibility; `blob` is optional so existing inline
attachments remain readable. All binary kinds can use this descriptor. Without
`encrypted-files`, send the existing inline format; old inline history is already
downloaded and cannot be made retroactively lazy. Decoding/history indexing must
not fetch blobs: download only on explicit open or actual visible presentation
(photos, videos and voice messages download once on screen, other files when opened;
[client rules](client.md#attachments)).

### Big files in parts

A file whose ciphertext fits one upload — plaintext of at most 64 MiB less the 28 bytes
of nonce and tag, 67,108,836 bytes — goes as above: one `file_id`, no `parts`. A
bigger one goes **in parts** (`blob.parts`): a video or an archive of several
gigabytes goes like any other. A file has **at most 500 parts** — the most ids one
[message deletion](#deleting-messages) can name — so at most 500 × 67,108,836 =
33,554,418,000 bytes of plaintext (about 31.25 GiB); a sender refuses a bigger file
before any part goes up. The broker is the same for both — each part is an ordinary
encrypted file — and lists no capability for it.

**Writing.** The plaintext is cut into parts of 67,108,836 bytes, the last one the
rest (at least one byte). Each part is sealed with AES-256-GCM under the file's
**one** fresh 32-byte key and its **own** random 12-byte nonce (combined nonce +
ciphertext + tag, so a full part is exactly 64 MiB of ciphertext) and uploaded on
its own — `POST /v1/files/raw/{recipient}` or the JSON form, to the same recipient,
`we` or group as a whole file would go — getting a `file_id` of its own. Parts go up
one after another; a part whose upload breaks off on the link (connection lost or
reset, timeout) is sent again as a freshly signed request, up to three times, and
the parts already on the broker stay there. A client may keep them while it runs
(macOS, iOS and Windows do, by the plaintext's digest), so that trying the same send
again uploads only the parts still missing, under the same key. The descriptor lists
the parts in order:

```json
"blob": {
  "file_id": "first part's file_id",
  "key_b64": "base64url-32-byte-key",
  "sha256": "first part's sha256",
  "size_bytes": 209715200,
  "parts": [
    {"file_id": "0123456789abcdef0123456789abcdef", "sha256": "64-hex", "size_bytes": 67108864},
    {"file_id": "…", "sha256": "…", "size_bytes": 67108864},
    {"file_id": "…", "sha256": "…", "size_bytes": 67108864},
    {"file_id": "…", "sha256": "…", "size_bytes": 8388720}
  ]
}
```

The top `size_bytes` counts the **whole plaintext**; a part's `size_bytes` and
`sha256` are its **ciphertext**'s, exactly as its upload receipt says. The top
`file_id` and `sha256` repeat the first part's: a client from before parts still
decodes the message and shows the attachment — opening it fails its size check —
instead of failing on a `blob` without them. A reader that knows `parts` goes by
the parts alone and ignores the top two.

**Reading.** A reader takes a descriptor whose parts are at least one and at most
500, each with a valid `file_id` (all different), a `sha256` of 64 hex digits and a
`size_bytes` of 28 bytes through 64 MiB, and whose part plaintexts (`size_bytes` − 28
each) add up to the top `size_bytes`; anything else is an invalid attachment. The
count is checked first, and no reader sets memory aside by the top `size_bytes` — it
is the sender's word — beyond one part's. It fetches each
part with `GET /v1/files/{file_id}` (resuming a broken one with `Range`, as for a
whole file), checks its length and digest, opens it with the file's key, checks the
plaintext length and appends it, in the descriptor's order. Any part failing its
check fails the file. The order and the set of parts are those of the descriptor,
which is inside the signed, end-to-end encrypted payload: the broker can withhold a
part but not swap, reorder or add one. Clients cache parts like whole files, by
their own ids, and a part already cached is not fetched again — a download that
stopped carries on at the part where it stopped. A file is pinned offline when all
its parts are.

**Around the file.** Everything that names a file names every part:

- the envelope's [`file_ids`](#messages) hint lists each part's id in order (still
  at most 32 in all; a file of more than 32 parts, over 2 GiB, hints its first ones
  and the orphan report counts the rest as unreferenced);
- [deleting a message](#deleting-messages) lists every part in `file_ids` (up to 500);
- the [file vault](#file-vault-optional-household-server-file-access) adds its reader
  to every part before it sends the grant, whose `attachment` carries the whole
  descriptor;
- a server-trusted bot's envelopes get every part's id in `file_ids` from the broker,
  which reads their plaintext.

### Server-trusted bot file access

Server-trusted bots have no private identity keys in their SDK process. They use
`Authorization: Bearer <bot token>` with `POST /v1/bot-api/files` and
`GET /v1/bot-api/files/{file_id}`, not fabricated account signatures. POST takes
the exact `FileUploadRequest` above and returns the same ciphertext receipt; GET
returns the same raw binary, private/no-store/nosniff response, ranges included.
`POST /v1/bot-api/files/raw/{recipient}` is the raw upload for a bot: the
ciphertext as the body, `{recipient}` an account id (`we` is `400`: a bot's files
are never We files). No schema change beyond the unreleased schema 16/`encrypted-files`
is needed.

The principal is exclusively the bot account resolved from its non-revoked token.
The server obtains its canonical device from the bot record and requires that
device to be active on upload and download. Neither an owner nor a device supplied
in the body can override this context. All signed/bearer file operations share
the same storage, owner quotas, generated paths, body/decode bounds and integrity
checks. Upload is own-or-currently-accepted-peer only; read is uploader, declared
recipient, or explicitly added file reader, including after unsubscribe. Foreign, unknown and malformed IDs are
404; missing/invalid/revoked credentials are 401. The bot upload route has the same
predecode base64-expanded configured ciphertext limit plus 4096-byte overhead.

**Trust exception:** token bots remain server-trusted. The file upload endpoint
accepts only opaque ciphertext and recipient ID, but `/v1/bot-api/messages` and
updates expose plaintext to the server, including file descriptors and symmetric
keys. A server holding the bot's identity keys can read its messages and files;
this is not E2E against the broker. Signed account-key bots retain their separate
E2E trust model.

Upgrade receiving clients/bot SDKs before using new blob descriptors with them.
There is no new per-recipient feature negotiation: old inline messages remain
readable, and sending to brokers without `encrypted-files` retains inline format.

### File vault: optional household-server file access

Configure `TAO_FILE_VAULT_ACCOUNT_ID` with an existing account ID and optionally
`TAO_FILE_VAULT_LABEL` (default `server`). Only while that account exists,
`GET /v1/server-info` adds capability `file-vault` and the field
`"file_vault":{"account_id":"...","label":"..."}`. With no configured ID or
an unknown ID, **both** the capability and field are absent. The account can be
an account-key client or a server-trusted token bot.

All control routes below require an ordinary signed request by an **active
signer device**; there are no bearer/token-API equivalents:

- `GET /v1/accounts/me/file-vault` → `{"enabled":false}` by default.
- `PUT /v1/accounts/me/file-vault`, body `{"enabled":true}` or
  `{"enabled":false}` → `{"enabled":<boolean>}`. Only a JSON boolean is
  accepted (`400` for strings/numbers/null/missing). The setting belongs to the
  signed account, shared by its devices; it does not change another account.
- An [`outer`](#account-circles) account has no file vault: its switch reads
  `{"enabled":false}` whatever was stored, `{"enabled":true}` is `403`
  `{"error": "outer accounts cannot use the file vault"}` (`false` is accepted), and
  neither reader additions nor the messaging exception below apply to it (a stored
  switch from before the account became `outer` counts as off; it is not erased).
- Both switch routes return `404` if no existing vault account is configured.
- `POST /v1/files/{file_id}/readers`, body `{"account_id":"<vault-id>"}` →
  `{"file_id":"...","readers":["<account-id>"]}`. `readers` is a sorted
  list of account ID strings, containing **only** explicitly added readers,
  not the original uploader/recipient. Only the file's uploader may call it;
  missing, malformed or foreign file IDs return `404`, just as file GET does.
  Only the exact currently configured, existing vault may be added, and only
  while the uploader's switch is on; all other additions return `403`.
  An identical allowed addition is idempotent, including its original timestamp.

`account_file_vault_settings` stores `(account_id PRIMARY KEY, enabled)` with an
account cascade. `encrypted_file_readers` stores
`(file_id, account_id, created_at)` with composite primary key `(file_id,
account_id)`; `created_at` is Unix **ms**, internal only. Both foreign keys
cascade on deletion of the file/account. These extend the unreleased schema
**16** in the same migration and schema, without a version bump.

Readers use the existing signed `GET /v1/files/{file_id}` or the bot's bearer
`GET /v1/bot-api/files/{file_id}`. The original uploader/recipient ACL is
unchanged. Reader access survives unsubscribe, disabling the switch, or a
later vault configuration change: there is **no reader-revoke endpoint** and
no revocation of already disclosed file keys or downloaded bytes. Disabling
only prevents future reader additions and the messaging exception below.

**Narrow messaging exception:** `POST /v1/messages` normally requires an
accepted subscription. A sender with its switch on may instead address the
exact currently configured, existing vault account **only** with
`push_behavior:"suppress"`. No subscription or roster entry is created, no
push is sent, and nothing is granted in reverse: the vault cannot message the
sender without a normal accepted subscription. Other recipients and
`notify`/absent push behavior retain normal subscription checks. Turning the
switch off removes this exception; exact existing-envelope retries retain
ordinary idempotency. All envelope/signature/history rules remain unchanged.
The broker cannot inspect E2E `kind`: it authorizes **any** otherwise valid
suppressed envelope meeting those conditions, not just file-grant payloads.

After adding each reader, the client sends one ordinary encrypted envelope to
the vault via `POST /v1/messages`, with `push_behavior:"suppress"`, carrying:

```json
{"version":"v1","kind":"tao-silence-file-grant","quiet":true,
 "attachment":{"kind":"file","filename":"...","mime_type":"...","data":"",
   "blob":{"file_id":"...","key_b64":"...","sha256":"...","size_bytes":123}},
 "source":"saved","source_message_id":"<Saved client_message_id>","saved_at":1792562866670}
```

`attachment` is **exactly** the original Saved message's attachment object,
including optional metadata and any binary kind (`image`, `audio`, `video`,
`file`). Its `blob.size_bytes` counts plaintext bytes, `sha256` hashes combined
ciphertext, and `key_b64` is the per-file AES key. `saved_at` is integer Unix ms;
`source_message_id` is the Saved payload's `client_message_id`, not a new grant
envelope ID. For legacy/developer Saved payloads without `client_message_id`, use
the **original Saved transport message ID** as a reference-only fallback; do not
rewrite that envelope. Receivers deduplicate by file ID/content, not this source
reference. Ongoing native grants are only for files saved by that device. Full-history
backfill runs only on the device/action where the person explicitly enables sharing;
a new device or a configured-vault change must not automatically re-grant history.
Send one grant per file **after** adding that reader, with **no self-sync copy**. Do not rewrite the original Saved envelope, signature or
history. The broker only transports the grant; it does not parse or generate it.

**Trust model:** the person explicitly enables future sharing with the named
household vault. The vault receives only the keys/metadata for individually
granted files, not the person's account private keys, Saved history or chats.
The server operator can read those granted files (and retain them); ordinary
Saved content and unrelated chats stay E2E. A token bot's own identity remains
server-trusted as above. The switch is permission for future grants, not a way
to claw back a file key; the broker's opaque-envelope exception cannot enforce
the client's promise to send only file grants.
