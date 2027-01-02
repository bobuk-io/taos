# TaoS Native Client Contract

This document describes the shared behavior expected from the native clients:

- `TaoS`, the macOS client.
- `TaoSiOS`, the iOS client.
- `TaoCore.swift`, the shared protocol, crypto, and payload layer.
- `Client/TaoAndroid`, the Android client (Kotlin), whose chat rules live in
  `TaoChatEngine.kt` and are unit-tested against this document.

The server protocol is documented in `docs/protocol.md`. This document explains
how clients use that protocol to converge multiple devices that belong to the
same account. The user interface both clients present is specified in
`docs/client-ui.md`, and how that UI is built — file layout, the shared design
system, demo mode, tests — is in `docs/client-ui-implementation.md`.

## State Ownership

| State | Owner | Notes |
| --- | --- | --- |
| Account signing/encryption keys | Apple Keychain (iOS: the shared access group, "Local store encryption"), Android Keystore-wrapped preferences, Windows Credential Vault | Never in a snapshot or a backup. With them: the account id, the key generation, the earlier encryption keys and the device key ("Key rotation"). |
| Account registry | Apple: `accounts.tsl` in the `TaoS` folder (iOS: the App Group's), sealed with a key of its own | Which accounts this device holds and each one's push tag ("Account spaces"). |
| Local store key | Apple Keychain (same group on iOS), Android Keystore-wrapped preferences, Windows DPAPI file | Seals the snapshot or database content and the files ("Local store encryption"). |
| Device id and label | Local snapshot | Device identity is the local endpoint used for inbox, ack, live, and push-token routes. |
| Server URL | Local snapshot | From an invitation or a transfer, then the broker's `public_url`; never a built-in default ("The server's address"). |
| Local profile draft | Local snapshot plus server profile | Clients publish the public profile to `/v1/accounts/me/profile`. |
| Block list | Server canonical (`/v1/blocks`), local cache | Shared by the account's devices ("Blocking and reporting"). |
| Muted chats | Server canonical (`/v1/mutes`), local cache | Shared by the account's devices; the server admin can change them ("Muted chats"). |
| Wipe marker | Device, outside the account's data | Why this device was erased; shown once ("Remote wipe"). |
| Roster | Server canonical, local cache | Every device for the same account should converge through `/v1/roster`. |
| Chat history | Server account history, local cache | `/v1/history/{device_id}` is account-scoped despite the current path shape. |
| Pending outgoing messages | Local snapshot | Retried after startup until the server accepts them. |
| Invitation code not yet used | Local snapshot (Apple: `pending_invite_code`) | Sent with `POST /v1/accounts` until the broker has the account ("Registration by invitation"); dropped after `invite_invalid`. |
| Allow the server to access files | Server account-level opt-in | Hidden without `file-vault`; default off; synchronized signed GET/PUT `/v1/accounts/me/file-vault`. Unlike device cache limits, this is shared by all devices. |
| Pending file grants | Private local account/server/device/vault journal | Per-file metadata/key only; reader permission first, then stable suppressed envelope; independent of Saved delivery and never self-synced. |
| Inbox delivery state | Server per device | Each device polls and acks its own `/v1/inbox/{device_id}` rows. |
| Server presence | Server per live session | The protocol presence endpoint reflects live WebSocket sessions. A native client's local online flag is only local transport health unless the client holds a live socket. |

## Startup Sequence

Native clients should follow this order after local identity is available:

1. Ensure the server account and current device are registered.
   1a. Read `GET /v1/server-info` and follow a changed `public_url`
   ("The server's address").
   1b. A `403 account_frozen` naming this account, from here on or from any later
   request, stops the sequence and shows the frozen notice ("Frozen accounts").
2. Publish the current public profile if needed.
3. Mark the local client online.
4. Pull `/v1/roster` and merge it into the local cache: add the returned
   contacts, drop the ones listed in `removed`.
   4a. Pull `/v1/blocks` when the broker lists `blocks` ("Blocking and reporting").
5. Push any remaining local-only contacts to `/v1/roster` — the ones the pull
   did not list — skipping every account id that came back in `removed`. A
   contact the pull listed is on the broker already and is not pushed (but see
   "Placeholder names" under "Roster Sync"); nothing is pushed when the pull
   failed.
6. Load durable history in pages and apply it oldest-first.
7. Request remote notifications when appropriate.
8. Retry pending outgoing messages.
9. Start the device inbox loop.

Pull before push. A push that ran first would re-create a contact that another
device deliberately removed, because `PUT /v1/roster/{id}` clears the removal
tombstone.

Android differs in two places. It keeps no local-only contacts, so it has
nothing to push (step 5). And it polls the inbox once before the history
replay of step 6: what arrived while the app was closed then counts as unread,
and the replay only adds what the inbox did not carry — an update whose target
is still unknown is applied when history reaches it, and an edit that arrives
before its message is kept until the message does.

The roster sync deliberately happens before history hydration. History should
rebuild conversations for known contacts, but it should not recreate contacts
that were deleted on another device.

## Roster Sync

The server roster is account-level state. All clients signed as the same account
should eventually show the same contact list.

Required write-through points:

- Share my contact: create a single-contact bundle with `POST /v1/contact-bundles`
  whose `account_ids` contains the signed user's own account id, then render or
  share the returned `qr_payload`.
- Manual contact add: `PUT /v1/roster/{contact_account_id}`.
- Contact bundle import: `PUT /v1/roster/{contact_account_id}` for each chosen
  contact.
- Contact removal: `DELETE /v1/roster/{contact_account_id}`. The server keeps a
  tombstone and reports it in the `removed` list of later roster responses, so
  sibling devices drop the contact instead of re-uploading it. The server also
  clears the owner's pins, thread summaries, and chat banner for that peer, but
  keeps stored history and the subscription: re-adding the contact restores the
  chat, and removal is not a block.
- Incoming non-history message from a previously unknown account:
  fetch `/v1/accounts/{account_id}`, create a local contact, then upsert it to
  `/v1/roster`.

Both clients track `person` and `bot` contact kinds locally and send the matching
roster kind. The kind is optional on the way out: a client sends a kind only when
it knows one, and omits the field otherwise, because the server applies
`COALESCE` and a default `"person"` would demote a bot account-wide for every
device. (The iOS client used to send `"person"` unconditionally, which demoted
bots on every launch; that is fixed.)

**Placeholder names.** A contact the client knows no name for is shown with a
stand-in: "Contact " and the short id on the Apple clients ("Contact
3fA9xQ...7LmP2z", "Bot …" for a bot), "Contact " and the id's first eight on
Android. A stand-in is nobody's choice, so it is never sent as `display_name` in
`PUT /v1/roster/{id}`: only a name the person typed is an override. The roster
name a client shows is the override, then the contact's own profile name
(`profile_display_name`), then `display_name` (all an older broker sends) — an
override that is only a stand-in counts as none, so the name the contact sets
later wins. While the roster knows no name at all, a name this device already
learned from the contact's IAM is kept. Earlier Apple clients pushed every local
contact back after the pull with its shown name, and so could freeze a stand-in
as the account's override for good (a newcomer who had not named themselves yet
when the inviter's client restarted, docs/client.md "Registration by
invitation"); the Apple clients' startup push clears such an override once (a
`PUT` without `display_name`).

Roster avatars arrive whole (up to 4 MiB) on every sync and are kept at display
scale (512 px JPEG). Both clients store a digest of the payload as the roster sent
it next to the shrunk copy (`taoRosterAvatarSource`, snapshot key `avatar_source`)
and reuse that copy while the roster keeps sending the same picture; decoding and
re-encoding every contact's avatar was most of a launch's roster sync. Shrinking
also leaves a JPEG that already fits alone instead of re-encoding it.

A [video avatar](protocol.md#video-avatars) never arrives whole: the roster, the
account and the IAM carry only `avatar_video {mime_type, sha256, size_bytes}`. A
client downloads `GET /v1/accounts/{id}/avatar-video` once per digest, checks the
SHA-256, keeps the file on disk under that digest and drops files nobody refers to
any more. It plays the video muted and looped only in large avatars (Contact Info,
where the avatar fills the panel's width, the own profile in Settings and the
profile editor) and shows the still everywhere else; with Low Power Mode or Reduce
Motion on it shows the still there too. In the chat list a tap on a contact's avatar
plays its video once in place, muted, instead of opening the chat; a second tap stops
it, and only one plays at a time.

Both clients remove a contact optimistically: the local caches (messages, unread
counts, pins, banner) are purged first so the list reacts immediately, and the
contact is restored if the `DELETE` fails. Restoring on failure matters because
the server roster is canonical and would otherwise re-add the contact at the
next startup sync anyway.

## History Hydration

History is account-scoped. The current route includes `device_id` only because
signed requests are bound to an active device:

```text
GET /v1/history/{device_id}?limit=500&before_sequence=<cursor>
```

Clients should:

- Start sequence paging with the platform's largest integer, then pass
  `next_before_sequence` until `has_more` is false.
- Prefer `server_sequence` (or the legacy `server_sequences[message_id]` map) for
  oldest-first replay/display order. For a self-sync copy, prefer the encrypted
  `sync_server_sequence` of the original outbound envelope; using the later
  self-sync transport sequence can place the question after a fast bot reply.
  Older clients/servers without causal sequence metadata fall back to timestamp
  ordering.
- Decrypt each envelope locally; the server never sees plaintext.
- Drop a delegated envelope that is not a copy into its delegate's own chat
  (see [Delegated Self-Sync](#delegated-self-sync)).
- Dedupe by `client_message_id` when present, otherwise by transport
  `message_id`.
- Apply reactions, edits, read receipts, and stream deltas through the same code
  paths used for inbox/live messages, in the order docs/protocol.md "The order of
  updates" sets: an edit or a reaction only above the key the message keeps
  (`(edited_at or reacted_at, else sent_at; transport id)`), a `remove` kept as a
  tombstone, stream deltas by `seq`, nothing after `done`. A replayed history or a
  repeated delivery therefore changes nothing. The keys are stored with the message
  (Apple: `update_order` in the message snapshot; Android: the message's reaction
  marks and stream order), and the user's own edit or reaction is keyed by the
  `edited_at` / `reacted_at` its payload carries.
- Skip historical messages whose contact is not already present in the roster
  or local cache.

That final rule prevents deleted contacts from reappearing just because the
server still retains older account history.

A load that failed half way is not over until the next launch. On the Apple clients
(`loadHistoryIfNeeded`, `retryHistoryIfDue`, `TaoHistoryLoadState`):

- the history counts as loaded only once every page has been applied; until then the cached
  messages show and the inbox delivers as usual;
- the inbox loop tries a failed load again — also one the startup sync never reached — after a
  pause that doubles from 5 seconds to 5 minutes, and at once when a poll succeeds after one that
  failed. The loop does not wait for it;
- a retry reads the roster, We and the groups first, as startup steps 4 to 6 do: the replay skips
  the chats it does not know. When the roster cannot be read, the retry counts as failed;
- one load runs at a time, and a second caller joins it. A freeze, a wipe, a rotation that left
  this device out, a deleted account and a switch of account cancel it, and its pages never reach
  the next account's chats. Clearing the local history cancels it too and leaves nothing to load.

A launch replays the whole retained window, thousands of envelopes once bot
streams are counted, so its cost shows on every start. Both native clients
(`replayHistory` in either model) therefore:

- open every envelope before applying the first: decryption needs nothing but
  the keys, so it runs off the main thread, in parallel (`TaoHistoryDecryption`);
- read each plaintext's `version` and `kind` once (`TaoPlaintextProbe`) and decode
  only the payload type that names, instead of trial-decoding each candidate;
- apply the envelopes in one pass with no suspension to a copy of the chats, then
  publish that copy once. Applying them to the live chats redraws the chat list
  and the open chat from a half-replayed history at every yield; with no
  suspension, nothing else (the inbox loop, the user) can write the live chats
  while the copy is out, so publishing it loses nothing.

When appending messages to the local timeline, clients should keep broker causal
sequence separately from the original sender timestamp. Do not rewrite displayed
timestamps to match replay or delivery order.

Ordering rules, all three of which matter:

- **Resolve one key per message before sorting.** "Compare by sequence when both
  messages have one, by timestamp otherwise" is not a strict weak ordering: with
  A(seq 1, t=10), B(no seq, t=5), C(seq 2, t=1) it yields A<C, C<B and B<A, so
  the sort returns an arbitrary permutation. Instead resolve every message to a
  concrete key first — a sequenced message keeps its sequence, an unsequenced one
  is slotted just after the newest sequenced message that precedes it in time —
  and then sort those keys.
- **Never downgrade a known sequence.** History replay revisits messages the
  client already holds. A legacy self-sync copy carries no `sync_server_sequence`,
  and a message sent from this device already stored the authoritative outbound
  sequence from its send response. Adopt an incoming sequence only when it is
  present; letting a missing one overwrite a known one drops the message to
  timestamp ordering and reorders the chat seconds after launch.
- **Reconcile messages that are already cached.** A message first seen live, or
  restored from an older snapshot, may hold a locally-generated placeholder
  sequence. When history supplies the authoritative one, adopt it even though the
  message is a duplicate — otherwise the timeline mixes placeholder numbering with
  real broker sequences and orders every reconciled message after every stale one.

These matter because a bot can answer with a `sent_at` marginally behind the
sender's clock. Timestamp ordering then renders the reply above the message that
triggered it, which is exactly what the causal sequence exists to prevent.

## Inbox And Outgoing Messages

Inbox is device-scoped. Each active device gets its own pending delivery rows,
and each device must ack only its own rows:

```text
GET  /v1/inbox/{device_id}
POST /v1/inbox/{device_id}/ack
```

Outgoing messages are first appended locally as pending. The client requests or
refreshes the subscription, posts the encrypted envelope to `/v1/messages`, then
marks the local message sent with the response's broker `server_sequence` after
the server accepts it.

**One chat's failure stays in that chat.** (Windows: `TaoOutbox`, `MainPage.Outbox.cs`.) Within a chat the
messages go in order; a chat that cannot send now does not hold the others, and sending never
keeps the device from reading its inbox:

- No answer, a timeout, `408`, `429`, `502`–`504`, or a refusal that is not the broker's own: the pass
  stops and everything stays queued for the next one. The inbox is still read.
- The account's own refusals (`401`, a frozen or deleted account) end the pass and go through their
  own handling.
- The recipient cannot take messages yet (the subscription is not accepted), or the broker failed on
  this message (`500`): that chat waits.
- Any other refusal (`404` for a deleted account, `400`, `413` …) will not change by itself: the
  message is marked `failed`, leaves the queue with its sealed envelope kept, and its bubble says
  "Not sent · Retry". Retry, there or in the message's menu, queues it again as the chat's newest.
  A failed message can be deleted, but not edited or put into a report.

**A start without the network** still owes the whole "Startup Sequence". Windows (`TaoFullSync`)
runs it as soon as an inbox poll gets through again, and otherwise after 15 s, 30 s, then 1, 2 and
at most 5 minutes, until it has completed once.

**Sending never holds up receiving.** On the Apple clients the outbox (`TaoOutbox`,
`TaoSharedOutbox.swift`) runs apart from the inbox loop, which only starts what is due and goes on:

- One lane per chat, one message at a time in it. A chat's messages reach the broker in the order
  they were written, also when the first carries a big file, and a message is never in two requests at
  once. Chats do not wait for each other; the retries run in at most four chats at a time, while
  what the person sends starts at once.
- A failure that says nothing about the message (no connection, a proxy's page, `storage error`,
  `server busy`) ends the lane's pass, so the messages behind it keep their place. The broker's refusal of
  the message itself, or a file this device cannot send, leaves that message pending and lets the
  ones behind it go.
- After a pass with a failure the chat waits 2 seconds, then twice as long each time, up to a minute.
  The pause ends when the person sends something in the chat, when a poll succeeds after one that
  failed, and when the iOS app comes back to the front. Pending deletions have a lane and a pause of
  their own, and go after the message they delete has left the wire.
- A freeze, a wipe, a rotation that left this device out, an unconfirmed order, a deleted account
  and a switch of account cancel every lane. What was not accepted stays pending with its
  account; nothing of one account goes out under another. A message the broker accepted is marked
  sent even when its lane was stopped meanwhile. A request cancelled after the broker took it and
  before its answer goes again with the same `client_message_id`, by which receivers drop the copy.
- The self-sync copy for the account's other devices is owed from the moment the message is marked
  sent: its sealed envelope is kept in the snapshot (`owed_self_sync_copies`) with that mark and struck off when
  the broker has taken it. A copy that was cut off — the background time ended, the connection went,
  the app was ended — goes in a lane of its own, after a relaunch too, as the same envelope with the same
  `message_id`, so the broker holds it once. A copy of a message deleted meanwhile is dropped (the
  tombstone covers it), and so is one the broker itself refused five times. Reactions, edits and
  the call line keep their copies best-effort.
- Keys reissued while a file goes up: the upload, like every signed request, takes the new keys
  and goes again once ("Key rotation"), and the message is sealed to the contact's keys held when the
  upload is done.

### Sending in the background (iOS)

A lane holds a background task (`beginBackgroundTask`, `TaoIOSBackgroundTime`) from its start to its
end, whether the app is in front or not, so a send begun just before leaving the app has the time
iOS grants (usually about 30 seconds) to finish. One task covers all lanes. When the time is over, the requests are
cancelled, the messages stay pending and the task ends before the handler returns; they go again
as soon as the app is in front, or after the first pause when something else (a call, a live
location) keeps the app running.

A message the broker accepted is marked as sent even when its lane was stopped meanwhile, and the
snapshot is written before the time is given back.

Uploads do not use a background `URLSession`, so a file that needs longer than that waits for the
app. What stands against it:

- a signed request carries a timestamp the broker takes for five minutes and a nonce it takes
  once, while a background session starts a request when the system likes and repeats it by itself;
- a background session uploads from a file and reports to a delegate, possibly in a new process, while the
  upload's key, the parts already sent (`TaoFilePartUploads`) and the message waiting for the
  descriptor live in memory;
- the message itself must be sealed and signed after its last file is up, by an app that is running.

It needs upload permits that outlive the signature window, or resumable uploads, in the protocol first.

Android also watches the default network while its process lives: a network that comes
back, another one, or one Android has just found the internet behind wakes the poll loop
at once and starts its pauses between tries (up to 30 seconds) from the beginning.

### Attachments

When sending file or video attachments, clients should populate both
`mime_type` and `document_type`. `mime_type` is the portable content type, while
`document_type` is the platform document type (`UTType.identifier`) used by
native clients for more precise handling, for example `com.adobe.pdf` for PDFs
and `org.openxmlformats.wordprocessingml.document` for Word documents.

One message carries up to ten attachments ([several attachments](protocol.md)).
The composer's tray collects them in the order they are added — picked several at a
time, dropped, pasted or taken with the camera — and a second one joins the first
rather than replacing it. The eleventh is refused with "A message can carry up to 10
attachments." Send makes one message of the whole tray, the text its caption, and
each file goes to the broker as an encrypted lazy file of its own. A message shows
every attachment it carries: two or more photos and videos as one album grid (rows
of two or three square tiles, the threes last — docs/client-ui.md §4.9 "Album"),
files as a list of chips below it, and a voice note as its row. A message has one
voice note at most.

**Sending files on Android.** Only an answer says that a broker has no encrypted files:
a `GET /v1/server-info` without them in its list, or a 404. No network, a timeout or a
5xx is not that answer: nothing is sent, the files and the caption stay in the composer,
and the chat says why. To a broker that really has none, files go inside the message up
to 8 MiB a message; more is refused the same way. A voice note that cannot be uploaded
goes inside its message through the outbox when it has at most 512 KiB (about a minute);
a longer one is kept in the composer's tray, sealed with the store key under
`filesDir/kept-recordings`, until Send sends it or ✕ deletes it. Each kept recording goes as
its own message, before the one made of the other files and the text, and takes no
place among the ten. Try Again on a refused message uploads what it holds inside past
512 KiB, where the broker takes files. Send belongs to the client, not to the screen: it
goes on when the chat is left or the phone turned, the composer shows it on return and
takes no second Send meanwhile, and once the message is queued the client removes from
that composer what went, and only that.

A picked or recorded video is prepared before it goes out
([video attachments](protocol.md)): an MP4 with H.264 and AAC, at most 1280 px on
its longer side (re-encoded when bigger or in another format), with its first frame
as a ≤ 320 px JPEG `poster`, `duration_ms` and the displayed `width`/`height`. It has
no size limit of its own (a big one goes [in parts](protocol.md#big-files-in-parts), up to
the 500 parts a file may have), and it
always travels as an encrypted lazy file. Receivers draw the poster with a play button and the length,
and play the video with sound when it is opened.

Photos and videos load without a tap. A photo, a video or a voice message held on the
broker (`blob`) starts downloading as soon as its bubble is shown: a photo appears in
place of its spinner, a voice message gets its waveform and a video's play button
turns into the download's progress ring, so opening it plays at once. A failed photo
offers Try Again in its place, and a failed video goes back to its play button, so
playing it retries. Only what is on screen downloads, never history being decoded or
indexed or a search, and a download nobody has waited for during two seconds (the
bubble scrolled away, no player open) stops; the grace keeps it through the bubble
handing over to the player or a quick scroll back. Each file has at most one download at a time: a player
opened while the bubble is still fetching joins it and shows its progress. The
ciphertext lands in the [file cache](protocol.md#saved-messages-and-encrypted-lazy-files-schema-16);
plaintext stays in memory only for as long as it is shown. Other files still download
when they are opened, saved or kept offline. The Windows client does not cancel a
download its row no longer shows, and its voice messages still wait for Play.

To make sent messages appear on sibling devices, the sender also creates a
same-account self-sync envelope whose encrypted payload carries the original
outbound `sync_server_sequence`. The server stores it in account history and
delivers it to other active devices on the same account, excluding the sending
device.

## Key pinning and the safety code

A contact's keys come from the broker — the roster, `GET /v1/accounts/{id}`, a
contact bundle, the We list, a contact card somebody sent — and a broker could
hand out keys that are not the contact's. Before this change every client took
whatever came and replaced the stored keys silently. Now:

1. **Checked on the way in.** Every payload with an account's keys is checked:
   the account id must be the hash of the signing key (base62 of SHA-256) — or,
   for an account that reissued its keys, its `key_chain` must hold for the id and
   the two keys ("Key rotation") — and `key_bundle`, when the payload has one, must
   verify under that signing key over the two keys and `issued_at`
   (`docs/protocol.md` "Key bundle v2"). A payload that fails is not applied; the
   Activity log names the account and the reason. A signing key changes only along a
   chain the account signed ("Key rotation"); what else can change under one id is
   the encryption key, and that is what the rest of this section is about.
2. **Pinned.** The first keys seen for an account are kept: trust on first use.
   An encryption key that differs from the pinned one is **not** applied unless
   it comes with a bundle that verifies under the pinned signing key and has a
   newer `issued_at` than the pinned one, or with a chain that holds and contains
   the pinned signing key — that is a rotation the account itself signed, taken
   silently ("Key rotation"). Otherwise the contact keeps
   its pinned keys, the offered key is held aside with the time it was seen, and
   the chat shows a blocking notice — "{name}'s security key has changed" — with
   two actions: **Compare safety code** (opens Contact Info at the code) and
   **Accept new key** (replaces the pin, clears the notice, drops the verified
   badge). Sending to the contact is paused while the notice stands: an outgoing
   message would be sealed to a key nobody vouched for. Receiving goes on, under
   the pinned signing key ("Message authenticity" below).

   **First keys without a bundle**. On a broker that lists `key-bundle-v2`
   every account has a bundle, so an account seen for the first time whose
   payload has a signing key that names it, no `key_bundle` and no `key_chain`
   is not trusted on first use: the broker alone could hand out its own X25519
   key for it. The keys are stored with the contact as an **unsigned hold**
   (`pending_keys` with `"unsigned": true`): the signing key names the account,
   so receiving works; sending is paused as for a changed key, and the chat's
   notice says `key_unsigned_footnote` ("{name} has no signed key yet. Sending is
   paused until you compare the safety code or accept the key.") with **Compare
   Safety Code** and **Accept Key** (`key_unsigned_accept`); a toast
   `key_unsigned_toast` comes once. The hold ends when a payload brings a bundle
   that verifies (or a chain) — the keys are then applied as any first keys —
   when the person accepts the key, or when the person marks the contact
   verified after comparing the code (the code is computed from the held keys).
   An unsigned hold is no pin: further payloads are decided as first keys again,
   and the hold stays even if the broker later stops listing the capability. The
   same holds for the shared pin store's group and We members: no copy is sealed
   to an unsigned member. On a broker without `key-bundle-v2` first keys are taken
   as before; an account with a chain or a bundle behaves as before everywhere.
   Every bot made with the Python library publishes a bundle (at registration,
   and with `PUT /v1/accounts/me/keys` for an account from before the bundle).
3. **The safety code.** Contact Info shows the 60 digits of `docs/protocol.md`
   "Safety code" as 12 groups of five, from the own account's keys and the
   contact's pinned keys, and a Baukode (docs/protocol.md "Baukode") of
   `taos://safety-code/{own account id}/{contact account id}/{60 digits}`. The
   two people read the digits to each other or hold the phones side by side. Only
   the **in-app camera** (the iPhone's scanner) may compare such a code with its own
   digits and, when they match, mark the contact verified, saying whether they
   matched. The code is computed from public keys, so anybody can make a matching
   one: the same link opened from outside the app, tapped in a message, or
   read from a picture (Photos, an image file) marks nothing — it opens the
   contact's Contact Info at the code for the person to compare ("This safety code
   is for another conversation." when it names no chat here). Android neither
   registers nor reads safety-code links. Whoever compared taps **Mark as verified**;
   the badge is local to the device, shows in Contact Info and the chat header,
   and is dropped when a new key is accepted.
4. **The own account.** A client whose account has no v2 bundle yet — one made by
   an older build — signs one at its first start on a broker with
   `key-bundle-v2` and sends `PUT /v1/accounts/me/keys`; the bot library does the
   same.

Stored per contact, in the snapshot or the database, and sent nowhere: the
pinned `signing_public_key` and `encryption_public_key`, the `key_bundle` last
verified, the `key_chain` that brought them, the keys the broker offered that differ
(with when, and `unsigned` for an unsigned hold), `verified_at`, and `keys_reissued_at`
("Key rotation", Contacts).

## Key rotation

docs/protocol.md "Key rotation and device keys (schema 32)". Everything here happens only when
the broker lists `key-rotation`.

**What a device keeps.** The account's identity grows four fields, stored where the keys are
("State Ownership") and read back by every build from now on; an identity an older build stored
lacks them and means generation 0, the account id the hash of the signing key, no earlier keys
and no device key yet:

- `account_id` — the account's id, which after a rotation is no longer the hash of the current
  signing key;
- `key_generation` — how many times the account reissued its keys;
- `previous_encryption_private_keys` — every earlier encryption key, oldest first. Opening an
  envelope (and a report's `message_key`) tries the current key, then these, newest first: a
  contact that has not yet learned the new key seals to an old one, and the history was sealed
  to them;
- `device_private_key` — this device's own X25519 key. Made at the first start that needs it,
  never in a transfer code or link (the export for a transfer leaves it out), erased with the
  account.

**At every start**, after the device is registered (step 1 of "Startup Sequence"), the client
sends `PUT /v1/devices/{device_id}/key` with its device key certified by the current signing key.

**`401 key_rotated`** from any request (the live handshake too) means another device reissued
the keys. The client fetches `GET /v1/devices/{device_id}/key-package` (signed with the key it
has), opens it with its device key, checks it as the protocol says — the account, the
generation, the chain, the private keys against the chain's last record, its own signing key in
the chain — and stores the new identity: the new pair, the new generation, its current
encryption key added to the earlier ones. Then it sends again what was refused, once. Requests
racing it wait for the one fetch.

**Left out.** A `404 key_package_not_found` — this device was left out — or a package that does
not check means the device no longer has the account's current keys. It does **not** erase itself
(whoever holds the account's keys could reissue them with nobody's package and so erase
every device of the owner). Instead:

- everything stops, as for a freeze ("Frozen accounts"): no sync, inbox loop, history paging,
  sends or retries, and no request at all — there is nothing this device could sign that the broker
  would take. Nothing is erased: the store, the outbox and the old keys stay;
- a flag `{"account_id", "at"}` is kept next to the frozen flag (`taos.keys-left-out`; Android in
  its identity store), so a relaunch shows the question again before any network answer;
- the app shows the **keys-left-out screen** full-screen (client-ui.md §4.22.8): `keys_left_out_title`,
  `keys_left_out_body`, and two answers:
  - **It was me — erase this device** (`keys_left_out_erase`): the erase a left-out device used to
    do by itself — as a remote wipe does ("Remote wipe"), with the marker `{"by": "keys"}` and the
    erased screen with `wiped_body_keys`;
  - **It wasn't me** (`keys_left_out_not_me`): shows `keys_left_out_not_me_body` under the buttons —
    reissue the keys again from another own device that still works (Settings › Devices › Reissue
    Keys…) and erase the devices you don't recognise; with no other device, contact the server's
    admin. Nothing else changes; the screen stays. (The account cannot be brought back on this very device.)

A hermetic launch keeps no flag and never erases.

**Reissuing.** One procedure, the same on every client (`TaoKeyRotation` in TaoCore.swift,
`Identity::rotate` in tao-core, `AccountKeys.rotate` in the bot library):

1. `GET /v1/devices`: the account's devices with their device keys, and its own `key_chain`.
2. Make a new signing key and encryption key; write the record (generation + 1, the current
   signing key as `previous_signing_public_key`, `issued_at` now) and sign it with the current
   key and the new one; sign the new keys' bundle with the same `issued_at`.
3. Seal a package for every other device that is active, not being erased and has a device key
   whose certificate verifies under the current key for this account and that device id ("Device
   request keys", "Retired keys"), or that has not taken the last keys yet ("Late devices", below).
   The rest are left out, and named: the body's
   `leave_out` lists every such device id (`[]` when none). Every other active device that is not
   being erased is in `packages` or in `leave_out`; the broker refuses a rotation that skips one
   (`400 key_rotation_devices_unlisted`, docs/protocol.md "Key rotation and device keys"). A device
   being erased is in neither.
4. `POST /v1/accounts/me/keys/rotate`. On `200` store the new identity (the old encryption key
   joins the earlier ones) and fetch the roster; on `409 key_rotation_stale` another device was
   first: drop the new keys and wait for `key_rotated`.

The client reissues the keys:

- **after Erase…** succeeds on another of its devices, at once and without another question;
- when the inbox answer (or `GET /v1/devices`) says `"key_rotation_due": true` — the admin erased
  or removed a device — at most once a minute;
- when the person asks: Settings › Devices › **Reissue Keys…** (`keys_reissue`), which asks
  `keys_reissue_confirm_title` / `keys_reissue_confirm_body` with the labels of the devices that
  will get the keys (`devices_this` for this one), **Reissue** (`keys_reissue_button`) and Cancel;
  then `keys_reissued`, or `keys_reissue_failed` with the error. The Devices footer gains
  `keys_reissue_footer`.

**Who would be left behind.** The confirmations of **Erase…** and **Reissue Keys…** end with a
paragraph `keys_left_behind` that names the other devices a rotation now would give no package, when
there are any (for Erase…: besides the one being erased, and only when the broker lists
`key-rotation`). The names come from the same decision as step 3 over the list the screen shows —
`TaoKeyRotation.packageKeys` in Swift, `Identity::rotation_leaves_out` in tao-core — never from whether
a device merely has a key.

**Late devices** (since January 2027, docs/protocol.md "Late devices"). A rotation writes down whom it
gives a package, device id and package public key, as `packaged_devices`: in the identity it makes, kept
with the private keys (the raw key export in the device's secure store; not in a transfer), and in the
plaintext of every package (at most 40), from which the devices taking it keep the same list. A device
whose certificate does not hold under the current key still gets a package when its entry in
`GET /v1/devices` says `"key_package_waiting": true` **and** the list has its id with the very package key
its certificate shows; the package is sealed to that key. Nothing else about a retired key changes. So a
device that was offline through several rotations takes the newest package when it opens and goes on.
Windows: should the Credential Vault refuse the longer entry, the keys are saved without the list.

**Contacts.** A payload's keys are checked with its `key_chain` ("Key pinning and the safety
code", step 1): the chain must hold for the account id and the two keys. A signing key that
differs from the pinned one is a rotation, taken with its encryption key, when the chain holds
and contains the pinned signing key. Sending goes on, but it is not silent (a stolen key can
sign a chain too): the verified badge is dropped — the person compares the new safety code to set
it again — and the chat shows a note over the timeline, `key_reissued_footnote` ("{name} reissued
their keys. Compare the safety code again to mark them verified."), with **OK**
(`key_reissued_ok`) to dismiss it; marking the contact verified dismisses it too. The note's time
is kept with the contact (`keys_reissued_at`). Members of groups and We in the shared pin store
lose their verified mark the same way; their note is the group's key banner when a key is held,
none otherwise. A chain that holds but does not contain the pinned key — two chains for one account —
is held aside with the blocking notice like any other key change, and so is a chain that holds but
does not continue the one stored with the contact ("Retired keys", Chains). The chain is stored with the
contact (it is public) and given to the envelope check.

A message may be signed by a key newer than the pinned one: the contact reissued its keys after the
last roster. So a signature that fails is not the last word. The client asks
`GET /v1/accounts/{id}` about the signer, once per signer and page (inbox, history), and checks the
envelope again under the pinned key and the chain the answer brought. That chain is taken only when it
holds and continues the one stored, so the broker alone cannot put another key in its place. What fails
again is dropped. When the broker does not answer, nothing is known yet: the envelope stays in the
inbox for the next poll, and a history page skips it. Keys other than the pinned one make the roster
due at once; it brings the contact's new encryption key and the note above. A call's invite is checked
the same way, and one that could not be checked is tried again with the next poll while the call rings.
Not asked about: a v1 envelope out of place, a retired key past its window, and the own account, whose
new keys `401 key_rotated` brings.

**The own account.** Its chain is kept with the identity's public data (from `GET /v1/devices`,
the package answer, or the own account lookup) and checks the self-sync copies and the history
the account's devices signed before a rotation.

### Device request keys

docs/protocol.md "Device request keys (schema 44)" and "Request canon v3". Everything here happens
only when the broker lists `device-keys-v2` (the key and the certificate) and `request-v3` (the
canon); a broker without them gets what it got before.

**What a device keeps.** A fifth field next to `device_private_key`: `request_private_key`, this
device's Ed25519 request key (the 32-byte seed, base64url). Made at the first start with a broker
that lists `device-keys-v2`, with the device key when that is made too; never in a transfer code or
link, never in a backup, erased with the account — stored exactly where and how the device key is
(Apple: in the Keychain export with it; Android: in the identity store with it; Windows: in the
Credential Vault export with it, added once to an identity an older build stored; the bot library: in
its state file with it). Besides, the device remembers that **its request key is bound** at its
server (the server origin, the account id and the device id it was bound for) — in the settings the
notification and share extensions read too (Apple: the App Group's defaults; Android: with the
identity; Windows: LocalSettings `device-key-bound:{account}`, and `device-key-taken:{account}` for
the screen below). A wipe clears it with the rest.

**Signing.** With a broker that lists `request-v3`, every signed request — the app, the notification
extension, the share extension, file downloads and uploads, the live handshake — uses canon v3 with
`host:` the origin of the server address the request goes to (scheme and host lowercased, the default
port dropped) and the headers `x-tao-signature-version: v3`, `x-tao-signer`, `x-tao-host`:

- `signer:device`, signed with the request key, once the device knows its key is bound there;
- `signer:account`, signed with the account's key, before that — and for `POST /v1/devices`, always.

A broker that lists `request-v2` but not `request-v3` gets v2, as before. The central transport sends
a request **once more** with the other signer when the answer is `401 device_key_required` (the key is
bound after all: remember it, sign with the device) or `401 device_key_unknown` (the broker does not
know the binding — a new server, a reset one: forget it, sign with the account and claim again at the
next start); a second such answer is an ordinary error, never a loop.

**At every start**, after the device is registered (step 1 of "Startup Sequence"), the client makes
the request key if it has none and sends `PUT /v1/devices/{device_id}/key` with a certificate v2
(both public keys, the account's current `key_generation`, `issued_at` now in ms, signed by the
current account key and by the request key): signed with the request key when it is bound, otherwise
with the account's key — the **claim**. `200` means bound: it remembers it. `401 device_key_required`
means it is bound: it signs again with the request key; if that is refused too (`401` invalid
signature) another installation bound this id first (below). With a broker that lists `key-rotation`
but not `device-keys-v2` it sends the v1 certificate, as before. A new device — a transfer, a fresh
account — sends the certificate v2 in `POST /v1/devices` itself (signed with the account's key) and is
bound from its answer; a `409` "device already exists" there is done, as before.

**Rotation.** Reissuing (step 3 of "Key rotation") seals a package to a device with a certificate v2
only when it verifies — both signatures — under the account's **current** signing key, with
`key_generation` the current generation, for the account id and that device id; a device with a v1
certificate as before (under a key of the chain). "Late devices" above are the exception; every other
device goes in `leave_out`. The body of
`POST /v1/accounts/me/keys/rotate` carries `device_key`: this device's certificate v2 under the **new**
keys (the new generation, signed by the new signing key and by the unchanged request key). After
taking a package (`401 key_rotated`), the device sends `PUT /v1/devices/{device_id}/key` with a
certificate under the new generation, signed with its request key, before it sends again what was
refused. A `401 key_rotated` naming the generation the device already holds means only its
certificate is stale (it took the keys but did not recertify): it recertifies and fetches nothing.
That needs no proof from the `key_chain` ("Signed orders"): the device keeps the keys it has, so
nothing is taken on the broker's word; only a newer generation goes through the chain check.

**Another installation bound this id.** `409 {"error": "device_key_bound"}`, or a claim its own
request key cannot answer, means another installation claimed this device's id first — someone with
the account's keys, while this device was not updated yet. The device stops as for the keys-left-out
screen (no sync, no requests; nothing erased) and shows `device_key_bound_title` /
`device_key_bound_body` with **Move to a New ID** (`device_key_bound_move`): it picks a new device
id, registers it (`POST /v1/devices` with a certificate v2, signed with the account's key), keeps
everything it holds and starts again under it, then says `device_key_bound_moved` — the old id is now
one of the account's other devices in Settings › Devices, for the person to erase (which reissues the
keys). A failure shows `device_key_bound_failed` with the error and the screen stays. Nothing is
kept for it: the claim at the next start finds it again. A hermetic launch never shows it.

### Retired keys

docs/protocol.md "Retired keys (December 2026)". No capability: these rules hold with every broker.
Nothing here adds a screen; what fails is said the way the check already says it. Android's Activity
log is localized, so it gains three lines (en/ru/uk): `activity_own_chain_conflict`,
`activity_group_signed_again`, `activity_group_sign_again_failed`; the Apple clients write the same
in their (English) Activity log.

Windows keeps the marks below in the account store's `key_chain_marks` table, signs again what
the outbox sends at every send (the queued JSON is not rewritten), and its admin client signs its
groups and We again once per launch and key generation; with no Activity log, it says those lines on
the status line.

**When the device learned of a rotation.** For every record of every key chain it holds — contacts,
group and We members, accounts it looked up, its own account — the device keeps `learned_at`: the
time (Unix ms, its own clock) a chain with that record first reached it, keyed by the account id, the
record's `generation` and its `signing_public_key`. It is set once and never moved; a record without
one gets it the first time it is looked at (so chains known before this update start their 7 days at
the update). It is public data, kept with the chains: Apple in the App Group's defaults
(`taos.key-chain-learned-at`), so the notification extension reads and writes the same marks; Android
in its preferences next to the identity; the bot library in its state file. A wipe or leaving the
account clears it with the rest. A hermetic launch keeps it in memory only.

**The envelope check** ("Message authenticity", step 2) takes, besides the envelope and the signer's
chain, where the envelope came from (`fromHistory`, as for v1), the marks and the clock. Under a
retired key it gives:

- `retired` — taken: `sent_at` not later than the retiring record's `issued_at`, and the envelope
  comes from a stored page, or the device learned of that record less than 7 days ago;
- `retired_window_closed` — failed, like any signature that does not hold (acknowledged and dropped
  from the inbox, its Activity line and toast), with the reason "a retired key, learned of more than
  7 days ago";
- under the current key `current`, and `invalid` for the rest, as before.

The rule is one function in each implementation: `TaoEnvelopeVerification.check(…, fromHistory:,
now:)` with `TaoKeyChains.learnedAt` in TaoCore.swift; `envelope_key_verdict` in tao-core
(`envelopeKeyVerdictData` on Android); `envelope_key_verdict` in the bot library.

**History keeps what the device has.** A history page, an `around` window, Saved Messages: an
envelope whose `message_id` the device already holds is not taken again — the local message stays as
it is, whatever the broker sends now under that id.

**The outbox is signed again.** After the device takes new keys — its own rotation, or a package —
every envelope still waiting in its outbox (direct, self-sync, Saved Messages, We and group copies,
a retry of a refused send) that does not verify under the current key is signed again with it before
it goes: the same envelope, the same `message_id`, a new `envelope_signature`. The broker answers a
copy it already stored with its `server_sequence`.

**The admin signs its groups again.** The server admin's client (and an earlier admin's, for what it
still administers), after its keys change and at every start, looks for groups and We whose latest
revision it signed with a key that is no longer its current one, and issues for each the next
revision with the same content (the hand-over's preparation, keeping itself as the admin: members
less those who left against the latest revision and deleted accounts), signed with the current key,
without a question. A `409 group revision conflict` reads the group again and tries once more; any
other failure waits for the next start. An earlier admin's group that waits for its hand-over is
handed over instead (the hand-over is signed with the current key too).

**Groups, We and leave statements** are applied as the latest only under the signer's current key
(the shared decision — `TaoGroups.decision`, `group_document_decision`, the bot library's
`group_document_decision` — answers `invalid` for a new latest revision under a retired key, `same`
for one the device applied already). The revisions before the latest, read with `…/revisions`, are
checked as history: chained by `previous` to the latest one, signed by their admin's key of their
time. A leave statement the device has not stored is checked with `verify_group_leave_current`
(Swift `TaoGroups.verifyLeave(…, currentOnly: true)`); stored ones are not checked again.

**Device certificates.** Reissuing the keys ("Key rotation", step 3) seals a package only to devices
whose certificate verifies under the account's **current** signing key: v2 at the current generation
as before, and now v1 too. Every other device goes in `leave_out`, except a late one the last rotation
itself gave a package ("Key rotation", Late devices).

**Chains.** Every place that keeps a chain for an account — the process's chain registry
(`TaoKeyChains`), a contact's stored `key_chain`, the shared pin store's members, the own identity —
replaces it only by `chain_replacement(held, offered)` = `replace`. `keep` changes nothing. A
`conflict` keeps the held chain and records the offered one as a changed key: for a contact or member,
the blocking notice of "Key pinning and the safety code" (`pending_keys` with the offered keys; the
person compares the safety code or accepts, and accepting takes the offered chain); for the own
account an Activity line, nothing else. A chain that does not hold is refused before this, as before.

## Message authenticity

Every envelope a client takes in — from the inbox, the live socket, a history
page, `history/around`, a bot's chat banner — is checked against the key of
the account that signed it before it is decrypted (`docs/protocol.md`
"Messages"). The signer is `delegated_by` when the broker set it (a delegate's
self-sync copy), else `sender_account_id`. The check has three parts, in this
order:

1. the signing key must be the one the signer's account id names (the id is
   base62 of SHA-256 of the key) — or the signer's `key_chain` must hold for the id
   and that key ("Key rotation") — so nobody can hand a client somebody else's key
   for an account;
2. `envelope_signature` must verify under that key over `canonical_message` of the
   envelope's version: `tao-silence:message:v2` for `"version": "v2"`, the v1 canon for
   a stored envelope without `version` (`docs/protocol.md` "Envelope v1, read only");
   any other `version` fails. A v1 envelope fails before this step — before any key is
   looked at — unless it comes from a stored page (a history page, `history/around`,
   Saved Messages, a report, a bot banner) **and** its `sent_at` is before
   2026-11-11T00:00Z; from the inbox, the live socket, a push or a call's invite it
   always fails. Under a retired key of the chain it verifies only when
   the envelope's `sent_at` is not later than the `issued_at` of the record that retired
   that key (`docs/protocol.md` "Key rotation and device keys") and — from the inbox, the
   live socket, a push or a call's invite — the device learned of that record less than 7
   days ago ("Retired keys");
3. the broker-attested fields (`server_sequence`, `delegated_by`, push hints,
   deletion keys) are not in the canon and do not take part; `chat_id` is in the v2
   canon (`chat-id:` line, signed by the sender) and only a stored v1 envelope's is
   the broker's.

Where the key comes from: the client's own account, the roster (contacts keep
`signing_public_key`; a roster snapshot from before this change fills it in on
the next roster sync), the We member list, and otherwise `GET
/v1/accounts/{id}`, cached for the launch.

Three outcomes: **verified**; **failed** (the key does not name the account, or
the signature does not verify under it); **unknown key** (nobody has the
signer's key, the broker included). The policy is **`drop`** (since 2026-11-10;
the check shipped in `warn` on 2026-11-09, which took everything and only said
so):

| outcome | inbox / live | history page, `history/around` | bot banner |
| --- | --- | --- | --- |
| verified | taken | taken | shown |
| failed | acknowledged, so the broker does not hand it out again, and dropped: never decrypted, shown or stored | skipped | not shown |
| unknown key | not acknowledged: left in the inbox for a later poll, which asks the broker for the key again | skipped | not shown |

A failed envelope is also said: one Activity-log line per envelope with the
message id and the reason, and one toast per signer per launch — en "A message
from X failed its signature check and was not shown.", ru «Сообщение от X не
прошло проверку подписи и не показано.», uk «Повідомлення від X не пройшло
перевірку підпису й не показане.»; Windows says it on the status line. Before a history page or an `around` window is checked, the client asks
the broker for the key of every signer it has none for, as the inbox does, so a history
envelope is skipped only when the broker cannot name its signer either. The
policy is one constant per client (`TaoEnvelopeVerification.policy` in
TaoCore.swift and on Android, `TaoEnvelopeVerification.CurrentPolicy` on
Windows); the bot library drops too.

The primitives are shared: Swift `TaoEnvelopeVerification` (TaoCore.swift,
CryptoKit); `verify_envelope_signature` and `account_id_for_signing_public_key`
in tao-core (Android through UniFFI, Windows through the C ABI); the Python bot
library. The same vectors — three envelopes the Python library signed and five
forgeries, `Bot/tests/envelope_vectors.json` — run everywhere, through the
policy: the genuine ones are taken, every forgery is dropped, an envelope with no
key waits. `cargo test` in `Client/tao-core`; `TaoEnvelopeVerificationTests` and
the inbox test of `TaoInboxTests` on the Mac; the `envelope-verification` check
of the iOS self-test; `TaoEnvelopeVerificationTest` on Android (the JDK's
Ed25519 on the same canon, since the core does not load on the JVM); the
interop tests on Windows (through the core's C ABI).

**Ids off the wire**. An envelope's sender and signer, and any
account id a client reads from the wire, go into a request path only when they are account
ids: base62, 1 to 200 characters (`TaoGroups.isAccountID`, Android `taoIsAccountId`), and on
Apple not the reserved `me`. An inbox envelope whose sender or signer is not one is acked and
dropped before any lookup. Apple also refuses, before sending, any `/v1/accounts/<x>`,
`/v1/blocks/<x>` or `/v1/roster/<x>` request whose `<x>` is neither `me` nor an account id
(`TaoAccountPath`), answering as the broker would ("account not found").

**A sender the broker does not know**. When a direct envelope's signature checked out
but the chat for its sender cannot be made because `GET /v1/accounts/{id}` answers
`404 account not found` (the account was deleted since), the envelope is acked and dropped
with an Activity line, and the poll goes on: thrown, it stopped the poll before the ack, so
that envelope and every one behind it stayed in the inbox for good (Apple), or it was looked
up again every poll forever (Android). Apple first makes sure the words are not about this
account's own registration (`accountIsOnServer`); if they are, the error goes up and the
client registers again. Any other failure (offline, 5xx) still leaves the envelope for a
later poll.

### Envelope v2

Every envelope a client seals is v2 (`docs/protocol.md` "Envelope v2"): the header
first, then the ciphertext bound to it as AAD, the key bound to both public keys, the
plaintext padded to 256 B / 1 KiB / 4 KiB / multiples of 4 KiB. Every envelope it opens
is v2, or a stored v1 one (no `version`) from before the flag day — history, `around`,
Saved Messages, a banner, an inbox row accepted before the switch — opened the old way
after its v1 signature holds. The v2 header includes `chat_id` (`we` on a copy in We,
none on a direct message), so a We copy is sealed with it: `TaoAccount.messageEnvelope(…,
chatID:)` in Swift, `create_message_envelope(…, chat_id)` in tao-core (UniFFI
`createMessageEnvelope(…, chatId)`, the C ABI's `chat_id` input). Opening needs the
envelope's header, not just its nonce and ciphertext, so every opening API takes the
whole envelope: Swift
`TaoAccount.decrypt(envelope:)` and `messageKey(for:)`; tao-core `decrypt_envelope` /
`message_key_for_envelope` (UniFFI `decryptEnvelope(envelope)` /
`messageKeyForEnvelope(envelope)` on Android, the C ABI's `tao_identity_decrypt_json` and
`tao_identity_message_key_for_envelope` with the envelope's JSON on Windows). An
envelope that does not open — a wrong tag, no padding marker — is handled as before
("does not open": acknowledged and dropped from the inbox, skipped in history). A report's
`message_key` is the key of the envelope's own version.

## Delegated Self-Sync

An account can let a bot write the account's own side of their chat
(`docs/protocol.md`, "Delegated Self-Sync"), so what the person typed to the bot
in a browser extension shows up in the native chat as their own message. Both
clients apply one rule, `TaoDelegatedSelfSync.accepts` in `TaoCore.swift`, in
every receive path — the inbox poll, history hydration and the "around" window
— right after decryption:

- An envelope without the broker-attested `delegated_by` is not affected.
- An envelope with it counts only when **all** of these hold — a delegate can
  write into its own chat, as the account's own messages, and nowhere else:
  1. `delegated_by` is not empty and names a delegate **this account granted**, as
     the device's own record says (below) — the broker attests the field but does
     not decide it;
  2. it is a same-account envelope (`sender_account_id` and `recipient_account_id`
     both the own account);
  3. it is in no shared chat: the envelope has no `chat_id` (or an empty one) and
     the payload no `chat`;
  4. its payload is v1 and its kind is `tao-silence-message`, `tao-silence-stream`,
     `tao-silence-edit` or `tao-silence-reaction` — never `tao-silence-settings`, a
     tombstone (`tao-silence-delete`), a read receipt, a secret answer or any other
     kind;
  5. its plaintext `sync_recipient_account_id` equals `delegated_by`.

  It is then an ordinary self-sync copy: an outgoing row in that chat (or the
  stream, edit or reaction of one), no unread, no announcement.
- Anything else is acknowledged (inbox) so the device's queue moves on, and
  discarded.

Clients never send `delegated_by`; the broker drops it from `POST /v1/messages`.

The grant lives on the server, and the account's own record of it lives in its
**account settings** ("Account settings"): an entry
`self_sync_delegate:<bot account id>` with a boolean value, merged and synced
between the account's devices by the ordinary self-sync (never by a delegate:
rule 4). Contact Info of a bot carries the switch (`docs/client-ui.md` §4.15):

- `GET /v1/delegations` when the page appears. The switch shows **on** only when
  the broker lists the grant *and* the account's record has it. A grant the broker
  lists that the record lacks (one made before this rule, or one the broker made
  up) shows **off**, and its copies are refused; turning the switch on confirms it.
  A recorded grant the broker no longer lists was revoked: the entry is set to
  `false` (the safe direction).
- On: `PUT /v1/delegations/{bot_account_id}` with `{"scope": "self-sync"}`, then
  the entry is set to `true` and the settings are sent to the account's devices.
  Off: `DELETE` (a `204` with no body), then the entry is set to `false`.
- A device replaying history applies the account's settings first, so a grant
  recorded anywhere in the history counts for the copies around it; a device that
  has not yet learned a grant refuses that delegate's live copies until it has.

## Quiet Messages And Origins

A message payload may carry `quiet: true` and `origin: {surface, label?}`. Both
are optional on decode, like every other payload field (the macOS payload no
longer requires `attachments` either, so a bot's text-only JSON never falls back
to raw text).

- `quiet` is honoured only when the chat's roster kind is `bot`. Such a message
  is stored and shown, but it does not raise the unread count or the
  first-unread anchor, records no thread-reply notice, is not announced, and its
  audio is not auto-played (it is still transcribed). A streamed message's
  deltas and `done` inherit the anchor's flag. The flag is not persisted: all it
  silences happens on arrival.
- `origin` is persisted on the local row and shown as a caption under the
  bubble (`docs/client-ui.md` §4.8.12).

## Notifications

What announces an incoming message, and how loudly (`docs/protocol.md`,
`push_behavior`):

- **Only a message notifies.** An envelope carrying a `tao-silence-message` may
  go out with `push_behavior` `notify` (never with a `push_preview`, retired in
  schema 27: "Notification text comes from the device" below). A reaction, edit,
  read receipt, profile update (IAM) or delete goes out with `suppress`, in a
  direct chat as in We. If one of them notified, the peer would get a "New
  message" alert and the sender's push window would open on it, so the reply
  right after it would arrive quietly. The Apple clients decide by the
  plaintext's kind (`TaoPlaintextProbe.mayNotify`) unless the caller says
  otherwise; Android and Windows mark every control envelope `suppress`. A
  secret response notifies; the receiver's notification reads `notif_secret`.
- **A burst knocks once.** A chat's notification sounds at most once every 3
  seconds; the rest of a burst still updates it, silently. The iPhone's
  notification service extension plays the push's sound only when the push asked for a
  sound (the broker's quiet push for the newest message of a burst does not) and
  the chat has not knocked in the last 3 seconds. It keeps each chat's last knock
  in its own defaults. Android applies the same rule through `setOnlyAlertOnce`,
  and Windows plays its sound at most once per sender in that time. The Mac has
  no extension, so its sound follows the broker's window: at most one loud push
  per sender every 3 seconds.
- **Who knocks how.** A message knocks with its sender's sound
  (docs/protocol.md "Notification sounds"): Family for a member of the server,
  Friends for an outer account, a bot's own sound (or Rise) for a bot; in We and
  in a group, the author's. Every client ships the whole catalog
  (`docs/notification-sounds.json`).
  - **iPhone**: the extension plays the sound the push names (`aps.sound`,
    `tao-<id>.caf`) when it is one of the catalog's, else `tao-family.caf`.
  - **Mac**: the push's sound, as the system plays it; the app ships the files.
  - **Android**: a sound belongs to a notification channel, so there is a channel
    per sound, made the first time a message needs it: `messages_<id>`
    (`messages_family`, `messages_rise`, …), in the channel group "People"
    (Family, Friends) or "Bots" (each named after its sound). The person may
    change any of them in the system settings. A chat's notification goes to the
    channel of its contact's `notification_sound` from the roster, or of the
    push's `notification_sound` when the sender is not in it yet; without either,
    `rise` for a bot and `family` for anybody else. In We and groups the channel
    is the newest message's author's. The old `messages_muyu` channel is deleted.
  - **Windows** plays `Assets\Sounds\tao_<id>.wav` itself: the sender's `notification_sound`, else
    `rise` for a bot and `family` for anybody else.
- **Nothing goes unannounced.** The broker holds the newest message of a push
  window and pushes it when the window ends, so no client needs a catch-up
  check for messages held back.

### Notification text comes from the device

Since schema 27 a push carries no text (docs/protocol.md "What a push carries"),
and no client or bot sends `push_preview` any more. The receiving device decrypts
the message and writes the notification by this table — what senders used to put
in `push_preview` (`notificationPreview` on Apple, `TaoWire.pushPreview` on
Android), moved to the receiver:

| Decrypted payload | Title | Body |
|---|---|---|
| `tao-silence-message` with text | the sender's name on this device; in We the title is "We" and the author the subtitle | the text, Markdown stripped, whitespace collapsed, at most 180 characters (177 + "...") |
| `tao-silence-message` without text | as above | a contact card `notif_contact`; a location `notif_location` (or the place's title, at most 180), a live one `notif_live_location`; else by the first attachment `notif_photo`, `notif_voice`, `notif_video` or `notif_file` |
| a secret response | as above | `notif_secret`, never the secret |
| the call line of a missed call | as above | `notif_missed_call` |
| legacy UTF-8 text | as above | the text, as for a message |
| anything else, or any step failing | the sender's name if this device knows it, else `push.title` | `push.new_message` |

A notification never shows text whose envelope failed the signature check
("Message authenticity"), whatever that check's policy: it falls back to the last row.

**iOS — the notification service extension** does this for a `kind: message` push
(a push without `kind` counts as one), within its time and its ~24 MB of memory:

1. Read the push context and the account keys from the shared Keychain group, and
   the notification directory from the App Group, unsealed with the store key
   ("Local store encryption"). Anything missing → the last row.
2. Fetch the envelope: `GET /v1/history/{device_id}/around/{message_id}?limit=1`,
   signed with the account keys, 10-second timeout, at most 4 MiB of body read (a
   legacy inline attachment can be larger) → else the last row.
3. Check it: its `message_id` is the push's; the signer (`delegated_by`, else
   `sender_account_id`) has a signing key pinned in the directory, else one from
   `GET /v1/accounts/{id}` that hashes to the id; the signature verifies → else the
   last row.
4. Decrypt with the account's encryption key and fill title and body by the table. An
   inline image of at most 2 MiB becomes the notification's picture; a lazy file is
   never fetched. `image_url` (the sender's `push_image_url`) is fetched only when the
   directory says the sender is a bot contact (`bot`) and that link previews are on
   (`link_previews`, which the app writes there with the directory, since the extension
   cannot read the app's settings; absent reads as off), and only through the preview
   fetcher's guarded path (https, the address checked at every hop, no cookies, at most
   5 MiB, an `image/*` answer), shrunk to a 600 px JPEG before it is attached.
5. Make the communication notification as today, with the name from the directory and
   the avatar from `sender_avatar_url`.

The extension compiles `TaoCore.swift`'s decryption, verification and preview code
(the same files, not a copy): the three wire types `TaoCore.swift` named from other files
(`TaoCallPayload`, `TaoFileVaultConfiguration`, `TaoAvatarVideoReference`) moved into it,
so the file builds alone with `TaoLocalStore.swift`, and the table is
`TaoNotificationText`. It also compiles `TaoLinkPreview.swift`, for the guarded fetch of a
bot's push picture. The extension reads the directory from the App Group
`TAO_APP_GROUP` (`Client/TaoS/Config/TaoS.xcconfig`), which it shares with the app and the Share
extension. Registering it on the App IDs takes one archive signed with the team's Apple ID in Xcode;
an archive signed with an API key cannot.
The words it writes are in its own string catalog
(`TaoSiOSNotificationService/Localizable.xcstrings`). It acknowledges nothing — the app still receives the
message from its inbox — and writes nothing but its knock record. The app keeps the
push context and the directory current whenever the server, the device, a contact's
name or key, or We's members change.

**Android.** The FCM data message carries no `preview`. `TaoPushService` syncs as
today (10 seconds) and the notifier writes the notification from the stored message by
the table; when the sync fails it shows the sender's local name (or `push.title`) and
`push.new_message`. It is a conversation (`MessagingStyle`): each message has its author's
name and picture as this device has them, the chat's own face is the large icon, and We and
groups are titled by the chat; pictures are never fetched for it, and a sender this device
does not know gets none. The lock screen's version (`publicVersion`) has no name, picture or
text. From Android 11 the system shows the face of a folded notification only for a chat with
a long-lived shortcut, so one is published with the notification and taken back as soon as
the system holds it: the launcher, which anyone can open past the app lock, never keeps a
chat's name. Opening the chat, a wipe or a change of account removes the system's copy.

**macOS** has no notification extension: a message push shows `push.title` and
`push.new_message`, whether TaoS runs or not. The running app decides only whether the
banner shows (not for the chat on screen, a blocked sender or a muted chat); the notifications
it writes itself are those of `security` system messages. **Windows** has no pushes.

**Hide message text in notifications** (`notifications_hide_text`, off until turned on;
iOS and Android, Settings › Notifications, footer `notifications_hide_text_footer`). With it
on, a message notification keeps its title (the sender, We, the group) and its body is
always `push.new_message`: the iPhone's extension fetches and decrypts nothing and attaches
no picture, reading the switch from the App Group's defaults (`TaoHideNotificationText`);
Android writes "New message" for every message, keeping its author's name and picture
(`hideNotificationText` in `SharedPreferences("tao-ui")`). The Mac and Windows show
no message text in notifications at all (a Windows toast's body is always "New message" or the
group's line), so they have no switch. Every iPhone message notification also
carries one of the three categories below, whose `hiddenPreviewsBodyPlaceholder` is
`push.new_message`: what the system shows when its own "Show Previews" hides the body.

### Muted chats

A person mutes one chat for an hour, until morning or forever, and none of the account's devices announces its
messages. The mute lives on the server (docs/protocol.md "Muted chats"), so it holds on every device, and the server
admin can set and end it too. The menu item, the row in Contact Info and the bell show only while
`GET /v1/server-info` lists `chat-mute`; without it nothing is muted and nothing is asked, and a list kept from an
earlier broker is not applied.

**State.** One list per account, kept sealed on the device (Apple: `chat-mutes.tsl`, purpose `chat-mutes`):
`{chat_id -> {until_ms?, forever, set_by}}` and the revision it was read at.

- **Read**: `GET /v1/mutes` once in a run, and whenever the inbox's `mutes_revision` (absent is 0) or the live frame
  `{"type": "mutes", "revision": n}` names another revision than the applied one. The answer replaces the whole list. It is
  read before the messages of the same poll are taken, so that a chat muted on another device is silent already. A failed
  read keeps the old list and is tried again with the next poll. The Apple clients have no live socket: they poll.
- **In force** is a pure function: `forever || until_ms > now + clock_offset`, with the offset requests are signed with. It is
  asked at the moment of use. One timer for the nearest end takes the bell away.
- **Change**: `PUT` or `DELETE /v1/chats/{chat_id}/mute`, shown at once and taken back with `mute_failed` when the
  request fails. Changes go one after another. The answer's `revision` and `mute` are stored; when the revision is more than one
  above the applied one, the list is read again. A mute is a setting, not a message: it does not go through the outbox, and
  without a network it fails visibly.
- Sign-out, a wipe and a deleted account drop the list with the account's state. Clear local data drops it too, and the
  next poll reads it again.

**The end of a mute**, computed on the device on the server's clock:

| Choice | `until_ms` |
|---|---|
| `mute_hour` | now + 3 600 000 |
| `mute_morning` | the next 08:00 of the device's own calendar and time zone: today's before 08:00, else tomorrow's. By calendar parts (Apple: `Calendar.nextDate(after:matching:matchingPolicy: .nextTime)`), never by adding hours |
| `mute_forever` | `{"forever": true}` |

A phone that changes its time zone keeps the instant chosen; the words shown for it are formatted on the spot.

**What a muted chat does on a device.**

- No banner, sound, vibration, lock-screen entry, Dock bounce or taskbar flash for its messages, from any source. The client asks
  its own list as well as relying on the broker: a push may have left just before the mute. A voice message that
  the Mac plays as it arrives is not played.
- The unread counters count as ever; the row's badge is grey. What arrives while the chat is open is read as ever.
- Notifications already in the system's list stay. When the mute ends nothing is announced for what came meanwhile.
- **Never silenced**: calls and their ringing, system messages, a wipe, and We or a group because a member's direct chat is
  muted. The line "Missed call" in a muted chat is silent; the ring was not.
- Saved Messages, the Server feed, technical accounts (the Server Admin app) and an unknown sender's request cannot be muted.

**iOS**: for a muted chat the broker sends no push. The app writes the mutes in force into the notification directory
(`mutes`: chat id → the mute); the extension delivers a message of such a chat as empty content, as for a blocked sender,
and by each mute's own end. The app's own `willPresent` asks the list too. **macOS**: the same list in `willPresent`.

### Reply and Mark as Read in a notification

A message's notification offers **Reply** (a text field) and **Mark as Read**. Not on calls, system messages, contact
requests or a secret. In a chat this account cannot write to (We as an outer account, an archived group, a blocked or
frozen contact, a contact whose keys wait for a decision) only Mark as Read. A notification the device could not decrypt
has both: the chat is known even when the text is not.

- **Reply** sends an ordinary text message to the notification's chat through the ordinary send path and outbox, with the
  same checks. It is never a thread reply and never a quote. A blank text does nothing. Sending also marks the chat read.
- **Mark as Read** reports the read position up to the message the notification shows. A process started for this asks
  the inbox first.
- **A secret is neither answered nor marked read here**, and nothing of it is shown. The server cannot tell one and puts the
  buttons on its push too, so the client checks when the action is handled: a message that is not in the chat may be a secret, which
  never becomes one, unless the iPhone's extension has decrypted it. Then Reply leaves its text as the chat's draft with
  `reply_not_sent`, and Mark as Read puts the notification back as it was.
- Both then remove the chat's notifications on this device; the other devices follow through the read state.
- Both work in the background, without bringing the app forward.
- **A reply that cannot be sent** leaves the text as a pending or failed row, or as the chat's draft, never nowhere. The
  local notification `reply_not_sent` comes at once when the outbox refuses the message for good, and after 20 seconds when it is
  still pending. The Apple clients hand it to the system with a 20-second trigger before the send and take it back after, so
  it comes even when the process is stopped meanwhile.
- A frozen, erased or departed account does nothing on either action.

**The app lock.** An action is TaoS acting for the person, so it asks the lock. On a locked phone the system asks for the
device's own authentication first (iOS: `authenticationRequired` on both actions). TaoS's lock ("App lock") is judged when the
action is handled, by the rule of a cold start:

| State | Reply, Mark as Read |
|---|---|
| No app lock here (Mac, Windows; a phone without a passcode; an exempt phone without "Lock TaoS anyway") | done at once |
| The last unlock is within the interval | done at once |
| TaoS is on screen and unlocked | done at once |
| Otherwise the lock is due | nothing is sent, nothing is marked read |

When the lock is due, **Reply** puts the text into the chat's draft (after an existing draft, on a new line) and posts the local
notification `unlock_to_reply` in the chat's thread; its tap opens the lock view and then the chat. The unlock itself sends nothing.
**Mark as Read** puts the notification back as it was, without a sound. The device's own authentication for an action is not an
unlock of TaoS and does not start the interval.

**Apple.** Three categories, registered at launch: `taos.message` (`taos.reply`, `taos.read`), `taos.message.readonly`
(`taos.read`) and `taos.message.plain` (no actions: an unknown sender or a secret). The iPhone's extension picks one by the
directory (`read_only_chats`), and says in `taos_opened` whether it read the message, over whatever the push claims. The chat is `chat_id` of the push, else `sender_account_id`. The way from the
delegate to the model is set when the app is created, because an action may start it in the background without a
scene. The Mac has no extension, so the actions show there only on a push that names the category itself
(`aps.category`); the Mac app handles them either way.

### Muting a chat (Android)

One chat muted for an hour, until morning or for good, on every device of the account (docs/protocol.md "Muted
chats"). The menu items, the Notifications row and the bell show only while `GET /v1/server-info` lists `chat-mute`;
without it nothing is muted, nothing is asked, and a list kept from before is not applied.

- **State**: one list per account, sealed with the rest of its state (Android: the table `mutes`, `tao.db` version 27), and
  the revision it was read at. `GET /v1/mutes` is read once after the start and whenever `mutes_revision` of the inbox, or
  the live frame `mutes`, differs from the applied revision, and replaces the list. It is read **before** the messages that
  came with that revision are announced, or the first one after a mute set elsewhere would knock. A failed read keeps the old
  list and is tried again with the next poll.
- **In force** is asked at the moment of use: `forever || until_ms > now + clock offset`, the offset requests are signed with.
  One timer for the nearest end takes the bell away.
- **A change** shows at once and is taken back with `mute_failed` when the request fails: it is a setting, never queued in the
  outbox. The answer's `revision` and `mute` are kept; a revision more than one above the applied one reads the list again.
- **The end**: an hour is now + 3 600 000 ms; until morning is the next 08:00 of the device's calendar and zone, today's before
  08:00, built from calendar parts and never by adding hours; forever has no end. "Now" is the server's.
- **What it silences**: every notification of the chat's messages, from a push, the live socket, a poll or a background sync.
  The client's notifier asks the list itself. Unread counts and the app's badge go on as ever. What is already in the system's
  list stays. When a mute ends nothing is announced of what came meanwhile.
- **Never silenced**: calls, system messages, a wipe; and We or a group because one member's direct chat is muted. A message
  request is no chat of the list and cannot be muted.
- **Android** registers its token with `"accepts": ["muted", "call"]` when the broker lists `push-tags`: a push with `muted: "true"`
  is a wake-up to sync and shows nothing, even when the sync fails; one of kind `call` rings ("Calls on Android").
- The system messages `chat.muted` and `chat.unmuted` name the chat as this device does, else by `params.name`, else by the first
  six characters of `chat_id`; a tap opens it.

### Acting on a notification (Android)

A message's notification has **Reply** and **Mark as Read** (Android: while the broker lists `chat-mute`; calls, system messages,
contact requests and secrets have neither). In a chat this account cannot write to now — We from outside, an archived group, a blocked or
frozen contact, a contact whose new keys wait for a decision — only Mark as Read.

- **Reply** is an ordinary text message of the chat through the ordinary send path and outbox, never a quote or a thread reply; blank text
  does nothing. It marks the chat read. **Mark as Read** reports up to the newest message held here, but no further than the
  one the notification shows when it shows one; a process started for it asks the inbox first.
- **Once, whatever dies.** Android's receiver gives the action its id — the reply's `client_message_id` — and keeps it as a sealed file
  (`files/notification-actions`) before anything else, then hands over to a WorkManager job (expedited from Android 12; an ordinary job
  before, where expedited work needs a foreground service). The file goes once the message is in the chat's database. Doing an action again
  finds its id there and adds nothing. The receiver ends the system's spinner by posting the notification again **between** keeping
  the action and handing it over: the job may be done at once, and what it took away must not come back. Actions left by a killed process are
  taken up at the next start. A read the broker could not be told
  is kept and tried again for a day.
- **A reply that is not sent** — refused for good, or still waiting after 20 seconds — posts `reply_not_sent` in the chat; a waiting one stays in
  the outbox and goes with the next network. One the chat takes no more joins its draft.
- **The system's lock**: both actions ask for the device's own authentication (Android 12+
  `setAuthenticationRequired`); on Android 9–11 the receiver treats a locked phone as a due lock.
- **TaoS's lock**, judged when the action arrives, by the rule a cold start uses:

| State | Reply, Mark as Read |
|---|---|
| No app lock here (Mac, Windows, no passcode, exempted by the admin without "Lock TaoS anyway") | done |
| The last unlock is within the interval | done |
| TaoS is on screen and unlocked | done |
| The lock is due | Reply: the text joins the chat's draft on a new line, `unlock_to_reply` is posted, nothing is sent — nor by the unlock itself. Mark as Read: the notification is put back without a sound |

The device's authentication for an action is no unlock of TaoS and does not start the interval. A frozen or erased account, or one that has left,
does nothing on either.

## Threads

Threads are flat ([protocol](protocol.md)). A reply names its root by the id
reactions and edits target: the root's `client_message_id`, or its transport
`message_id` when it has none. The Apple clients send and match exactly that id;
the Android client sends it too and also accepts the root's transport id, as the
Windows client does, so a reply from a sender that uses the transport id still
lands in its thread. A reply whose root is not in the local history stays out of
the timeline and lists no thread.

The chat header lists the chat's latest threads (client-ui.md §4.7.2): at most 8
roots with replies, ordered by the newest reply's place in the chat's causal
order.

## Replies

A reply quotes the message it answers (docs/protocol.md, `reply_to`). It is the
everyday way to answer a particular message; a thread stays for a side conversation.

- **Which comes first.** A chat has a *default reply*, set by the person in Settings, with the other
  chat settings: **Quick reply** (kept on the device, like the theme):
  - **Auto** (the default): **Reply** (a quote) in a direct chat with a person, in Saved
    Messages, in We and in a group; **Reply in Thread** in a direct chat with a bot (its
    contact `kind` is `bot`);
  - **In a thread**: **Reply in Thread** in every chat;
  - **In the chat**: **Reply** (a quote) in every chat, bots included.

  Reply in Thread needs a root that can start one; on a message that cannot (a reply in
  a thread, an id-less message) the default is Reply. The swipe (iOS and Android),
  the Mac's double-click and hover-bar button and the first of the two reply items in
  the message menu do the default; the menu always offers the other one too, so a person can still
  start a thread by hand and a bot can still be quoted. Inside a thread there are no
  nested threads, so there the swipe and the menu only quote.
- **Writing.** Reply puts a reply bar above the composer — the quoted author's name and
  the quote's first line, with ✕ — and focuses the field; the next message sent from
  that composer carries `reply_to` (and the thread's `thread_root_id` in a thread).
  ✕, Esc, starting an edit or replying to another message replaces or cancels it.
  The reply target is per chat and per composer, kept with the draft (a voice note or
  attachments sent from that composer carry it too).
- **The snapshot.** The sender fills `author_account_id`, and `text` and `media` from
  the quoted message as this device holds it: its text by the rules of "Notification
  text comes from the device" (Markdown stripped, whitespace collapsed), cut to 200
  characters, and the kind of its first attachment, `location` or `contact`.
- **Showing.** A reply's bubble starts with the quote: a bar in the author's colour,
  the author's name, and one line — the quoted message's current text when this
  device holds it, else the snapshot's `text`, else the word for its `media` (Photo,
  Video, Voice message, File, Location, Contact, the notification words), else
  "Message".
- **Whose words**. The snapshot is the replier's say-so, so it
  never decides who is quoted when this device can tell:
  - the quoted message is **held** in the chat: the name is its real author's (the
    roster name, "You" for the person's own), and the line its real text, whatever
    `author_account_id` and `text` claim;
  - it is **not held**: the header reads `reply_not_in_chat` ("Not found in this chat"),
    after the snapshot author's name only when that author is the chat's peer or a
    current member of the We or group — never "You", and never anybody else. The line
    is the snapshot's. A quoted message this device
  knows was deleted reads "Deleted message", whatever the snapshot says. Tapping the
  quote scrolls to the quoted message and highlights it for a moment (opening its
  thread when it is a reply there); one not in the local history shows "The message
  is not in this chat's history." A `reply_to` naming another chat, or a thread the
  reply is not in, is ignored: the message shows as a plain one.
- **Groups.** A reply that quotes a message the group's bot wrote is addressed to the
  bot: the client adds the bot's id to the `@`-chosen ones it passes to
  `group_addressed_to` (docs/group-chats.md §5.4), so the bot answers it as if asked.
- **Not affected.** Notifications, unread counts and previews treat a reply as any
  message. Forwarding drops `reply_to`; an edit keeps it; deleting a reply deletes
  only the reply, and deleting the quoted message leaves its replies, their quotes
  reading "Deleted message".

## Deleting Messages

Deletion is for both sides, always (docs/protocol.md "Deleting Messages"); offered
only when the broker lists `message-delete`.

- **Who.** In a direct chat any message, the person's or the other side's; in Saved
  Messages anything; in We only the person's own messages.
- **Deleting.** After the confirmation the client removes the messages from its
  store and screen at once, then queues in its outbox: the `tao-silence-delete`
  tombstone (to the peer plus the self-sync copy; in We a copy per member; in Saved
  Messages the self-sync copy only), and `POST /v1/messages/delete` with the targets'
  `client_message_id`s, the transport ids of targets that have none, and the file ids
  of their encrypted attachments. Both retry until the broker accepts them.
- **Receiving.** A tombstone, live or from history, removes its targets from its chat
  only (the sender's chat, or `sync_recipient_account_id` on a self-sync copy); in We
  only targets whose author sent it. The client keeps a per-chat set of deleted ids
  and drops any later copy of those messages, any reaction, edit or stream chunk for
  them, and any reply to a deleted root. Deleting a thread root deletes the whole
  thread — the root and every reply, whoever wrote it (in We too, when the root's
  author deletes it); the deleting client lists the replies it knows, and every device
  removes the replies it has.
- **Deletion keys.** Every message envelope the client sends carries the unsigned
  `client_message_id` (a thread reply also its `thread_root_id`; every reaction, edit
  and stream envelope the `target_client_message_id`) beside the encrypted payload,
  so the broker can find all copies and a root's whole thread.

## Contact Cards

A contact card (docs/protocol.md "Contact Cards") is sent from a contact's Contact
Info (**Share Contact…** → the chat to send it to, We and Saved Messages included)
with the contact's account id, public keys, display name and kind. A card that
arrives shows **Message** when the account is in the roster, **Add** when it is not,
nothing for one's own account. **Add** first compares the card's keys with
`GET /v1/accounts/{id}` and adds nothing on a mismatch; then it adds the contact the
same way adding by account id does (roster upsert with the card's kind, subscription
request).

## Live locations

A live location (docs/protocol.md "Live locations") is started on a phone and shown
everywhere.

**Starting (iPhone and Android).** The location sheet of a direct chat with a person or a
bot has **Share Live Location** beside **Send**; it asks for the period — 15 minutes,
1 hour, 8 hours or 24 hours — and sends the start with the current fix. Saved Messages,
We and a thread show no such button. The share then runs in the background:

- **iPhone** (When In Use is enough, `UIBackgroundModes: location`): a
  `CLBackgroundActivitySession` made when the share starts, kept while any share runs,
  and `CLLocationUpdate.liveUpdates()`; the system shows its location indicator. The
  running shares are kept on disk and picked up again when the app starts; a share
  whose session cannot be resumed (the app was ended and restarted later in the
  background) is stopped.
- **Android** (fine or coarse location, no background location): a foreground service
  of type `location` started by the tap, with a notification "Sharing your location
  with {name} until {time}" and **Stop**; the platform `LocationManager`, no Play
  Services. The shares are kept in the app's settings; when the process comes back
  without its service (a restart, a reboot) the shares it held are stopped.

One update goes per share when the device moved at least max(25 m, accuracy) and 15 s have
passed since the last one, at least one every 5 minutes, and one with
`stationary: true` when the system says the device stopped. The share ends by itself at
its end time with a `stopped`; **Stop** (the card, the chat bar, Android's notification)
ends it at once. A self-synced `stopped` from another device of the account ends it
too. An update that fails to send is not queued or retried: the next one carries a newer
point. The start and the `stopped` go through the outbox like any message, so a stop made
offline still arrives.

**Showing (all four clients).** The location card of a live message: the map at its
latest point, a **Live** mark, "Until {time}" and "Updated {relative time}"; the card
follows the updates while it is on screen. A share whose last point is older than 15
minutes and not stationary shows its mark greyed. After the end time or a `stopped`:
the last point and "Live location ended". The author's own running share shows
**Stop Sharing** on the card on every device of the account (the Mac and Windows
included), and the phone that shares shows a bar over the chat — "Sharing your
location · until {time}" with **Stop**. The latest point, the last `seq` and the
stopped state are kept with the message in the local store, sealed like the rest of the
location; `tao-silence-location` envelopes themselves are not kept as messages.

A live message is forwarded as an ordinary location at its latest point. It cannot be
edited; deleting it deletes its updates on the broker too, and ends the share when it is
one's own running share.

## Link previews

A link preview (docs/protocol.md "Link Previews") is made by the device that shows the
message, from the link in its text. macOS, iOS and Android make them and play YouTube
in the app. **Windows has neither for now**: it shows
links as before, opens YouTube links outside, and skips `tao-silence-settings` as an unknown
kind — it keeps no account settings.

**Where and when.** Only in direct chats (people and bots) and Saved Messages, for the
real message and its own outgoing ones alike; never in groups or We. Only when:

- the account's `link_previews` is on ([Account settings](#account-settings)) and this
  device has read the account's history once since the account arrived on it;
- the message has no `"link_preview": false`;
- its bubble is on screen. Never on receipt, in the background, in the Notification
  Service Extension, in the FCM handler or while history loads. At most 3 fetches at a
  time; a bubble that leaves the screen cancels its fetch unless the picture is already
  coming.

**Which link.** The first link of the text, outside fenced code and inline code, that
qualifies; links before it that do not are passed over. A link is a markdown link's
target `[text](url)` (never a markdown image `![alt](url)`) or a bare `https://…` run up
to whitespace or `<>"`, without trailing `.,:;!?'"` and without a trailing `)` that has
no `(` in the link. It qualifies when it is at most 2048 characters, `https://`, without
user info, on the default port, and its host is a name of at least two labels (a
trailing dot dropped) that is not an IP literal, `localhost`, or a name ending in
`.local`, `.internal`, `.lan` or `.home.arpa`. Vectors: `link_preview.json`
`candidates`.

**The fetcher** (Swift for both Apple apps, Kotlin for Android; never the platform's
LinkPresentation or a WebView, which may run scripts):

- An ephemeral session: no cookies, no HTTP cache, no `Referer`, credentials never sent;
  `Accept: text/html,application/xhtml+xml`, `Accept-Language` the app's language, and the
  `User-Agent` `Mozilla/5.0 (compatible; TaoS-LinkPreview)` on every client.
- **Public addresses only.** The device resolves the name itself and refuses the link
  when any address is not public: `0.0.0.0/8`, `10/8`, `100.64/10`, `127/8`,
  `169.254/16`, `172.16/12`, `192.0.0/24`, `192.168/16`, `198.18/15`, `224/3`;
  `::/128`, `::1/128`, `fc00::/7`, `fe80::/10`, `fec0::/10`, `ff00::/8`; and for
  IPv4-mapped (`::ffff:0:0/96`), IPv4-compatible (`::/96`), NAT64 (`64:ff9b::/96`) and
  6to4 (`2002::/16`) addresses, the IPv4 address inside them by the IPv4 rules. It connects to an address it checked
  (with the name in `Host` and SNI), never resolves again in between, and checks every
  redirect the same way: at most 5, each `https://`. Vectors: `addresses`. **Apple today:**
  `URLSession` cannot be told which address to connect to, so the apps resolve and check the
  name (and each redirect's) just before the request and then let `URLSession` resolve it
  again: a name whose DNS answer changes in between (DNS rebinding) is not caught yet.
  **Android** speaks HTTP/1.1 itself over a TLS socket opened to the checked address (the
  system's trust store and host name check), so the name is resolved once per connection; it
  uses no proxy, so where only a proxy leads out there are no previews.
- Limits: 8 s for the page altogether; at most 512 KiB of HTML, read up to `</head>`
  (or the limit); the `charset` of `Content-Type` or `<meta charset>`, UTF-8 otherwise.
  A response that is not HTML gives a card with the domain only.
- **Parsing** takes, first found: `og:title`, `twitter:title`, `<title>`; `og:description`,
  `twitter:description`, `<meta name="description">`; `og:site_name`; `og:image`
  (`og:image:secure_url` first), `twitter:image`; a `<meta>` matches by `property` or
  `name`, case-insensitively, attributes in any order and quoting; only what comes before
  `</head>` counts, and an empty `content` is no value. The entities `&amp;` `&lt;` `&gt;`
  `&quot;` `&apos;` `&#39;` `&nbsp;` and every numeric one are decoded (others stay as
  written), whitespace runs fold to one space, ends trimmed; then the title is cut to 200
  code points, the description to 300, the site name to 100 — a longer value keeps its
  first N − 1 code points, right-trimmed, and `…`. The image URL is resolved against the
  page's final URL and dropped unless it is `https://`. Vectors: `html`.
- **Consent walls.** When a redirect lands on `consent.youtube.com`,
  `consent.google.com` or another host on the list in `link_preview.json`
  `consent_hosts`, the card shows the domain only.
- **The picture**: `https://`, the same address rules, at most 5 MB, `Content-Type`
  `image/*`, at most 8000 px on a side; decoded straight to at most 600 px
  (`CGImageSourceCreateThumbnailAtIndex`, `BitmapFactory` `inSampleSize`) and kept as a
  JPEG. It is fetched only after the page.

**YouTube.** A link whose host is `youtube.com`, `www.`/`m.`/`music.youtube.com`,
`youtu.be` or `youtube-nocookie.com`, in the forms `/watch?v=ID`, `youtu.be/ID`,
`/shorts/ID`, `/live/ID`, `/embed/ID` with an 11-character id of `[A-Za-z0-9_-]`, is a
video; `t=` or `start=` (`90`, `90s`, `1m30s`, `1h2m3s`) is where it starts, `list=` is
ignored; `http://` counts as well for the player, never for a card. A time that does not
parse is no start, and so is one past a day (86400 s) or too large to count
(`t=9999999999999999h`): the sum is checked for overflow, never trusted. Vectors: `youtube`. Its card does not fetch the page: it asks
`https://www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=<ID>`
for the title and author and fetches `https://i.ytimg.com/vi/<ID>/mqdefault.jpg`,
under the fetcher's rules. 401 or 404 from oEmbed: "Video unavailable" without a
picture.

**The player.** A tap on a YouTube card, and on a YouTube link anywhere (groups and We
included), opens the app's player while the account's `youtube_in_app` is on; otherwise
the link opens outside (the YouTube app or the browser). The player is YouTube's own
embedded player in the system web view, nothing else:

- a local page with the IFrame API on `https://www.youtube-nocookie.com/embed/<ID>`,
  `playsinline=1`, `autoplay=1`, `start`, `origin=https://<app id>`; loaded with the base
  URL `https://<app id>` so that YouTube gets a `Referer` naming the app — without it
  the player fails with error 153. The app id is the app's bundle id, lowercased:
  `<bundle id>` on macOS and iOS, `team.oranges.tao` on
  Android;
- non-persistent storage (`WKWebsiteDataStore.nonPersistent()`; Android a separate
  `androidx.webkit` profile; a web view too old for profiles shares its cookies with the
  Mini Apps, so there is no player there and a video opens outside):
  no YouTube account, nothing kept between plays;
- media plays without a further gesture and inline; picture in picture where the platform
  has it; navigation stays on YouTube's and Google's hosts the player needs, anything else
  opens outside;
- nothing is drawn over the player; it is at least 200 × 200 pt;
- errors 100, 101, 150 and 153 show "This video can't be played in TaoS." and **Open in
  YouTube**;
- one player at a time (voice messages do not stop it yet).

**The cache.** A preview is kept under the SHA-256 of its URL, sealed with the store key
(purpose `link-preview/<hex>`, [Local store encryption](#local-store-encryption)): the
fields, the picture, when it was fetched. Fresh for 7 days, then fetched again when shown;
a failure is kept for 1 hour; at most 50 MB, the least recently used goes first.
**Clear Local History** empties it, and so does `link_previews` turning off. Android keeps it
in `cacheDir/link-previews`.

**What is shown.** The card's domain line is always the link's host (without `www.`),
never `og:site_name`. A fetch that fails, or finds neither a title nor a picture, shows no
card (a consent wall shows the domain only). An edit that removes the link removes the
card. Notifications and chat list rows never change.

**Sending.** In a direct chat or Saved Messages, while `link_previews` is on, the composer
shows the preview of the text's first link above the field, made by the same fetcher half
a second after the link appears; its ✕ sends this message with `"link_preview": false` (in
memory with the open draft, not across a restart). A new first link brings the preview back.
Android's forward copies the flag; the Apple apps' does not yet.

## Inline images

A markdown image in a message, `![alt](source)` (docs/client-ui.md §4.9 "Inline markdown
images"), is the sender's address, so drawing the message must not make the device reach
out to it: that would tell the sender the message was read and from which IP, and could
reach into the local network. So, on every client and in every chat:

- **`data:…;base64`** pictures decode in process and show at once, as before.
- **`http(s)://`** pictures are **never fetched when the bubble is drawn**. In their place
  stands a chip "Show image · <host>" (the address's host; Apple `Show image · %@`, Android
  and Windows `image_show_remote`, with `ru` and `uk`).
- **A tap on the chip**, while the account's `link_previews` is on
  ([Account settings](#account-settings)), fetches the picture through the link-preview
  fetcher (`TaoLinkPreviewFetcher.image`; Android `TaoLinkFetcher.tappedImage`) under all of its rules — `https` only, to a host
  that qualifies as a preview link and resolves only to public addresses, every redirect
  and the connected address checked, the ephemeral cookieless session, at most 5 MiB, an
  `image/*` answer — and shows it re-encoded (at most 1600 px; JPEG, PNG when it has
  transparency), kept in memory for the rest of the run; anything refused shows "Image
  unavailable". With `link_previews` off the device fetches nothing itself: the tap opens
  the address in the browser. Demo
  mode and the test host never fetch.
- **Reference-style images** (`![alt][ref]` with `[ref]: https://…`), which the image
  parser leaves to Textual on Apple, get a loader that decodes `data:` and refuses every
  other address, on every launch: a remote one does not show.
- The message menu's Copy Image / Save / Share act only on a picture that has loaded, so a
  remote one is offered only after its tap.

## Account settings

The account's settings (docs/protocol.md "Account Settings") are `link_previews` and
`youtube_in_app`, both on by default, and one `self_sync_delegate:<account id>` per bot the
account ever granted delegated self-sync ("Delegated Self-Sync"; boolean, off by default — a
non-boolean value is malformed and skipped). Every device keeps the merged entries (sealed with
the rest of its state) and the account's unknown entries, applies every
`tao-silence-settings` from its account, live or from history, by the protocol's merge,
and sends all entries when a person changes one in Settings; one that did not go is sent
again after the next inbox sync (kept across restarts). Until
this device has read the account's history once since the account arrived on it (a new
install, a transfer, an import) it makes no link previews, whatever the entry says.
`tao-silence-settings` is never shown, counted, notified or kept as a message.

## Contact Discovery Rules

History is passive replay. It must not discover contacts.

Inbox/live delivery can discover contacts because it represents new traffic.
When a client receives a non-history envelope from an unknown account, it may
fetch that account's public profile, add it locally, and write it to the server
roster. This keeps both devices aligned after real new communication without
undoing an intentional roster deletion.

## Contact Requests

Someone who adds you sends `POST /v1/subscriptions/request`, and until you answer,
no message goes either way — not even the first one, so a request is the only
sign of it. Every client lists the requests and lets the person answer them.

**One scan is enough.** The exception is somebody who scanned *your* Baukode (your
contact bundle): the client sends the request with the bundle's code
(`bundle_code`), the broker accepts it at once because you issued that code, and
the scanning client sends its IAM straight away — so your client discovers the
new contact with their name and picture the way it discovers any new sender
(docs/client.md "Contact Discovery Rules"), the chat appears on both sides and
either of you can write first. Nobody has to scan back or tap Accept. For the
other people a bundle lists (a family bundle), the requests wait for their answer
as before. Importing a bundle therefore does: the local contact, `PUT
/v1/roster/{id}` without a `kind`, `POST /v1/subscriptions/request` with the
`bundle_code`, and — when the answer is `accepted` — the IAM.

- **Listing.** `GET /v1/subscriptions/pending` names the accounts that asked; the
  client looks each one up with `GET /v1/accounts/{account_id}` for its name and
  avatar (an account it cannot look up is left out until the next refresh). A
  request from an account that is already a contact is not shown: the person chose
  that contact already, so the client accepts it silently (below).
- **When.** After the roster sync at startup, whenever the app comes back to the
  foreground, on a manual refresh (pull to refresh), when the live connection is
  re-established, and every 5 minutes while the app is in the foreground. The list
  lives in memory only, not in the snapshot. A failed refresh keeps the last list
  and reports nothing.
- **Accept** adds that person exactly as a one-person contact link would:
  `POST /v1/subscriptions/request` for the account first (it answers the pending
  request, so the subscription is accepted at once), then `PUT /v1/roster/{id}`
  without a `kind` and a roster pull for the stored one, then the local contact.
  The request leaves the list and the chat opens. When the subscription request
  fails, the request stays in the list and the error is reported.
- **Decline** is `POST /v1/subscriptions/revoke` with `other_account_id`; the
  request leaves the list on every device of the account. It is not a block: if
  that person asks again, the request comes back.

The link field of Add Contact also takes a bare account id (40–64 letters and
digits), which adds that one person the same way. It is what a person copies from
another person's settings, and it failed as an unknown contact link before.

**Links ask first**. Pasting a link into Add Contact or scanning one there
is the person's own act and imports at once. A contact link that arrives any other
way — `taos://contact-bundle/<code>` opened from outside the app, or tapped in a
message — needs an account (none yet: Apple says "Set up your TaoS identity before
adding contacts.", Android leaves the link alone) and adds nobody by itself: the client fetches the
bundle, leaves out its own account, and asks **"Add Contacts?"** — "This link adds:
Olga (AbCdEf...uVwXyZ), …", each name with its short id, since the names are the
link author's word — with **Add** and **Cancel**. Add imports exactly the people
shown, from the bundle already fetched; Cancel, or dismissing the question, writes
nothing. A bundle that holds only the own account says "No new contacts in this
link." instead. Strings: Apple `Add Contacts?`, `This link adds: %@.`; Android
`contact_bundle_question_title`, `contact_bundle_question_message`; `ru` and `uk`
for both.

**`taos://` links in message text** never go to the system, which would open them
in whichever app claims the scheme without a word. They go to the app's own link
handling (Apple `TaoAppLinkRouter`, Android the activity's `VIEW` handling), where
every action either asks — a contact link (above), an invitation (its sheet), a
transfer (its question) — or only shows something: a safety code opens Contact
Info at the code ("Key pinning and the safety code"). Other links in message text
open outside only for `http(s)` with a host and `mailto`; every other scheme (`file:`,
`smb:`, `ssh:`, `javascript:` …) does nothing. On Apple this filter is the message
text's own `openURL` (Windows: `TaoLinkPolicy`), not only the window root's, so the Mac's detached Thread window —
which has no root filter — applies it too; a YouTube link there opens outside,
since only the main window hosts the player.

## Optional file-vault consent

Settings shows **Allow the server to access files** only when both capability
`file-vault` and its configured existing recipient are advertised. Poll/reconnect
refreshes the account's switch occasionally (not every inbox poll). Turning it on
explicitly backfills retained own Saved blob attachments on **that device only**;
ongoing intake is from the current device's Saved sender, never from sibling replay
or a repeated full-history scan. A configured-vault change does not re-share old
history. Old inline media is not shared through this path. Desired switch PUTs are
durable, serialized with refresh and retried; pending OFF blocks grant work.

The grant journal retains the same envelope before POST, retries without changing
its transport ID, and checks the captured account/server/device at suspension
boundaries. Queue namespaces also include the configured vault. No helper may
add the vault to the roster, subscribe to it, send IAM or create a self-copy. Both
live inbox and history must discard `tao-silence-file-grant` before discovering a
contact or incrementing unread, even if its attachment is malformed. The payload
contains only a file attachment and source reference/time, never a chat text or
account private key. Off stops future work but leaves already granted access intact.
See [Saved files](saved-messages.md#optional-household-server-access) and the exact
[wire contract](protocol.md#file-vault-optional-household-server-file-access).

## File transfer

**Opening a received file on the Mac**. Open With Default App hands a file to its
app only when its type is on an allow-list: images, audio, video, PDF and plain text (by
`UTType`; SVG, web pages, XML, source code and scripts are refused even where they conform).
Everything else — archives, documents, disk images, profiles, launchers — is revealed in
Finder instead. Every opened file carries the quarantine attribute.

Encrypted lazy files ([wire contract](protocol.md#opaque-file-transport)) move at
the speed of the link, never of the client:

- **Off the UI thread.** Encryption, base64 (JSON uploads), hashing, AES-GCM open
  and cache writes of up to 64 MiB at a time run on a background executor, never
  the main thread or main actor.
- **Big files in parts.** A file whose ciphertext does not fit one upload (plaintext
  over 64 MiB less 28 bytes) goes [in parts](protocol.md#big-files-in-parts): parts
  of 64 MiB of ciphertext under the file's one key, uploaded one after another, each
  retried on its own when its upload breaks off, and listed in `blob.parts`. The only
  limit is the 500 parts a file may have (about 31.25 GiB): a bigger file is refused
  before anything goes up, and a descriptor listing more than 500 parts is an invalid
  attachment — the count is checked before anything walks the list, and no reader sets
  memory aside by the descriptor's `size_bytes` beyond one part's. Reading fetches, checks, opens and caches part by part; a part already in
  the cache is not fetched again, so an interrupted download goes on from the part
  where it stopped, and the progress shown is over all the parts. Every id that names
  the file names each part: `file_ids`, deleting, the file vault's readers, pinning
  offline. The Android client reads a picked file or a prepared video a part at a time
  on the way up and writes an opened one to disk part by part, never holding the whole
  file in memory (its `largeHeap` is on: the platform's AES-GCM holds a 64 MiB part
  about four times over); the others hold the file in memory while it is sent or shown.
- **Read in chunks.** A download is read as the network delivers it (data-task
  chunks, stream reads into a buffer of the expected size), never one byte per
  async step: per-byte iteration on the main actor capped the Apple clients at
  about 0.1 MB/s whatever the link.
- **Raw uploads.** When `GET /v1/server-info` lists `raw-file-upload`, upload with
  `POST /v1/files/raw/{recipient}` (`we` for a We file) and the ciphertext as the
  body; otherwise the JSON `POST /v1/files`.
- **Resume.** A download that breaks off (connection lost or reset, timeout) is
  retried up to three times with a fresh signed request carrying
  `Range: bytes=<bytes received>-`. A `206` must start at that offset and is
  appended; a `200` starts the file over; anything else fails the download. The
  assembled ciphertext is verified exactly like a whole one.
- **Idle timeouts.** A transfer fails when no bytes move for 60 s, not when the
  whole file takes longer than some fixed time: 64 MiB (one part) over a slow
  uplink is allowed to take minutes.
- **One decryption.** A download returns the plaintext it verified and caches the
  ciphertext; it does not read the cache back and decrypt the same file again.

## Local Snapshots

Local snapshots are caches and retry queues. They are not the source of truth for
shared account state. Whatever they hold that carries message content is sealed
under the store key and kept out of backups ("Local store encryption").

The clients may persist:

- selected server URL.
- local display preferences and drafts (per contact).
- local contact cache, including the contact kind and the locally pinned chats.
- local message cache, unread counts and the first-unread anchor per chat.
- pending outgoing messages.
- profile-delivery markers, and the local profile name and avatar.

On Android SQLite hands a row over through a window of 2 MB, and a longer row fails the
whole query. The columns that may hold a file, an avatar or a long text are therefore
read by length first and, past 64 KiB, in chunks, and the outbox one entry at a time: a
queued message with a file inside neither stops the outbox nor keeps the account from opening.

The client must be able to rebuild shared roster and account history from the
server after startup, within the broker's ordinary history-retention window.
Saved Messages uses explicit `/v1/saved-messages` self delivery, not the ordinary
self-sync route: it is quiet and excluded from normal broker/client history caps.

Offline file pins are device-local protected state, not shared account state.
Retain their attachment descriptors/keys and required thread roots across normal
snapshot trimming; pinned ciphertext without its descriptor is not an offline
file. Ordinary peer history may already have been pruned by the broker, so those
keys cannot always be fetched again. New attachments are encrypted blob references;
metadata replay/search must never fetch them. See [Saved Messages and files](saved-messages.md)
for cache limits, account/server isolation and explicit export/deletion boundaries.

A save that fails (usually a full disk) is said once: a toast when a streak of failures begins
(`TaoSnapshotFailureStreak`; on iOS the metadata and the messages are two files and one streak),
the reason in the activity log, and nothing more until a write has succeeded. Every later save
tries again, and so does the flush when the app leaves the front, whether or not anything changed since.

Snapshot fields are decoded with synthesized `Codable`, so **every field added to
a persisted type must be `Optional` or decoded with `decodeIfPresent`**. A missing
non-optional key throws `keyNotFound`, which discards the whole startup snapshot:
on iOS that means a new device id and an empty roster on the next launch.
`TaoSTests/TaoSnapshotCompatibilityTests.swift` and the iOS self-test decode
fixtures in the older shape to keep this honest.

### Copy and paste of photos and videos

**Pasting** into a composer works in every client, for the chat's composer and a
thread's where a thread composer takes attachments. It never sends anything: what
is pasted joins the tray (the up-to-10 rule and its toast apply), a video once it
is prepared. It is refused while the composer edits a message. The clipboard is
read in this order:

1. **Files**, as a file manager copies them: every image and video among them, in
   order. Other files are not taken; with no image or video among them this is an
   ordinary text paste.
2. **Video data** (a type that conforms to a movie, or a file an app promises): as
   a picked video.
3. **Image data** (a screenshot, Copy Image in a browser or a viewer): each image
   on the clipboard, as its own attachment. Formats the clients send as they are
   (PNG, JPEG, GIF, HEIC, WebP) keep their bytes, others become PNG.
4. Otherwise an ordinary text paste. **Text wins** over image data only when the
   clipboard's plain text comes before the image and is more than a bare http(s)
   address: spreadsheet cells and rich text carry a picture of themselves and still
   paste as text, while a browser's Copy Image, which adds HTML or the picture's
   address, pastes the picture.

**Copying** is in the message menu, for what the message holds: **Copy Image** for
one photo, **Copy Video** for one video and **Copy Album** for several photos and
videos. A photo goes on the clipboard as an image, a video or an album as files
(an album keeps its order). Something still on the broker is fetched first; if that
fails the menu says "Couldn't open the file." Pasting a copied album into a composer
brings all of it back into the tray. A pasted photo that keeps its bytes keeps its
metadata too, as a picked photo does, the place it was taken included.

Windows has no clipboard format for video data, so a video pastes there only as a
file from Explorer. Android takes `content` uris only: the app reads what it pastes
under its own identity, so a `file` uri could otherwise stage its private files.

### Sharing into TaoS

On the phones TaoS is in the system share sheet: photos, videos, any files (ten at
most, the limit of one message) and text or a link from another app. As with a
paste, nothing is sent behind the person's back:

1. TaoS comes to the front with **Send to**, the Forward picker (client-ui.md
   §4.4.1) under a line of what is shared ("Photo", "3 photos", the file's name,
   the text). Cancel, or closing the sheet, forgets the share.
2. The picked chat opens with the files in its tray (the up-to-10 rule and its
   toast apply), photos as photos (formats the clients send as they are keep
   their bytes and name, others become PNG), videos prepared as picked ones, and
   anything else as a file. The text goes into the field after what it holds and
   becomes the caption. It is refused while that composer edits a message.
3. Send sends it like any message. Nothing is encrypted or uploaded before that.

A share that arrives while Send to is up takes its place. Only one share waits at
a time: a newer one replaces an older one.

**iPhone and iPad** send from the share sheet itself, without opening TaoS. The chats the person writes to most stand in the sheet's row of people; a tap opens a
small window ([client-ui.md](client-ui.md) §4.4.1.1) with a caption and **Send**. TaoS's own icon opens the
same window with a list of chats first. The three steps above are the way of **Continue in TaoS**: what
the extension may not decide goes to the app, straight into the composer of the chosen chat.

- **What the extension knows.** The app writes `share-targets.tsl` of each space into the App Group,
  sealed (purpose `share-targets`), together with the notification directory: up to 200 chats by last use
  with their names, the pinned keys to seal to, for We and groups the signed revision and the checked
  members, whether the chat may be written to, whether a changed key waits for an answer, the broker's
  capabilities, the app lock's interval and exemption, and the drawn avatars of the newest 50. A blocked,
  frozen or technical account and a group that was left are not in it.
- **Suggestions.** After a message the person **sent** is accepted (never for one that came), at most
  once in ten minutes per chat, iOS is told the chat's name, its picture and a random name kept in
  `share-targets.tsl` (`s1-…`, never an account id); no text, ever. Not Saved Messages, not a chat that
  cannot be written to or waits for a key decision. The suggestion is deleted when the chat leaves the
  list or changes its name, and all of an account's when it leaves the device or is wiped. **Show Chats
  in the Share Sheet** (Settings, on by default) switches it off and deletes all; its words are shown
  once at the first start, and nothing is suggested before.
- **Before anything is sealed**: the account is there, not frozen and not left out by a key change; the
  chat may be written to, is not blocked, has no changed key waiting. A direct chat's keys are read from
  the broker and must be the pinned ones; We's and a group's signed revision must be the one the app
  checked. Anything else, a caption that calls the group's bot (its copy carries history) and every
  refusal of the broker go to the app. The account's keys are read after Send.
- **The journal** (`share-sends/<uuid>/` in the App Group, sealed) makes a send survive the end of the
  extension at any moment and never go twice. `prepared` — the files are in the folder; `uploading` —
  each receipt is written as it comes; `ready` — the envelopes are sealed and **written before they are
  sent**; `accepted`, with the `server_sequence`; `done`, with the copy for the other devices. Whoever
  goes on sends the very same envelopes, which the broker takes once. One process works on a record: it
  renames the folder to `<uuid>.<owner>.<minute>`, renews the minute as it goes, and after two silent
  minutes another may take it; from then on every write of the first one fails.
- **The app** reads the journal at start, on coming to the front and on the Darwin notification
  `TaoS.share-sends`. What never left the phone becomes an ordinary message of the
  outbox; `ready` becomes a pending message that goes out as its kept envelopes, and as an ordinary one
  only when the broker refuses those, the group changed or the person's key is another now; `accepted`
  and `done` become a sent message at its place. A record goes only when the message is on the disk. If
  the chat is gone meanwhile, what was never sent comes up in **Send to**. A local notification says after
  a quarter of an hour that a share still waits.
- **The app lock.** Asked only when TaoS's own lock is due, by the rule of a cold start: before the list
  of chats, and for a suggested chat on Send. It covers that window only and does not unlock the app.
- **Size.** Files go in parts of 8 MiB, sealed one at a time, so the extension stays under 60 MB; up to
  200 MiB in all, a video up to three minutes. More goes to the app. The window waits for the upload;
  when it is closed or ended by iOS, the app goes on when it is next opened (there is no background
  upload yet).

A photo goes as the file of its own format when the sharing app offers one that decodes; a picture
offered only as an image object under the bare `public.image` type (Telegram shares photos that way, and
its "file" is an archive of the object) is written upright as JPEG, or PNG when it has transparency.

**Continue in TaoS** copies the share into the App Group's `SharedInbox/<uuid>/` (sealed, its manifest
written last, with the chosen chat) and opens the app with `taos://share/<uuid>`. Should the app not
open, the extension says to open TaoS; the app looks in the inbox whenever it comes to the front. It
removes a share once its files are in a tray or the picker is closed, and sweeps anything a day old. A
demo or test launch never looks in the inbox.

**Android** takes `ACTION_SEND` and `ACTION_SEND_MULTIPLE` of any type. Each
stream is copied into the app's cache at once, because the sending app's read
grant ends with the activity, and only from a `content` uri of another app's
provider: a `file` uri or one of the app's own providers could otherwise stage
its private files. The share waits in memory until a chat takes it.

#### Chats in the share sheet (Android 10 and later)

Up to four chats stand in the system's share sheet itself, the ones the person **wrote to** last in any account of the
device; a chat that only wrote to the person, or was only called, is not there. Picking one goes past Send to: the chat opens in its own
account with the share in its composer, after the unlock. Nothing is sent before Send there either.

- **What Android learns**: the name, the picture and a random id. The id means a chat of one account only in that
  account's sealed `share-targets.tsl` (20 chats at most), which goes with the account's space. A chat that is gone or
  blocked loses its id, and gets another one if it comes back, so an old target opens Send to and no chat.
- With several accounts the name says whose chat it is: "Anna · Work".
- **Not there**: Saved Messages, technical accounts, a blocked or frozen contact, one whose new key waits for a
  decision, a group that takes no messages, and every chat of an account that is frozen or stopped.
- **Gone** as soon as TaoS knows: with the contact, with an account that leaves, with a wipe, and with the switch
  **Show Chats in the Share Sheet** (`share_suggestions`, Settings › Privacy & Security, the device's, on).
- **The app lock.** They show only while TaoS would open without asking: until the interval after the last unlock ends,
  by a job of the system's when TaoS is not running (Android may run it some minutes late). They come back when TaoS is
  opened. The launcher lists them too, under a long press on TaoS's icon, and opens the chat: Android 13 stops offering
  a shortcut to the share sheet when it is kept off the launcher. Neither place names more than TaoS itself would show
  to whoever holds the phone then.
- A share for a chat that cannot be written to any more goes to Send to. One share waits on the whole device; a newer
  one replaces it whichever account it was for.

macOS has no share target yet, and Windows cannot have one: it takes a package identity,
which the portable client has not. Drag and drop and paste do the same there.

## Unread across devices

How far each chat has been read is the account's, not a device's
([Read State](protocol.md)): on brokers that list `read-state`, every device
reports the chats it reads and applies what the others report, so a chat read
on the phone stops being unread on the Mac, and Mark as Unread on one device
shows on all of them.

- **Reporting.** Opening a chat, and a new message showing in the chat on screen
  while the app is active, report the highest `server_sequence` the device holds
  for that chat (`PUT /v1/chats/{peer}/read`). Mark as Unread reports
  `{"unread": true}`. Reports are sent about a second later, coalesced per chat,
  and what fails is sent again after the next inbox poll. Nothing is reported for
  a position the broker already has, unless the chat is marked unread there.
- **Someone at the device.** "Active" means a person is there to read, not only
  that the app is in front: on the desktops (macOS, Windows) the app is not active
  while the screen is locked, the display sleeps, the screen saver runs, another
  user's session is on screen, the main window is minimized, hidden or covered,
  or nothing has been typed, clicked or moved for two minutes. A message that
  arrives then counts as unread, reports nothing and sends no read receipt; the
  first input after it reads the chat on screen, as bringing the app forward
  does. Phones get this from the system: a locked or dark screen sends the app
  to the background.
- **Applying.** After each inbox poll whose `read_state_revision` differs from the
  last one applied — and once after launch — the device fetches
  `GET /v1/read-state` and applies each chat's row: its unread count becomes the
  number of incoming, non-quiet messages above the row's position, but never
  higher than it was; the unread anchor moves to the first of them, and at zero
  the anchor, the thread-reply notices and the delivered notifications of the chat
  go, as when it is read on the device. A row marked unread keeps the chat at one
  unread at least, unless this device has a read of that chat still on its way.
  Messages without a `server_sequence` count as read.
- **Per client.** macOS, iOS, Android and Windows report and apply. Windows keeps
  per-chat positions/manual unread in its scoped SQLite store, shows counts and
  an anchor, and coalesces/retries reports. A hidden tray window never reports
  its chat read or sends read receipts.
- A message that arrives at or below the position the broker already holds for its
  chat was read elsewhere: on Android it counts no unread and posts no notification
  at all; the Apple clients count it and drop it again when the row is applied
  after the same poll.
- A report the broker answers with an HTTP error (e.g. `404` for a chat whose
  account is gone) is dropped and does not hold up the others; one that cannot
  reach the broker stays queued, on Android also one it could not answer now (`5xx`, `429`). The Apple clients keep the
  positions and the queue in memory and fetch them again at launch; Android keeps
  the applied positions and revision in its database (schema 13) and the queue in
  memory. Saved Messages never counts unread, and We is the chat `we`.
- The total of all chats and the system feed is on the Mac's Dock icon and, on Windows, a number on
  the taskbar button and the tray icon's tooltip.

## Local State That Is Per Chat

A draft, an edit in progress, a staged attachment and the unread position belong
to one conversation and must not leak into another (the unread position is also
shared with the account's other devices, see "Unread across devices"). The clients key that state by
contact id and flush drafts on chat switch and when the app resigns active or
goes to the background, never on every keystroke. (Before this was per chat, a
chat switch could submit an edit to the message of the previous chat.) Windows also keeps each
thread's unsent reply (`thread_drafts`), sealed like the chat's draft and deleted with its chat.

## Profile Publishing

The public profile (`PUT /v1/accounts/me/profile`) is account-wide, so both
clients publish a name the user actually chose, and only when it changed — never
the device name, which would rename an account shared with another device. An
avatar is cleared only through the explicit `clear_avatar` flag.

The own avatar goes out at display scale on every client: the picked photo is
checked (an allowed raster type, at most 4 MiB, decodable) and then always
re-encoded to an upright JPEG of at most 512 px, even when it is small already,
so the profile and the IAM to every person stay small and carry none of the
camera's metadata (place, device). A photo kept from before is shrunk once when
the client loads it.

A video picked as the avatar becomes two things: its first frame as that same
512 px JPEG still, and a square 480×480 H.264 MP4 of the first ten seconds at most,
with no audio and at most 4 MiB. The client publishes the still with the profile
`PUT` first and the video with `PUT /v1/accounts/me/avatar-video` second, and only
when `GET /v1/server-info` lists `avatar-video`; otherwise only the still goes out.
Choosing a photo or removing the avatar needs no extra call: the profile `PUT` that
sends a different still, or clears it, drops the video on the broker. Re-sending the
same still, as clients do when they connect, keeps it.

**Several devices.** Each device keeps the avatar it last saw, so a device must not
take its own copy for the latest one. Until a picked (or removed) avatar has reached
the broker, the client keeps an "unpublished" mark in its saved state
(`profile_avatar_unpublished`); when it connects it reads its own account first, and
when the mark is not set and the broker's avatar differs from the local one, another
device changed it: the client takes the broker's still and video and sends nothing
back. Only a marked change is sent, and the mark goes once the `PUT` succeeds. The Mac,
iOS and Android clients do this; Windows sends an avatar only when it is picked.

Android keeps the same mark for the name (`profile_name_unpublished`), takes the broker's
name by the same rule, and reads its own account again every five minutes in front. A
profile saved while the broker cannot be reached is kept and marked, and the app says it
will be published later; one the broker refuses puts the earlier profile back. A video
avatar's mark goes only when its video is on the broker too. An account that has no name
on the broker says nothing about its picture, so the local one stays.

## We

We is the server's shared chat (docs/protocol.md "We"). A client offers it only
when `GET /v1/server-info` lists `we-chat` and `GET /v1/we` says `member: true`.

- **Members.** The client reads `GET /v1/we` when it starts and on every sync, and
  keeps the list (names and keys) with its other account state. Members are not
  contacts: they never enter the roster, get no IAM and need no subscription.
- **Sending.** The client builds one payload with `"chat": "we"` and a fresh
  `client_message_id`, then seals and signs one copy for every member on its list,
  its own account included, each with a new transport `message_id` and `"chat_id":
  "we"` in the envelope before it is sealed (signed and in the AAD since envelope v2). It sends them
  in one `POST /v1/we/messages` (several when there are more than 1,000), with
  `push_behavior` `notify` (`suppress` on its own copy). The
  message waits in the outbox like any other until the broker accepts it; a retry
  sends the same copies again, which the broker stores once.
- **Answers.** `missing_account_ids` or a `rejected` copy means the list changed:
  the client reads `GET /v1/we` again and seals copies only for the members still
  missing, under the same `client_message_id`. Refused recipients are dropped. The
  message counts as sent once every member on the fresh list has a copy.
- **Receiving.** A copy belongs to We only when the envelope's `chat_id` (the
  sender's, signed, on v2; the broker's on a stored v1 copy) and the decrypted `chat`
  both say `we`; otherwise it is acknowledged and dropped. The
  author is `sender_account_id`: the client's own copies (from its other devices)
  show as outgoing, everybody else's as incoming with the author's name. Copies
  with a `client_message_id` already shown are acknowledged and skipped. History
  hydration fills We the same way, oldest first by `server_sequence`.
- **Unread and notifications** work as in any chat; a notification for a copy with
  `chat_id` `we` opens We.
- **Not in We.** When `member` turns false the client stops offering to write. If
  it already has We messages it keeps them, read-only, with the note "You are not in
  We."; otherwise it shows no We at all.
- **Message features** (protocol "Message features in We"): attachments, voice and
  video (uploaded once as a We file), thread replies, forwarding into We, contact
  cards, reactions, edits of one's own messages and deleting one's own messages all
  work as in a direct chat, sent as copies for every member. Reaction, edit and
  delete copies are sent with `push_behavior: "suppress"`. We has no read receipts,
  pins, streaming or buttons.

### We's signed member list

Since schema 34 the server admin signs who is in We (docs/protocol.md "We's signed
member list"), with the group code: the We document is a group document with the id
`we`. All four clients do this the same way.

- **Checking.** `GET /v1/we` carries `document` and the admin's keys (`admin`). The
  client checks the document as it checks a group's (rules 1–4 of docs/group-chats.md
  §4.1: the signature under the admin's key bound to its account id or key chain, the
  server admin pinned — the pin groups use, set by whichever of the two the device
  sees first — revisions only growing, `previous` chaining to the applied one) and
  keeps the applied document with We's state, across launches.
- **Sealing.** Copies — messages, reactions, edits, tombstones — go only to the
  members the broker names **that the applied document lists**, the sender included.
  A member the broker names but the document does not gets nothing, and is not owed
  a copy when the broker says it is missing. A device that has applied no document
  yet (a fresh install, a transfer, a list never signed) on a broker that lists
  `we-signed` does not know who is in We: it seals **nothing** — messages,
  reactions, edits and tombstones alike — and the send waits in the outbox with "We's
  member list is not signed yet; the message waits." (`we_membership_unknown`), read
  again at the next try (each send reads We first while no document is applied).
  Only a device on a broker without `we-signed` seals to the broker's list as before.
- **Never back.** Once a document is applied, `document: null` or a document that
  fails the checks (another admin's, a rollback, a broken chain) keeps the applied
  one; the refusal goes to the Activity log once. A document that fails with none
  applied stops We's sending: the send fails with "We's member list is not signed by
  this server's admin, so nothing was sent." rather than fall back to the broker's
  word.
- **The admin's client.** `GET /v1/we` says `manager: true` to the server admin and
  carries `list`, Server Admin's list. The client compares it with the applied
  document and issues the next revision (revision + 1, `previous` the applied one's
  hash, `title` `We`, the people sorted): **only removals** — someone taken off the
  list, deleted or made `outer` — are signed at once, without asking; **additions**
  wait for the admin's yes in a question that names each added person with a short
  account id (a name is the broker's word) — "Sign who is in We?", **Sign** / **Not
  Now**. Not Now puts it off until the list changes again. A `409` (another device of
  the admin signed first) reads We again and signs what is still owed, unless that
  now adds someone the admin was not asked about, which is asked. The client never
  signs over another admin's chain.
- **When it reads We.** At start and on every sync as before, when the groups revision
  grows (the broker raises it for everyone a signed revision touches and, for the
  admin, on every change of Server Admin's list), and after the admin's device sends
  a Server Admin command (`we.add`, `we.remove`, `we.set`, `circle.set`,
  `account.delete`).
- **Strings** (en / ru / uk): "Sign who is in We?" / "Подписать состав We?" /
  "Підписати склад We?"; "Server Admin added to We: {names}. Members' apps send We
  messages only to the people your signature lists." / "В Server Admin в We
  добавлены: {names}. Приложения участников отправляют сообщения We только тем, кого
  перечисляет ваша подпись." / "У Server Admin до We додано: {names}. Застосунки
  учасників надсилають повідомлення We лише тим, кого перелічує ваш підпис.";
  "Taken off: {names}." / "Убраны: {names}." / "Прибрано: {names}."; **Sign** /
  **Подписать** / **Підписати**; **Not Now** / **Не сейчас** / **Не зараз**;
  "Couldn't sign We's members: {error}" / "Не удалось подписать состав We: {error}" /
  "Не вдалося підписати склад We: {error}"; "We's member list is not signed by this
  server's admin, so nothing was sent." / "Состав We подписан не администратором
  этого сервера, поэтому ничего не отправлено." / "Склад We підписано не
  адміністратором цього сервера, тому нічого не надіслано."
- **The chain.** When the applied list is new to the device (or it holds none of the
  chain yet), it reads `GET /v1/we/revisions` and keeps every list that holds — each signed
  by its admin, a hand-over by the admin before it — with its `after_sequence`, up to the
  applied one. A broker before the route answers 404, and the device keeps what it has.
- **Authors.** A We copy from someone else is judged by the signed list its payload names
  (`chat_revision`, "The chat's revision" under Groups below). One that names none counts,
  until 2026-12-28, only when the signed lists had its author in We when the broker stored
  it (`we_member_at`: the latest list accepted before the copy's `server_sequence`; before
  the first list, the broker's word); a copy older than every list the device holds, when
  those do not reach back to revision 1, is not judged. One that fails is acknowledged and
  dropped, and We is read again (at most once a minute). The own copy is outgoing, as ever.
  Every copy this device seals names the latest signed list it applied; none before the first.
- **Lines.** We's chat draws, where the broker accepted each list after the first, "Now in
  We: {names}", "No longer in We: {names}" and, for a hand-over, "{name} now manages We" —
  never messages, never unread; the first list draws nothing (it signed a We that was there).
  A device keeps the names the list ever gave, so someone who left still has one.
- **Frozen.** While the server admin `GET /v1/we` names did not sign the applied list
  (docs/protocol.md "Handing over to a new admin"), the chat ends with "Frozen: the server's
  admin is now {new}. Who is in We stays as it is until {previous} hands it over."
- Code: Apple `TaoWeSigned` (with `authorHolds`) and `TaoWeEvents` in `TaoGroupChats.swift`
  with both models; Android `taoCheckWe` / `taoWeSigningPlan` in `TaoWe.kt`,
  `TaoGroupBook.weAuthorWasMember` and `taoWeEvents` in `TaoGroups.kt`,
  `TaoRepository.applyWeAnswer`; Windows `TaoWe.Check` / `TaoWe.Plan` / `TaoWe.Signed` and
  `MainPage.We.cs` (the chain, the authors' membership and the lines, `WeSystemRows`). Tests: `TaoWeSignedTests` and `TaoHandOverTests`
  (Mac), the iOS self-test `we-signed`, `TaoGroupsCoreTest` (Android), interop-smoke
  `TaoWeTests` (Windows).
- **Strings** of the lines (en / ru / uk): "Now in We: {names}" / "В We теперь: {names}" / "У We
  тепер: {names}"; "No longer in We: {names}" / "Больше не в We: {names}" / "Більше не в We:
  {names}"; "{name} now manages We" / "{name} теперь управляет We" / "{name} тепер керує We";
  "Frozen: the server's admin is now {new}. Who is in We stays as it is until {previous} hands
  it over." / "Заморожено: администратор сервера теперь {new}. Состав We не изменится, пока
  {previous} не передаст его." / "Заморожено: адміністратор сервера тепер {new}. Склад We не
  зміниться, доки {previous} не передасть його."

## Groups

A group is a chat whose member list the server admin signs (docs/protocol.md "Groups",
docs/group-chats.md). The Apple clients have it since phase 2a (`#groups-apple`); the shared
part is `TaoGroupChats.swift` and `TaoGroupUI.swift`, the pure group code `TaoGroups` in
`TaoCore.swift`. Android has it since phase 2b (`#groups-android`): `TaoGroups.kt` (the wire, what
the device keeps, the checks through tao-core's UniFFI group code), the engine's group chats and
`TaoGroupUi.kt`; members' pins are its `member_pins` (We's members and admin among them since H1,
11 November), held copies `group-held` outbox entries.
Windows has it since phase 2c (`#groups-windows`): `TaoGroups.cs` (tao-core's C ABI and the
model) and `MainPage.Groups.cs`; the groups are in the account's `group_state` table, members' pins
in the store We already kept (`we_state` `pin:`) — docs/group-chats.md §6.10.

- **When.** Only when `GET /v1/server-info` lists `groups`. A group is no account: like We it is
  a chat outside the roster and the contact snapshot, with the group's id (`grp_…`), its title
  the latest checked revision's.
- **Reading the groups.** `GET /v1/groups` at start — after We, **before** the history, and a
  broker that cannot be read stops the start-up sync there, as `ensureServerReady` does — and
  again when the inbox's `groups_revision` grows, when a copy names a group the device does not
  know (once, then the copy is acknowledged and dropped) and when a send is answered with
  `missing_account_ids` or `rejected`. Every document is checked by rules 1–4 of
  docs/group-chats.md §4.1 under the admin's key as the device holds it (and its key chain when it
  reissued its keys; a document that does not verify is tried once more after a fresh account
  lookup); a group seen for the first time on the device has its chain read
  (`GET /v1/groups/{id}/revisions`), every revision checked and every leave statement checked
  under its leaver's key. The first group applied pins the server admin; a new group from
  another admin is shown with a banner and nothing is sent to it until the person accepts that
  admin. What the device keeps: every checked revision and leave with its `after_sequence`, the
  names and kinds the broker gave, whether it is a member, the groups it left (one key of the
  snapshot, `groups_state`).
- **Keys of members** (§4.2) are pinned in the shared pin store (`account_pins`), by account id,
  for every account that is not a contact — group members, the group's admin and We's members —
  with the rules of "Key pinning and the safety code": the broker's keys on first sight, the same
  keys pass, a rotation the account signed is taken, any other key is held aside. A contact keeps
  its own pin. A member whose key is held aside gets no copy: "{name}: the security key has
  changed…" stands over the timeline with **Compare Safety Code** and **Accept New Key**, the rest
  of the group gets every message, and accepting the key sends that member the copies that waited
  (`group_held_copies`), under the same `client_message_id`.
- **Receiving.** A copy is the group's when both markers name it (`TaoChatRoute`), its signature
  holds under the signer's pinned key, and the revision its payload names lets its author in
  (below); otherwise it is acknowledged and dropped. The own copy is outgoing.
- **The chat's revision** (docs/protocol.md "The chat's revision in a payload"). Every
  group and We payload this device seals — message, reaction, edit, tombstone — carries
  `chat_revision`: the latest checked revision it applied, stamped again in every round of a
  send. A copy from someone else is judged by the one it names (`chat_revision_verdict`, the
  shared vectors): shown when that revision is held with that hash, lists the author, the
  author did not leave against it and is still in the applied revision; dropped silently for a
  hash that is not the revision's or an author it does not list; dropped with "A message from
  {name}, sent before they were removed from the group, is not shown" (We: "…from We…") when the
  author has been removed since, whatever `server_sequence` the broker
  gave it. A copy naming a revision newer than the applied one makes the device read the groups
  (or We); until that revision is applied it waits, acknowledged and unseen, under "A message is
  waiting for the member list to update", is judged again at every change, and goes after 7 days
  with "A message was not shown: the member list it names never arrived". A copy without the
  field counts by the old rule (`TaoGroups.isMember` at its `server_sequence`) when its `sent_at`
  is before 2026-12-28; after, it is dropped with "A message from {name} is not shown: their TaoS
  needs an update". Lines are drawn only for messages, one per copy, where the copy would have
  stood, never unread; held copies and lines are kept with the groups in the snapshot. The rest is We's: the author over the bubbles, a `client_message_id`
  shown once, reactions from anyone, edits and deletes only from the author. `addressed_to` is
  kept with the message.
- **Sending.** As We, to `POST /v1/groups/{id}/messages`: one copy per person of the effective
  membership of the checked document (this account among them) — never to an account the broker
  names but the document does not — and to the bot only by `sealsForBot` (a message only when it
  is addressed to the bot). `addressed_to` is fixed when the message first goes: the `@Name`
  tokens the draft holds (the `@` suggestions insert them) and the bot for a reply in a thread
  whose root the bot wrote or that was addressed to it. The bot's copy also carries the
  `history` package (docs/group-chats.md §7.1). Files are group files, uploaded once. The message
  is sent once every person but those with a held key has a copy. Reactions, edits and tombstones
  go the same way, the bot's copy by `sealsForBot`.
- **System lines** are drawn by the device from the revisions and statements, at their
  `after_sequence` — "Group created", "Now in the group: …", "No longer in the group: …", "{name}
  left the group", "Group renamed to “…”", "The group is archived", "The group is open again" —
  never messages, never unread.
- **Leaving.** **Leave Group…** (for every member but the group's admin) signs the statement against the latest revision
  (`POST /v1/groups/{id}/leave`, a `409` reads the group and signs again), removes the chat with
  what it held and owed; the account's other devices see their own statement in `GET /v1/groups`
  and remove theirs. A member the admin removed, or of an archived group, keeps the chat read-only
  with "You are no longer in this group." / "This group is archived.".
- **The admin** (`manager: true`) makes groups (**New Group** in the contacts directory: a title,
  the people of `GET /v1/server-admin` with the guests of the `outer` circle apart, the group bot
  `server-info` names), renames, adds and removes members and archives, each a signed revision
  (`PUT /v1/groups/{id}`; a `409` reads the group and applies the edit again once; an account that
  left against the latest revision is listed in `readd`). After every sync the admin's client
  silently issues the revision without the members who left against the latest revision and
  without deleted accounts. Settings › Groups lists every group of the server.
- **Notifications.** A push with `chat_id` `grp_…` opens the group. The iPhone's notification
  extension treats it as We's: the group's title (from the notification directory's
  `group_titles`) as the title, the author as the subtitle, the group as the conversation.

### Handing over to a new admin

After the operator changes `TAO_ADMIN_ACCOUNT_ID`, groups and We stay their previous admin's
until that admin hands them over (docs/protocol.md "Handing over to a new admin"). All four
clients do all of this.

- **Taking a hand-over.** A document naming another admin than the applied one's is applied
  when the previous admin signed it (the decision's `hand_over`, with that admin's key as the
  device holds it) or, on a device that did not see it come, when the group's chain proves it:
  every revision signed by its own admin, a hand-over by the admin of the revision before it,
  another admin's revision only right before its hand-over. The group's admin pin moves; the
  server admin pin moves too when the previous admin held it, and the device remembers the
  earlier admin, whose own groups stay no other admin's. Anything else naming another admin is
  not applied (the Activity log says so once). The chat draws "{name} now manages the group".
- **Frozen.** A group the server admin `GET /v1/groups` names did not sign shows, at the end of
  its chat and in Group Info, "Frozen: the server's admin is now {new}. Who is in this group
  stays as it is until {previous} hands it over."; Settings › Groups marks it "Waiting for
  hand-over", and the new admin gets no edit actions for it. Messages go on as before.
- **The previous admin's device.** `GET /v1/groups` lists in `hand_over` the groups it must hand
  over and `GET /v1/we` says `hand_over`; when they name groups whose latest revision this
  account signed (or We, likewise), the device asks once: "Hand over to the new admin?" — "This
  server's admin is now {name} ({short id}). Until you hand over {We, “Family”, …}, nobody can
  change who is in them." — **Hand Over** / **Not Now**. Not Now waits for the next launch or a
  change of what waits. Hand Over signs, for each group, the next revision naming the new admin
  with its effective members (leavers and deleted accounts out) and its bot unless gone, and
  for We its people (less those the broker no longer names, when this account is in We), sends
  them (`PUT /v1/groups/{id}`, `PUT /v1/we/document`) and reads both again; a failure is a toast
  "Couldn't hand over: {error}".
- **Strings** (en / ru / uk): "{name} now manages the group" / "{name} теперь управляет группой" /
  "{name} тепер керує групою"; "Frozen: the server's admin is now {new}. Who is in this group
  stays as it is until {previous} hands it over." / "Заморожено: администратор сервера теперь
  {new}. Состав группы не изменится, пока {previous} не передаст её." / "Заморожено: адміністратор
  сервера тепер {new}. Склад групи не зміниться, доки {previous} не передасть її."; "Waiting for
  hand-over" / "Ждёт передачи" / "Чекає на передачу"; "Hand over to the new admin?" / "Передать
  новому администратору?" / "Передати новому адміністраторові?"; "This server's admin is now
  {admin}. Until you hand over {chats}, nobody can change who is in them." / "Администратор
  этого сервера теперь — {admin}. Пока вы не передадите {chats}, их состав никто не изменит." /
  "Адміністратор цього сервера тепер — {admin}. Доки ви не передасте {chats}, їхній склад ніхто
  не змінить."; **Hand Over** / **Передать** / **Передати**; "Couldn't hand over: {error}" / "Не
  удалось передать: {error}" / "Не вдалося передати: {error}".
- Code: Apple `TaoGroupSync` (`decide`, `checkedChain`, `chainHolds`), `TaoHandOver` and the
  models' `planHandOver` / `handOver`; Android `taoCheckGroup` (`taoCheckedChain`,
  `taoChainProves`), `TaoGroupMeta.following`, `taoGroupHandOver` / `taoWeHandOver` and
  `TaoRepository.planHandOver` / `handOver`. Tests: `TaoHandOverTests` (Mac),
  `TaoGroupsCoreTest` (Android).

## Calls

Calls are in the Apple clients and in the Android client. The Windows client has none for now: it neither
places nor rings nor shows them, and skips the `tao-silence-call` payloads as kinds it does not know. The rules
below are the Apple clients'; the Android client keeps them, with what "Calls on Android" says of its own.

Voice calls (docs/protocol.md "Calls") are offered only when `GET /v1/server-info`
lists `calls`, to a person, or to a bot contact that takes calls (`accepts_calls` in
its roster entry or `GET /v1/accounts/{id}`; a broker that does not send it reads as
no), never to Saved Messages or We. Bots never ring people: a call with a bot is one
the person places. One call
at a time: the shared `TaoCallEngine` (`Client/TaoS/TaoS/TaoCalls.swift`) holds it on
both Apple clients, and each model is its host (signed requests, keys, contacts, the
call line in the chat).

- **Placing a call.** The client asks for the microphone first (the system prompt
  when it never asked); without it nothing is placed, and an alert says so with a
  way to the settings. Then it makes a call id (a lowercase UUID) and a 32-byte
  key, seals the `tao-silence-call` invite to the contact like a message, sends
  `POST /v1/calls`, and joins the LiveKit room at once with frame encryption under
  the key and the microphone on. It shows "Calling…" until the broker says `active`
  or the other side joins the room, then "Encrypted call" with a timer — whether or
  not the other side's audio ever arrives. While it shows "Calling…" the caller
  hears the **ringback**: a guqin harmonic, G5 then C6, every 4.5 s
  (`tao-ringback.caf`, in both Apple apps), at 60 % volume through the call's own
  output — the Mac's call speaker, the iPhone's earpiece or speaker once CallKit
  has activated the call's audio session. It stops when the call is answered,
  declined, missed or hung up.
- **Microphones.** An incoming call is answered without microphone access too: the
  device joins listening only and says "Microphone access is off: <name> can't hear
  you." with **Open Settings**. A phone answered on its lock screen cannot show the
  prompt; it asks when the app comes to the front, and every return to the front
  tries the microphone again. The other side's microphone comes from the room: a
  muted track reads "<name> muted their microphone.", and a party in the room with
  no microphone track for three seconds reads "<name>'s microphone is off: you
  can't hear them." This side's own missing access is shown first. Only the peer's
  frame-encrypted microphone track counts as its microphone.
- **Who counts in the room.** The broker mints every LiveKit identity as
  `<account_id>:<device_id>` and could put anyone into the room, so only the call's
  peer moves the call: an identity of the peer's account, and once the device is known
  only that device — the caller's (`caller_device_id`) on the callee's side, the
  answering one (`answered_device_id`) on the caller's. Anyone else joining or leaving
  changes nothing and is noted in the Activity log. The room is joined without automatic
  subscription: this side subscribes to one `microphone` and one `camera` track of the
  peer, both with frame encryption (`encryptionType` not `none`), the camera only when
  both sides can do video. Any other track — an unencrypted one first of all, which
  LiveKit would play as it is, a `screen_share`, a second camera, one of somebody else —
  is never subscribed, never makes the call "talking", and is noted once in the Activity
  log. The refusal is also said to LiveKit (`set(subscribed: false)`): its quick
  reconnect subscribes to every track this side has no word about. The rule
  (`TaoCallRoomPolicy.verdict`) runs again whenever tracks come or go, after joining and
  after a reconnect, which names tracks without an event.
- **Learning about calls.** Every inbox poll applies the `calls` the broker lists.
  While a call is on, the engine also reads `GET /v1/calls` itself every 1.5 s: an
  iPhone woken by PushKit has no inbox loop, and another device's answer has to stop
  the ringing quickly. A call the broker no longer lists ten seconds after it began
  is over.
- **Ringing.** A ringing call for this account whose invite opens (its `call_id`
  and caller match) rings once; the next polls list it again and change nothing. A
  device already in a call refuses a new one with `busy`. An answer from another
  device of the account (`answered_device_id` is not this one) stops the ringing:
  "Answered on another device". A call from an account this account blocked
  ("Blocking and reporting") never rings, on any path (poll, watch or VoIP push), and
  the broker is told nothing about it — no `busy`, no `declined`.
- **Answering, declining, hanging up.** Answer is `POST /answer` and then the room;
  `409 call_answered` means another device was first. Declining a ringing call sends
  `declined`, hanging up an unanswered call of one's own `cancelled`, ending a talk
  `hangup`, and a lost room `failed`. When the room goes, or cannot be joined, before anybody answered, the
  broker is asked why (`GET /v1/calls`): a decline deletes the room, and the caller may see that first. The call,
  its camera and microphone are over at once; only the call line and the words on the ended screen wait, for at
  most three seconds, then it is `failed`. The peer leaving the room ends the call too, at once in a voice-only call ("Video calls" below has the other). The ended call stays on screen for two seconds.
- **One ringing call per pair.** `409 call_already_ringing` to `POST /v1/calls`
  means a call between the two accounts already rings: the client leaves its room,
  rings nothing and shows `call_already_ringing` ("Strings"); a ringing call from the
  other side rings here as usual. `403 blocked` shows `blocked_by_peer`.
- **The call line.** When a call this device placed ends, the client writes it into
  the chat: the `call` message to the contact (`notify` with the preview "Missed
  call" when the callee did not answer, `suppress` otherwise), its self-sync copy,
  and the outgoing line in its own timeline, never as a pending row (the outbox
  would resend it as text). A received call line shows from the receiver's side:
  the direction is the envelope's (an own self-sync copy is outgoing), not the
  payload's `sync_recipient_account_id`, which senders also set on the real message.
- **iPhone.** CallKit shows ringing calls and runs the audio session (LiveKit's
  automatic configuration is off; its engine runs only between CallKit's activate and
  deactivate). PushKit registers a VoIP token (`POST /v1/devices/{id}/voip-token`)
  and every VoIP push is reported to CallKit before its completion, then handed to
  the engine; a pushed call the engine does not take (ended meanwhile, busy, no
  account yet after five seconds) is ended in CallKit at once. A push carries one
  call, not the account's list: it updates the current call or rings, but never ends
  the call in progress for not naming it (a second call while talking is refused as
  `busy`). CallKit names the caller as this iPhone knows them — the contact's name,
  else the notification directory's (a cold launch has no contacts yet) — and only
  then by the push's `caller_display_name`. A blocked caller's push is reported (PushKit
  demands it) and ended at once, never handed to the engine; before the model has its
  account the sealed block list on disk decides. Mute and hang-up from
  the app go through CallKit transactions. TaoS calls stay out of the system's
  Recents (`includesCallsInRecents = false`): the Phone app's list is backed up and
  synced to the person's other Apple devices, and would name who called whom.
  The Simulator has no CallKit: the app's
  own call screen answers and declines there, and LiveKit runs the audio session.
- **Mac.** No CallKit: a ringing call plays a ringtone, bounces the dock icon and,
  when the app is in the background, posts an "Incoming call" notification. A call
  uses Settings › Audio's Microphone and Speaker (the ones voice messages use; "System
  Default" follows the system), and the call card switches either while talking, saved
  as Settings saves it. LiveKit lists the devices only while its audio engine runs, so
  the choice is applied as the room comes up.
- **Hermetic launches** have no call account, so the engine never rings or calls.

### Video calls

docs/protocol.md "Video"; the shared part is `TaoCallVideo.swift`, over the same engine.
Everything above holds.

- **A camera starts only by the person's own tap**: Video call, Answer with video, or the
  camera button. Nothing the broker, the room, a push, the invite or the peer says starts
  one.
- **Offered** when `server-info` lists `calls-video`, to a person, never to a bot. In a call
  the camera button is there once `caller_video` and `callee_video` are both true, and while
  a video call this device placed still rings; a device without a camera has none and
  watches. `"video": true` goes with every `POST /v1/calls` and `/answer`.
- **Placing.** The microphone's permission, then the camera's; without the camera's nothing
  is placed, and the alert offers a voice call, the settings, or nothing. The preview runs
  while the call rings; nothing is published before the other side is in the room and has
  said it can do video. When it answers without `callee_video` the camera is released, "…
  app can't do video" shows, and the call goes on with voice.
- **Ringing.** The sealed invite's `media` decides "Incoming video call", not the broker's. A
  plain Answer (CallKit has only that one) leaves the camera off; its button then needs no
  request, the token allows the camera already.
- **Voice becomes video.** Camera permission, `POST /v1/calls/{id}/video`; with
  `camera_granted` LiveKit's own word in the room is awaited for three seconds, without
  it, or when it does not come, this side leaves the room and joins with the token of the
  answer, the microphone first. The other side's camera stays off, and it reads "<name>
  turned the camera on.".
- **A peer that leaves the room** of a call where both can do video may only be joining
  again: "Connecting…" for up to eight seconds (`TaoCalls.peerReturnWindow`), while the
  broker is asked twice a second; its `ended` ends the call at once.
- **One owner of the camera** (`TaoCallCamera`). Its steps run one after another. It is
  released first on every way out — hang-up, the broker's end, a failure of the room or the
  camera, a freeze, a wipe, a deleted or changed account — before anything that waits for a
  network, and once more after the step that was under way. After a full reconnect LiveKit
  publishes the camera again by itself; nothing else is published meanwhile, since a second sender of
  the same track would get no frame encryption.
- **Held** (the capture stops, the other side sees the camera off, and it comes back only
  if the person had it on): behind the app lock, on a locked iPhone, in the background
  without picture in picture or where iOS gives no camera there, and when no call screen has been on show
  for 0.7 s.
- **What goes out**: VP8, 720p, 30 frames, at most 1.7 Mbit/s, one layer. Adaptive stream is
  on: a picture nobody draws is not sent.
- **Poor connection.** After five seconds of `ConnectionQuality.lost` on either side, or of
  this side's reconnect, the picture is blurred under "Poor connection: video is paused.".
- **iPhone.** CallKit's `hasVideo` follows the sealed invite and turns true with the first
  camera; on a cold launch the push rings by the call object's `media` until the invite is
  read. A picture sets the audio session to `.videoChat`, moves the sound from the
  earpiece to the speaker (never from a headset, and not back), keeps the screen awake and
  the proximity sensor off. Leaving the app starts picture in picture: the peer's picture, or
  its avatar.
- **Mac.** While there are pictures the call has a window of its own; closing it hangs up. The
  camera chosen in the devices menu and **Keep on Top** are kept on this Mac.
- **The call line** has the call object's last `media`; a video call's starts with 📹.
- `Client/TaoS/LayoutChecks/video_call_smoke.py` runs two engines with drawn cameras against a
  loopback broker and a real `livekit-server`; `accounts_smoke.py` beside it signs accounts out on two real
  brokers ("Several accounts").

### A call with a bot that talks

The shared parts are in `TaoCallAgent.swift`.

- **The agent.** The engine takes the call's data packets on topic `tao.call`
  (docs/protocol.md "Call data packets") from the room's delegate, opens each with the
  call key and the sender's identity, and keeps it only from the call's peer
  (`peer_account_id:…`) and only with a `seq` above the last one from that sender. The
  peer is an agent from its first `hello` or `state`; until then — and in every call
  with a person — the session has no agent and the call screen is the one above. The
  session keeps the agent's `state` (`listening`, `thinking`, `speaking`), the `turn`,
  the last `user` caption (what it heard), and the last `agent` caption (what it says)
  with `interrupted`; a new `user` caption clears what was said before it. Captions are
  trimmed and cut at 500 characters. Unknown types and fields change nothing.
- **Interrupt.** While the agent thinks or speaks, the person can cut it off (the Mac's
  state button, the iPhone's avatar, or the accessibility action "Interrupt"): the
  engine seals `{"seq":…,"type":"interrupt","turn":…}` with its own identity and
  publishes it, reliable, to the agent's identity on `tao.call`. The room keeps
  LiveKit's own encryption options as before; the sealed packet rides inside them.
- **What the bot shows.** A live `tao-silence-message` from the call's peer whose
  `in_call.call_id` is the current call's goes to the call screen as tiles, before it is
  appended to the chat like any message — but only once the call is answered
  (connecting or talking): nothing goes to the call screen while it still rings or rings
  out. One for another call, from anyone else, from history, or a self-sync copy is
  only a chat message. `in_call` next to `call` or
  `call_summary` is ignored. A message shown on the call screen while the app is
  active is read, as one in the open chat is; it raises no banner (it comes with
  `suppress` and no push).
- **Tiles** (§6.2), at most six a message, the rest counted as "+N more": each photo;
  each other attachment (the voice note first) as a file; each inline markdown image
  (an https one as a picture, a plain http one as a link — the picture is fetched only
  with link previews on, and only through the preview fetcher's guarded path: the
  address checked at every hop, no cookies, at most 5 MiB; otherwise the tile keeps its
  placeholder and a tap opens the link; on Android every remote one is a link, never
  fetched); each markdown link or bare
  URL (trailing punctuation is not the URL's) labelled by its text or host; then the
  text left after the images, with links reduced to their text, as a card — first line
  the title, three more lines, "…" when there is more, and the message's buttons. A
  text that is only links has no card. Taps and menus: a photo opens the media viewer
  (iPhone) or Quick Look (Mac), with Save Image, Copy and Share; a file opens Quick
  Look, with Share; a link opens the browser (the iPhone keeps the call in CallKit),
  with Copy Link and Share; a card opens a sheet with the whole text and its buttons
  (iPhone) or the chat at the message (Mac), with Copy. The Mac's menus also have
  **Show in Chat**, which opens the bot's chat at the message, highlighted.
- **The summary.** A message with `call_summary` keeps it (persisted with the message,
  `call_summary` in the snapshot) and shows as a card: "📞 Call summary · 3:24"
  ("📞 Call summary" without `duration_ms`), the markdown text, and "Shared during the
  call" with a chip for each listed id this chat has, labelled like its first tile;
  a tap opens the message in the chat, highlighted. Ids not found are left out; with
  none, the row is hidden. A malformed `call_summary` costs only itself.
- **Contacts.** `accepts_calls` is kept on the contact (`accepts_calls` in the Mac's
  snapshot, `acceptsCalls` in the iPhone's) from the roster and account lookups; a
  source that does not say (a bundle, an IAM, a card) keeps what was known.
- **Mini Apps.** A Mini App's button (`=>tao-mini-app:<id>`) is not on a tile or in the
  iPhone's card sheet: it opens in the chat, as there.

### Calls on Android

Voice and video calls, by the rules of "Calls" and "Video calls":
the same states, outcomes, timeouts and call lines. One `TaoCallEngine` for the process, under `TaoCallCenter`; each
account's repository is attached to it as a host, and a call belongs to the account it was placed from or came to.

- **Several accounts.** One call on the device. While any account has one, another account's caller hears `busy`, told
  by the account that was called — also when the two talk to each other from one phone — and the call button of any chat
  leads back to the call. With several accounts the other side's name carries the account, "Anna · Work": in the
  notification, on the call screen and in the strip over TaoS. The call ends when its own account leaves, is wiped,
  frozen or replaced, and for no other account; showing another account ends and hides nothing, and Show in Chat brings
  its own back. A call push rings in the account its `push_tag` names, and a tag nobody has rings nothing. One without a
  tag that could be for several is for the only one that knows the caller; else each looks into its inbox, and the
  one that finds the call rings.

- **The room.** LiveKit's Android SDK with the call key as its shared frame key (the same bytes and derivation as the
  Apple clients) and the data channel sealed as well. Nothing is subscribed by itself: only the call's peer, one
  microphone and one camera, each encrypted; every other track is unsubscribed at once and noted in Activity.
  - After a full reconnect LiveKit publishes the microphone and the camera again by itself, and publishing at that
    moment makes a second sender without encryption. Each of the two has one owner here that waits for LiveKit first,
    and a track gives neither sound nor picture until it is known to be published.
  - WebRTC starts a remote track enabled, and LiveKit lets a sound whose id the server never announced play for the
    three seconds it looks for it. So every incoming sound is switched off on its way from LiveKit's engine to its room
    (`TaoCallTrackGate`) until the call takes it, and the phone plays nothing of the room before the first one is taken.
  - LiveKit says nothing of a track that was published while this side was still connecting, so the room is looked at
    again once it is connected.
  - The room of a call nobody answered can go, or refuse the join, before this side has heard why (declined, busy, not
    answered). The camera, the microphone, the room and the service go at once; then the broker is asked, for at most
    three seconds, and only the call's line and the words on the ended screen wait for it. Without an answer it is
    `failed`; when the account has left meanwhile, nothing is written or sent.
- **Learning about calls.** The inbox poll, `GET /v1/calls` during a call, the live socket with `calls=1` while the app
  is in front, and the FCM push of kind `call`. A push rings at once, without its invite: the account is opened, a
  blocked caller, a frozen account and a ring past `ring_expires_at_ms` ring nothing, and the call is dropped when its invite
  does not come or does not open. Answer tapped before that waits for the invite.
- **Microphone and camera.** Neither opens without the person's own tap: Answer never turns a camera on, Answer with
  video and the camera button do. The permission is asked at that tap. A call is answered without the microphone too, with the
  notice of "Microphones". Each is closed on every way a call ends: hung up, declined, failed, the account frozen, wiped, removed or
  replaced.
- **The camera is held** while the call's screen is not shown at all, and behind the app lock; it comes back with the
  screen. In picture in picture it goes on.
- **The phone.** Every call is registered with Telecom (core-telecom), which gives it the headset's buttons, holds it for
  a cellular call and routes its sound. Telecom shows its calls to cars and watches, so it is told "TaoS" and never who
  calls. A device whose Telecom refuses still has the call, with the sound routed by the app. The call starts on a headset if there is
  one, else on the earpiece; the first picture moves it from the earpiece, and from nothing else, to the speaker. On the
  earpiece without pictures the screen goes dark at the ear.
- **The service** `TaoCallService` runs with the call: type `phoneCall`, with `microphone` once the call is taken and
  `camera` while the person's camera is on.
- **Privacy.** A call push carries the caller's name; with **Hide text in notifications** on, a caller this device does
  not know is shown by a short account id instead. On a locked phone whose settings hide what notifications say, the
  notification and the call screen name nobody. Behind the app lock the call screen has the call's buttons and no
  picture. `FLAG_SECURE` covers it, picture in picture included.
- **A bot that talks** (`TaoCallShown.kt`): as "A call with a bot that talks" has it for the iPhone — the captions, the
  tap that interrupts, the tiles, the summary's card and chips. During a call with a bot the inbox is read although TaoS
  itself is behind the call's screen. What the bot says and shows stays off the call's screen while the phone or the app
  is locked; a message that came then is unread, and still raises no notification.

### What the Walkie-Talkie shows

The iPhone's and Android's Walkie-Talkie (docs/client-ui.md §4.19 "Tiles"; macOS and
Windows have none) plays a voice note and reads text aloud while it is open. What else
arrives on its chat shows on it as the call screen's tiles ("A call with a bot that
talks" above), for a bot and a person alike:

- **Which messages.** One from the walkie's chat that arrives while it is open — live, or a
  stream the moment it is whole — and that has something to look at or press: a photo, an
  attachment that is not its voice note, an inline picture, a markdown link or bare URL,
  or buttons. Then all its tiles show, the card of its text included. Plain text and a
  voice note alone only sound, as before. Never our own message, a self-sync copy, history,
  a `quiet` message, a stream still being written, or a location.
- **The list.** The newest message on top; the last eight are kept and older ones leave
  the walkie (they stay in the chat). A second copy updates its tiles in place. The list
  starts empty when the walkie opens and is dropped when it closes.
- **Read state.** The message is in the chat as usual. Shown on the walkie while the app
  is in front, it counts as read, as one in the open chat does: the walkie sits over its
  open chat (on the iPhone also when it was opened from Contact Info).
- **Taps** open the item as the chat does: the media viewer for pictures, the file viewer
  (Quick Look, or the system on Android) for a file, the browser for a link, and the
  whole text with its buttons for a card; a button answers as in the chat.

## Deleting the account

Settings › Account offers **Delete Account…**. After a confirmation the client sends
`DELETE /v1/accounts/me` (docs/protocol.md "Deleting an account"). When the server
answers `200`, or `410` (the account is already gone), the client **leaves the
account on this device**:

- it removes the account keys from the Keychain (Android: its identity store), so a
  relaunch or a reinstall finds no identity;
- it discards everything it keeps for the account: contacts, messages and unread
  state, drafts, edits and staged attachments, pending outgoing messages, pins,
  Mini Apps, cached and offline-pinned files, the profile name and avatar, contact
  requests and the transfer code on the screen;
- it keeps what belongs to the device: the server URL, the device id and label, and
  audio and display preferences;
- it shows that the account is gone: iOS and Android return to the first onboarding
  page; the Mac, which creates its identity silently (M-APP-03), holds **no**
  account until the user creates or imports one (the snapshot remembers it, so a
  relaunch does not create one either).

Any other answer (offline, `5xx`, the `400` for the server admin's own account)
changes nothing on the device and shows the server's error.

A `410` from **any** signed request means the account was deleted elsewhere: from
another device of the same account, or by the server admin. The client leaves the
account the same way, at once, with the notice "This account was deleted." It
never registers an account again that the server answered `410` for: a new account
needs new keys (Create New Account) or another account's transfer.

Hermetic launches (demo, tests) never reach a server: Delete Account answers with
the usual "Network is disabled in demo and test launches." and changes nothing.

## Default contacts

The server's operator puts the server's bots into each account's roster
(docs/protocol.md "Default contacts"): the broker writes the roster entries and
accepted subscriptions itself, so to the client they are roster contacts like any
other. Nothing about them is announced — no request, no toast, no notification; they
simply are in the contact list after the next roster pull, and an existing contact
with the same account id shows its current name and avatar, since the roster
carries them.

Every client pulls `GET /v1/roster` on launch (after an invitation registration or a
transfer too) and again at least once every 24 hours while it runs: Apple clients when
they come to the front or on their sync loop once the last pull is a day old; Android
already pulls it every minute. A pull applies `removed` before anything else as
always. A roster contact's keys are taken as the roster gives them only where the
client pins none yet; a pinned key that differs is the usual key-change case, never
replaced silently.

## Technical accounts

A roster contact or looked-up account with `"technical": true` (docs/protocol.md
"Technical accounts") is the server's own machinery, not somebody to talk to. Clients
keep it, its keys and its subscription exactly as for any contact, and they:

- never list it among the contacts: not in Contacts, not in the pickers (new chat,
  forward, share a contact, add to a group), not in contact counts or the onboarding
  roster check, and not as a contact card's suggestion;
- show its chat in Chats only while that chat holds at least one message; a chat
  that has messages is an ordinary chat — it opens, is read, can be answered, pinned
  or muted, and its messages notify as any other — and once it holds none again
  (deleted, cleared) it leaves the list;
- keep its Mini Apps in the launchpad as before;
- never offer to remove it, block it or report it from a list it is not in; from its
  open chat the chat menu stays as for a bot.

The mark is read from the roster on every pull; an account that loses it is an ordinary
contact again. A client that does not know the field shows the account as before.

## System messages

What the server itself says to the account (docs/protocol.md "System messages"): a new
device joined it, its keys were reissued, a device is being erased or was removed, someone
came in by invitation (to the admin), the operator token was tried too often (to the admin),
the admin's announcement. Clients show them only when the broker lists `system-messages`,
plus the lines the client writes itself (the clock, below).

**The Server feed.** One more row in Chats, not a contact and not a chat with anybody:

- titled with the server's `name` from `GET /v1/server-info` and subtitled "Server"; its
  own icon (a server or shield symbol), never an avatar;
- it appears with its first message (server's or local) and sorts by its last message's
  time, like any chat; it cannot be deleted, archived, muted, pinned or searched as a contact;
- inside, each message is a line with its time, like a service line, not a bubble;
  `security` ones stand out (an accent or warning tint and a symbol). There is no composer,
  no Contact Info, no Block or Report, no call, reactions, replies, forwarding or selection —
  only reading and copying a line's text, and a tap on a line about a chat (`chat.muted`, `chat.unmuted`), which
  opens that chat when this device has it;
- unread: messages whose `id` is above `read_up_to_id`; opening the feed sends
  `PUT /v1/system-messages/read` with the newest `id` shown. The count is in the app badge
  and the feed row like a chat's unread count. Local lines are never unread.

**The words** come from `code` and `params` in the device's language (the table below).
A `code` the client does not know shows `text` as it came; `announcement` shows `text`.
`label` falls back to `device_id` when absent. `by` is `account` ("from another of your
devices") or `admin` ("by the server admin"). `chat.muted` is `system_chat_muted_until` with `until_ms` and
`system_chat_muted` with `forever`; `chat.unmuted` is `system_chat_unmuted`. Their chat is named as this device names
`chat_id` (the contact, the group's title, We), else by `name`, else by the first six characters of `chat_id`.

**Keeping up.** On start, and whenever the inbox's `system_revision` or a live socket's
`{"type": "system", "revision": N}` frame names a revision above the newest `id` the device
has, it reads `GET /v1/system-messages?after=<newest id>` (pages while `has_more`). A device
with none reads from 0. The live socket asks for the frame with `system=1` when the broker
lists the capability. Messages are kept in the local store under the same terms as the
history (its encryption, the wipe), with their `id`, so a restart does not read them again.

**Notifications.** A push of `kind` `system` (only `security` messages have one) shows
"Message from the server" (`push.system`) as the title's body until the client words it:
the iOS notification service extension reads the one message
(`GET /v1/system-messages?after=<system_id − 1>&limit=1`) and replaces the body with its
words; Android builds the notification after reading it, on the messages channel; macOS
notifies a `security` message that arrives while it runs. Tapping opens the Server feed.

**The clock** (docs/protocol.md "The device's clock"). On `400 {"error": "clock_skew",
"server_time": …}` the client keeps `offset = server_time − now` (in its settings), signs the
same request again with `now + offset` and a new nonce, once. Every later signature, every
new envelope's `sent_at`, and the transfer payload's `created_at` and ten-minute check use the
corrected clock. Each `GET /v1/server-info` that succeeds sets `offset` from its
`server_time`; under 30 s either way it is 0. While `|offset| ≥ 300` s the client adds a
**local** line `clock.skew` to the Server feed — at most once a day, never sent anywhere,
never synced, never unread — and the feed appears for it even with no server message yet.

| Id | English | Русский | Українська |
|---|---|---|---|
| `system_feed_subtitle` | Server | Сервер | Сервер |
| `push.system` | Message from the server | Сообщение от сервера | Повідомлення від сервера |
| `system_device_added` | A new device was connected to your account: %@. If it wasn't you, erase it in Settings › Devices. | К вашему аккаунту подключено новое устройство: %@. Если это не вы, сотрите его в «Настройки › Устройства». | До вашого акаунта підключено новий пристрій: %@. Якщо це не ви, зітріть його в «Налаштування › Пристрої». |
| `system_keys_rotated` | Your account's keys were reissued from %@. | Ключи вашего аккаунта перевыпущены с устройства %@. | Ключі вашого акаунта перевипущено з пристрою %@. |
| `system_device_wiped_account` | %@ is being erased, as ordered from another of your devices. | %@ стирается по команде с другого вашего устройства. | %@ стирається за командою з іншого вашого пристрою. |
| `system_device_wiped_admin` | %@ is being erased, as ordered by the server admin. | %@ стирается по команде администратора сервера. | %@ стирається за командою адміністратора сервера. |
| `system_device_signed_out` | %@ signed itself out of your account. If it wasn't you, check Settings › Devices. | %@: на этом устройстве вышли из вашего аккаунта. Если это были не вы, проверьте Настройки › Устройства. | %@: на цьому пристрої вийшли з вашого акаунта. Якщо це були не ви, перевірте Налаштування › Пристрої. |
| `system_device_removed` | The server admin removed %@ from your account. | Администратор сервера отключил %@ от вашего аккаунта. | Адміністратор сервера відключив %@ від вашого акаунта. |
| `system_device_signed_out` | %@ signed out of the account. | Устройство «%@» вышло из аккаунта. | Пристрій «%@» вийшов з акаунта. |
| `system_devices_forgotten` | Not used for a long time, so no longer among your devices: %@. A device comes back by itself when TaoS opens on it. | Давно не использовались и больше не числятся среди ваших устройств: %@. Устройство вернётся само, если открыть на нём TaoS. | Давно не використовувалися й більше не значаться серед ваших пристроїв: %@. Пристрій повернеться сам, якщо відкрити на ньому TaoS. |
| `system_account_joined` | %@ joined the server by invitation. | %@ присоединился к серверу по приглашению. | %@ приєднався до сервера за запрошенням. |
| `system_admin_token_failures` | The operator token was tried and refused %@ times in a minute. Token requests wait a minute; check who has the token. | Токен оператора за минуту ввели неверно %@ раз. Запросы с токеном ждут минуту; проверьте, у кого есть токен. | Токен оператора за хвилину введено неправильно %@ разів. Запити з токеном чекають хвилину; перевірте, у кого є токен. |
| `system_chat_muted_until` | The server admin muted the chat “%1$@” until %2$@. | Администратор сервера выключил звук чата «%1$@» до %2$@. | Адміністратор сервера вимкнув звук чату «%1$@» до %2$@. |
| `system_chat_muted` | The server admin muted the chat “%1$@”. | Администратор сервера выключил звук чата «%1$@». | Адміністратор сервера вимкнув звук чату «%1$@». |
| `system_chat_unmuted` | The server admin unmuted the chat “%1$@”. | Администратор сервера включил звук чата «%1$@». | Адміністратор сервера увімкнув звук чату «%1$@». |
| `system_clock_skew` | This device's clock is off by %@ minutes. TaoS corrected for it; set the time in the system settings. | Часы этого устройства отличаются на %@ мин. TaoS учёл это; поправьте время в настройках системы. | Годинник цього пристрою відрізняється на %@ хв. TaoS врахував це; виправте час у налаштуваннях системи. |

## Registration by invitation

A broker registers new accounts either for anyone or only by invitation
(docs/protocol.md "Invites"): `GET /v1/server-info` says
`"registration": "open"` or `"invite"`, and a broker that says nothing is open.
On an open broker every client behaves as before. Moving an account with its
transfer code or link never needs an invitation: `POST /v1/accounts` answers `409`
for an account the broker has, before any invitation rule, and every client
reads `409` as "registered".

**What a person brings.** An invitation arrives as one of three things, and every
invitation field takes all of them:

- the app link `taos://invite?server=<url>&code=<code>` (the server
  percent-encoded), which the landing page's **Open in TaoS** button opens and
  the OS hands to the app;
- the landing page's own link `<server>/invite/<code>`, pasted;
- the bare code (base62, 20 characters from this broker).

A link sets the server as well as the code; a bare code is for the server already
set. The server of a link must be `https` (plain `http` only for this machine or
the Android emulator's host, the development stack), so a link cannot point the
app at a server in the clear. The field keeps only the code and shows the server
it will use ("Server: <host>"), so the person sees where the account will live
before anything is created.

**Checking a code.** Before a code is spent, the client asks
`GET /v1/invites/{code}` on that server: `valid: false` shows "This invitation
doesn't work: it may have expired, been used up or been revoked. Ask for a new
one." and creates nothing; a `429` asks to try again in a minute.

**Registering.** The code goes in `invite_code` beside the signed registration
(it is outside the signature). Apple clients keep it in the snapshot
(`pending_invite_code`) until the broker has the account, because they send
`POST /v1/accounts` again on every sync; Android creates the account in one
request and keeps nothing. The broker's two refusals are shown as they are meant:

| `403` error | Message |
| --- | --- |
| `invite_required` | "This server creates accounts by invitation only. Enter the code from your invitation." |
| `invite_invalid` | "This invitation doesn't work: it may have expired, been used up or been revoked. Ask for a new one." |

After an `invite_invalid` the code is dropped: the next try needs another. A
refusal is believed only after a signed `GET /v1/accounts/{me}` finds no account
(`account not found`): a broker that put its invitation rule before `409` must
not take an account that exists for one that does not.

**The inviter is already a contact.** An invitation the admin made makes the admin
and the new account each other's contacts at registration (docs/protocol.md "The
invitation's creator"): the roster pull that follows registering finds the admin as
an ordinary person contact with an accepted subscription, exactly like a
[default contact](#default-contacts), so either can write first without a request.
What the clients do about it:

- **The newcomer's onboarding is not cut short.** Its first roster is never empty,
  so "a roster with people in it ends onboarding" holds only for an account that
  arrived by a transfer (client-ui.md §4.1 ②). An account made here by an
  invitation still walks Your Profile (its name) and Add Your People, whatever its
  roster holds; Saved Messages and We never count as people either.
- **The admin sees the newcomer at once.** Every `account.joined` system message
  (with or without `"contact_added": true`) that a client reads makes it pull
  `GET /v1/roster` right away, so the new contact is in Chats without a restart or
  the daily pull. A pull is idempotent; the session's first read of the feed needs
  none of its own (the startup sequence pulls the roster anyway).
- **No stand-in becomes the admin's name for the newcomer** ("Placeholder names"
  under "Roster Sync"): a newcomer who has not named themselves yet is shown as
  "Contact …" until their profile name arrives — by their IAM, sent to every
  contact when they save Your Profile, or the next roster pull.
- **"An account with chats"** (below, `taos://invite` links) is one that holds a
  message in some chat (Saved Messages included), belongs to a group, or has
  history on disk not yet read. Contacts alone are no chats: the inviter, like a
  default contact, does not keep a fresh account from taking another invitation.

**Per client** (docs/client-ui.md §4.1, §4.2, §4.22.1). No client has a server
before an invitation or a transfer brings one ("The server's address"), so the first
run starts at **I Have an Invitation** / **Transfer from Another Device**, and an
invitation is taken as a link or a Baukode; a bare code works only where a server is
already set — an account here whose registration the broker refused.

- **iOS.** ① offers **I Have an Invitation** (→ ①a) and **Transfer from Another
  Device** (→ ②); there is no Create New Account. ①a **Invitation** takes a scanned
  Baukode or a pasted link, shows "Server: <host>" from it, and Continue checks the code
  on that server; the account's keys are made only once the code checked out, with
  the code already in place for their first registration. A refusal later — at ③'s
  Continue or in any sync — brings onboarding back to ①a for that account, where a
  bare code is taken for the server already set; a good code then returns to ③ and
  registers at once.
- **macOS.** The Mac no longer makes an identity silently (M-APP-03 is retired): with
  no account its window shows the first run. **I Have an Invitation** opens **Join by
  Invitation** (a pasted link, or a Baukode from an image or file); Join checks the code,
  then makes the identity, sets the server and registers with the code. **Transfer
  from Another Device** opens the transfer import. A refusal of an existing account's
  registration still opens Join by Invitation once, where a bare code is taken; No Chat
  Selected offers **Enter Invitation…** while the refusal stands.
- **Android.** The first run asks **I have an invitation** (a scanned Baukode or a pasted
  link) or **Transfer from another device**. Your Profile has no Server field: it
  shows the server the invitation named and an **Invitation code** field only for a
  refused account. Continue checks the code, then creates the account with it.
- **Windows** offers the same two ways. **I Have an Invitation** opens **Invitation**:
  a pasted link (Paste) or a Baukode for the camera (**Scan Baukode**), "Server: <host>" from it,
  and the profile name; Continue checks the code on that server, makes the keys and
  registers with the code, and the account then comes in as a transfer does, server
  included. A bare code shows `invite_need_link` (there is never a refused account to
  take one). **Transfer from Another Device** opens the transfer link field, Import Baukode
  image… and Scan Baukode. With an account here (Settings › Connect another account…) only
  the transfer is offered. Moving an existing account with a transfer link still needs
  no invitation.

**`taos://invite` links.** All four clients register the `taos` scheme
(Android: the `invite` host in the `VIEW` filter; Windows: per-user desktop
activation with a single-instance router). A link opened where no
account lives yet — or one the broker refused, or one still in onboarding without
a conversation — opens the invitation page or sheet with the server and code
filled in; nothing is registered until the person confirms. Where an account with
chats lives, the link says "This iPhone/Mac/phone already has an account. An
invitation is for creating a new one." and changes nothing; a link for another
server is never allowed to move such an account. An invitation link pasted or
scanned where a contact link is expected says it is an invitation instead of
looking for a contact bundle with its code. Windows routes invitation, transfer,
contact-bundle and safety-code links through the same explicit confirmation
flows as pasted links and scans; an invitation never changes an existing
account's server.

**Universal links and app links are deferred.** Opening `<server>/invite/<code>`
straight in the app would need the broker to serve
`/.well-known/apple-app-site-association` and `/.well-known/assetlinks.json`, an
Associated Domains entitlement on the App ID (which the API-key TestFlight
archive cannot register), and it would only ever work for one fixed domain, not
for every broker. The landing page's button to the `taos://` link, and the
fields that take a pasted https link, cover the same ground without them.

## The server's address

No client has a built-in server (docs/protocol.md "The broker's public address"). A
device learns its server from:

1. an invitation: `taos://invite?server=<url>&code=<code>` (a Baukode, a link, the landing
   page's button) or `https://<server>/invite/<code>`, pasted or scanned;
2. a transfer: the payload's `server_url` (docs/protocol.md "Account Transfer QR");
3. afterwards, the broker itself: `public_url` in `GET /v1/server-info`.

- **What an address is.** An `https://` origin: scheme, host and an optional port.
  `http://` only for `localhost`, `127.0.0.1`, `[::1]` and the Android emulator's
  `10.0.2.2`, in debug builds. Addresses are compared normalized: lowercase scheme and
  host, no default port, no trailing `/`. An invitation for anything else shows
  `invite_https_only`. Windows has one build for everything and takes `http://` on this
  machine's own `localhost`, `127.0.0.1` and `[::1]` in it (its tray check runs the
  release build against a loopback broker, and loopback never leaves the PC); it never
  takes `10.0.2.2`, which means nothing on a PC.
- **No server field.** The first run offers two ways and nothing else: **I Have an
  Invitation** and **Transfer from Another Device** (client-ui.md §4.22.1). The manual
  server field goes from macOS Settings › Advanced, from Android's Your Profile and
  from the Windows onboarding; every client still shows its server, read-only (Server
  Info, Connection & Activity).
- **A bare invitation code** is taken only where a server is already set: an account
  here whose registration the broker refused ("Registration by invitation").
  Anywhere else it shows `invite_need_link`. Windows registers inside the invitation
  dialog, before anything is kept, so it never holds a refused account and a bare code
  always shows `invite_need_link` there.
- **Following `public_url`** (startup step 1a, and whenever the client reads
  `server-info` anyway). When the broker names a valid address other than the stored
  one:
  1. `GET <new>/v1/server-info` must answer and name the same `public_url`;
  2. a signed `GET <new>/v1/accounts/{own account id}` must answer `200`, so the new
     address is the same broker and knows this account;
  3. local state keyed by the address moves to the new key before anything uses it —
     Apple: the encrypted-file cache scope (`TaoRemoteFileCache.scope`), the
     history-account partitions and the file-vault journal; Android and Windows: the
     `TaoStoreScope` databases and blob directories, and the file-vault journals, whose
     sealed files are bound to their names and are sealed anew under the new ones
     (Windows also moves `account-profiles/<scope>.json` and `avatar-videos/<scope>`) —
     so nothing downloads again and no history is lost; a move that fails half-way puts
     back what it had moved;
  4. the new address is stored, the live socket reconnects there, and the Activity
     log says `server_moved`.

  If step 1 or 2 fails, the client stays, logs it once and tries again at the next
  startup. A broker without `public_url` is never followed. Push tokens need nothing:
  it is the same broker.
- **Transfer.** The exporting device writes its current address into the payload's
  `server_url`; the importer takes the account and its address together. Moving the
  account here to another server asks first (`transfer_other_server_*`), as replacing
  another account, other keys for this one, or a link opened on a device with no
  account do (docs/protocol.md "Account Transfer QR", "Confirmation"). A payload
  without `server_url` — or a reissued account's without its `key_chain` — shows
  `transfer_no_server`.
- **Existing installs** (one step, at the first launch of this version). An address
  the install has stored is kept. An install with an account but no stored address —
  Android's and Windows' old builds relied on a built-in default — writes
  that default once. The address is a setting of the publisher's own build and empty in every
  other (`taoFormerServer`, `TAO_FORMER_SERVER_URL`, `TAO_LEGACY_SERVER_HOST`), where the step does nothing. An install without an account stores nothing and shows the first run.
  The Apple apps always stored their address in the snapshot, so there the step applies
  only to an identity that outlived both its snapshot and its push context (an iPhone
  reinstall keeps the Keychain); `TaoServerAddress.legacyDefault` is the literal.
- **Invitation links name an origin.** `<server>/invite/<code>` is taken only with the
  code right under the origin: a broker runs at the root of its host, so a link with a
  path before `/invite` is not an invitation link.
- **Apple, as built.** The macOS first run's **Transfer from Another Device** opens
  Settings › Account, where the import of client-ui.md §4.18 is; Settings › Advanced
  shows the server read-only with a copy button.

## Local store encryption

Whoever copies the app's files — a backup, a file-system dump, the disk of a stolen
laptop — must find only ciphertext. One random **store key** per install (32 bytes;
per install, not per account) seals everything a client keeps that holds message
content or decrypted bytes. The key lives where the platform keeps device-only secrets,
never in a backup, and is read once per process and kept in memory.

**Sealed format v1, all four clients.** A sealed value is `"TSL1"` (4 ASCII bytes) ‖ a
12-byte random nonce ‖ the AES-256-GCM ciphertext ‖ the 16-byte tag, with AAD the
UTF-8 label `taos-local:v1:<purpose>`. The purpose names what the value is:
`snapshot/metadata`, `snapshot/messages`, `snapshot/state`, `attachment/<id>`,
`history-account/<scope>`, `file-vault/<scope>`, `notification-directory`,
`share/<uuid>/<name>`, `live-location/<account>`, `db/<table>.<column>`; so one sealed value cannot be passed
off as another. A file holds one sealed value (extension `.tsl`); a database column
holds `TSL1.` + base64url(nonce ‖ ciphertext ‖ tag) — on Android the sealed bytes
themselves, a BLOB, since the text form grows a value by a third and a `tao.db` row with
inline photos would no longer fit SQLite's 2 MB cursor window. Every write takes a new nonce. A
shared vector (`Bot/tests/envelope_vectors.json`, `local_store`: a key, then per case the
nonce, purpose, plaintext, the sealed file bytes and the column form) keeps Swift, Kotlin and C# byte-identical.

| | iOS | macOS | Android | Windows |
|---|---|---|---|---|
| Store key | Keychain `team.oranges.taos.local-store` / `primary`, `AfterFirstUnlockThisDeviceOnly`, in the access group `$(AppIdentifierPrefix)$(TAO_KEYCHAIN_GROUP)` | Keychain item of the same name in the data protection keychain ("The Mac's Keychain" below) | 32 random bytes wrapped by the Keystore AES-256-GCM key `tao_local_store` (no user authentication: background sync decrypts), stored as `wrapped_key` in `SharedPreferences("tao_local_store")` | 32 random bytes under DPAPI for the current user (`ProtectedData.Protect`, entropy `taos-local:v1`, `DataProtectionScope.CurrentUser`) in `LocalState\local-store.key` |
| Account keys | moved into the same access group, so the notification extension can erase them | moved to the data protection keychain, a copy left in the login keychain | unchanged | unchanged (Credential Vault) |
| Sealed | the snapshot (out of `UserDefaults` into files), attachments, history-account archives, the file-vault journal; in the App Group the notification directory and the share inbox | `client-state.json` → `client-state.tsl`, attachments, history-account archives, the file-vault journal | the content columns below, the file-vault ledgers (`files/file-vault/<name>.tsl`, were `.json`; purpose `file-vault/<name>`), any file kept beyond its use | the content columns of its SQLite and the file-vault intake and journals (below); decrypted copies handed to other apps live only in `TempState`, emptied at every start and hourly |
| Backups | `isExcludedFromBackup` on `Application Support/TaoS` and on the App Group's `TaoS` and `SharedInbox` | `isExcludedFromBackup` on `Application Support/TaoS` (Time Machine) | none already: `allowBackup="false"` and extraction rules that exclude everything — kept | none needed: Windows backs up no `%LOCALAPPDATA%` by default |

Windows takes DPAPI rather than the Credential Vault that holds the account keys
because a Credential Vault entry may roam with a Microsoft account, while a DPAPI
current-user blob opens only for this Windows user on this machine.

**Apple.**
- Every Keychain query on iOS names its access group. The three iOS targets —
  `TaoSiOS`, `TaoSiOSNotificationService`, `TaoSiOSShare` — get `keychain-access-groups`
  = `$(AppIdentifierPrefix)$(TAO_KEYCHAIN_GROUP)`. The team's provisioning
  profiles already allow `<TeamID>.*`, so nothing is registered in the developer portal
  (unlike App Groups, which the API-key archive cannot register). Each target's Info.plist
  carries the same value as `TaoKeychainAccessGroup` (expanded at build time), which is how
  the code names the group; the app's own group (`<prefix><bundle id>`) is
  named only to move the identity out of it.
- iOS items in the group: the identity (`team.oranges.taos.identity`), the store key
  (`team.oranges.taos.local-store`) and the **push context**
  (`team.oranges.taos.push-context`: `{"server_url", "account_id", "device_id"}`), which
  the app rewrites whenever one of them changes, so the extension can sign a request. The
  Mac keeps a push context too, beside its identity: on both platforms a rebuild (the
  table below) takes the server and the device id from it, so the device stays the same
  device.
- **The Mac's Keychain** (`TaoMacKeychain.swift`). The identity,
  the store key and the push context live in the data protection keychain
  (`kSecUseDataProtectionKeychain`), which only the app's own signature opens; its group is
  the application identifier, so no entitlement is added. Builds before it kept them in the
  login keychain, a file. An item found only there is copied at the first read, and the
  login keychain's copy **stays and is written with every change** for three releases, so
  an earlier build can be started again with the current keys; until it goes, a program the
  owner lets into the login keychain can still read them there. Rules: when both hold a
  different value, the later written one wins (an earlier build wrote it); an item is
  missing only when both keychains say so, and when one cannot answer and the other has
  nothing, the answer is "cannot say", since a missing identity erases the local data;
  deleting clears both. A build signed without a team has no data protection keychain and
  uses the login keychain alone. Every query names its keychain: one that does not reaches both.
- iOS files, in the app's container: `Application Support/TaoS/state/metadata.tsl` and
  `state/messages.tsl` replace the `UserDefaults` keys `TaoIOSClientMetadataSnapshot`,
  `TaoIOSClientMessageSnapshot` and the legacy `TaoIOSClientSnapshot`. Both platforms:
  `attachments/<id>.tsl` (was `attachments/<id>`), `history-accounts/<scope>.tsl` and
  `file-vault/<scope>.tsl` (were `.json`; the vault's device state is
  `file-vault/device-<scope>.tsl`, purpose `file-vault/device-<scope>`). Not sealed but excluded from backup with the
  rest: `encrypted-file-cache/` (ciphertext already; its keys live in the sealed
  snapshot) and `avatar-videos/` (public profile data).
- `UserDefaults` keeps only preferences and flags: onboarding, the left-account reason,
  answered secret-request ids, the wipe marker. No message content, no names.
- The App Group container (iOS) holds the **notification directory**
  `TaoS/notification-directory.tsl` — `{"contacts": {"<account id>": {"name",
  "signing_public_key", "bot"}}, "we_members": {…}, "link_previews"}`, the names this
  device shows, the keys it pinned, which contacts are bots and whether link previews
  are on, rewritten by the app when they change — and the share inbox. The Share
  extension gathers what it is given in its own temporary folder, seals each file into
  `SharedInbox/<uuid>/<name>.tsl` (`share/<uuid>/<name>`) and the manifest last
  (`manifest.json.tsl`, `share/<uuid>/manifest.json`), and deletes its plaintext; the app
  opens a file into its own temporary folder only to stage it. A file of any size is
  sealed in pieces — the same AES-GCM stream, byte for byte the one-shot value — since an
  extension has about 120 MB of memory. With no store key (no account yet, or erased) the
  extension takes nothing and shows its existing "TaoS cannot take this here: open TaoS
  once, then try again." The extension never makes a store key; only the app's launch
  does.
- **Decrypted temporary files**. The copies made for Quick
  Look, Share, Open With and the video player (`TaoSAttachments`, `TaoSVideoPlayback`) are
  deleted when the last viewer, player, Quick Look panel or share sheet closes, and on iOS
  when the app goes to the background with none of them open; a file handed to something
  that reads it later — the pasteboard, another app through Open With or a share service —
  stays until the next launch. Every launch empties the folders. On the **iPhone** they and
  the outgoing staging copies (`TaoSPickedMovies`, `TaoSDroppedItems`) live in the App
  Group's `TaoSTemp`, so the notification extension's wipe removes them too, in folders
  with complete file protection, written with `.completeFileProtection` (unreadable while
  the phone is locked); an older build's copies straight in `tmp` are purged at launch. The
  **Mac** keeps them in `tmp` (`TaoSAttachments/<bundle id>`) and also empties them when
  TaoS quits. A hermetic launch keeps its own in its own `tmp`.
- **Live locations** (iOS): the shares this iPhone runs (ids, times, the last stop's
  point) are a sealed file per account, `Application Support/TaoS/live-locations/<sha-256
  of the account id>.tsl`, purpose `live-location/<account>`; the plaintext `UserDefaults`
  key `TaoIOSLiveLocationShares.<account>` of earlier builds is read once, sealed and
  deleted. With no store key (a phone not unlocked since it started) nothing is kept in
  the clear.
- **API requests** go through one ephemeral `URLSession` (`TaoAPISession`): no URL cache,
  no cookies, and a signed request never follows a redirect — a `3xx` is the answer, so
  the signature and the body never reach another host or path. The notification
  extension's fetches and the wipe acknowledgement use it too.
- **A damaged identity item** — there, but it does not decode — is an error, never "no
  account": the launch stops as for a Keychain that cannot answer (nothing erased,
  converted or saved; the status line says so), so it never reaches the third row of
  the table below.

**Android.** The sealed columns of `tao.db` and of every scoped database with its
schema: `messages.text`, `attachments_json`, `attachment_metadata_json`,
`contact_card_json`, `location_json`, `forwarded_from_json`, `secret_request_json`;
`outbox.text`, `outbox.payload_json`; `retained_message_edits.text`; `composers.text`,
`pre_edit_text`, `staged_json`; `chat_metadata.pins_json`, `banner_json` (a chat's pins and a
bot's banner as the server last had them; Clear Local History takes them). Names, ids, times and states stay plain, the sender's "no link preview" among them. No SQL statement
filters, orders or searches by a sealed column (search already runs over decrypted rows
in memory). After the conversion the database file is rewritten (`VACUUM`) and its
write-ahead log emptied, so the replaced plaintext does not linger in free pages.
`cacheDir/attachment-open`, the files handed to other apps (which must be plain): while the
app is away, files older than 10 minutes go (another sweep 10 minutes later if the process
lives), on return those older than 60 seconds, and all of them at every start, at sign-out
and at account deletion; the video viewer's file is kept while its page is open and deleted
when it closes. A file handed to another app is not deleted the moment TaoS leaves, since
Android apps read shared files when they choose. Live-location shares are sealed
(`live-location/<account>`, key `sealed.<account>` in `SharedPreferences("tao_live_locations")`),
migrated once from the plaintext `shares.<account>`. An identity that fails to load while
keys are stored is the error screen `account_unreadable_*` with Try Again, the app lock
counting it as an account; nothing is erased. The `camera`,
`video-send` and `voice` staging files are deleted after sending or cancelling and at
every start; `filesDir/encrypted-files` is ciphertext already.

**Windows.** The same rule over its own SQLite schema, in every account database
(`tao.db` or `tao-<scope>.db`): `messages.text` and `envelope_json`;
`message_attachments.filename`, `data`, `description`, `blob_json`, `media_json`; every
column of `message_contact_cards` but `message_id`; `message_locations.location_json`;
`message_forwards.author_json`; `message_secret_requests.prompt`, `placeholder`;
`message_button_replies.title`, `chat_text`, `message_text`; `outbox.envelope_json`;
`retained_message_controls.text`; `chat_drafts.payload_json`; `thread_drafts.text`; `we_state.value` (the We
queue keeps plaintext payloads there). Two SQL functions registered on every
connection, `tsl_seal('<table>.<column>', value)` and `tsl_open(…)`, seal and open them,
so a stream still appends in one statement. `PRAGMA user_version` 1 is the sealed schema
step, and the row `check` of the table `local_store` (purpose `db/local_store.check`)
proves at every open that the database opens with this key. Names, ids, reactions,
times and states stay plain, and so do `contact_profiles` (the public profile) and the
tombstone envelopes of `pending_deletions` (ciphertext already). The file-vault intake
and journals hold file keys: `file-vault/<scope>/preference.tsl` and `<vault>.tsl`
(purposes `file-vault/<scope>/preference` and `file-vault/<scope>/<vault>`), replacing
the `.json` files; the ON/OFF intent `desired.json` stays plain. Not sealed:
`encrypted-files/` (ciphertext already; its keys live in the sealed columns),
`avatar-videos/` and `account-profiles/` (the public profile). The decrypted copies the
client hands to other apps — Open, Copy, voice playback — must be plain: they live only
in the temporary folder (`TempState`), which is emptied at every start and swept of
files older than an hour while the client runs. The key is DPAPI under
`CryptProtectData` without UI, which is what `ProtectedData.Protect` does for
`CurrentUser`.

**Migration — once, at the first launch of this version.** There is no compatibility
layer: the old formats are read only to convert them.

1. Make the store key if there is none (iOS: in the shared group).
2. iOS: move the identity item from the app's own group to the shared group — write,
   read back, then delete the old item.
3. Seal each plaintext store, read the sealed copy back, then delete the plaintext:
   `UserDefaults` keys removed, files deleted, database rows rewritten in one
   transaction (Android: `tao.db` version 16; Windows: `user_version` 1, then `VACUUM` so
   no plaintext stays in free pages).
4. Set the backup exclusions — at every launch, it is cheap.

Each step can run again: a crash leaves the plaintext or a verified sealed copy, never
neither, and the next launch finishes. Plaintext found later in an old place is
converted the same way. While a large store converts, the launch shows its ordinary
loading state, with `local_store_migrating` under it after a second. Apple: the state,
the archives and the journals convert before the snapshot is read (they are small);
attachments, which may be many, convert in the background and each on its first use, so
the launch never waits for them, and the status line (the Activity log) says
`local_store_migrating` when that takes more than a second.

A Keychain that cannot answer — before the device's first unlock, when a background push
starts the app — is never taken for a missing key: nothing is converted, deleted or
made, and nothing is saved until the next launch.

**When a key is missing or wrong:**

| Account keys | Store key | The client |
|---|---|---|
| present | present, the data opens | carries on |
| present | missing, or a sealed value fails its tag | deletes the sealed data, makes a new store key and rebuilds from the server as Clear Local History does (roster, then history); pending outgoing messages and drafts, which were only local, are lost; the Activity log says `local_store_rebuilt` |
| missing | any | erases all local data as a wipe does ("Remote wipe") and the store key; then the wiped screen if the wipe marker is there, else the first run |

On the Apple clients the third row needs more than a missing identity: see
["When an identity is missing"](#when-an-identity-is-missing).

The third row is the wipe: the notification extension deleted both keys, or the
Keychain was reset. It applies when the local state belongs to an account (its
`history_owner_account_id`), or cannot be read at all; a state no account owns — a device
before its first account, a pending invitation, the device left by a deleted account —
stays. The second row is decided at launch on the state file(s): when they open, the key
is right, and one attachment or archive whose tag fails later counts as missing (its
bytes come again from the server) rather than as a rebuild.

**Windows** keeps one store key for its several account databases (one per account and
server). A database that does not open — its check value fails, or a sealed value failed
its tag while the client ran, which leaves `<database>.unreadable` beside it — is
deleted and made again under the key that loaded, so the other accounts' databases on
the PC stay; only DPAPI refusing `local-store.key` (another Windows user or machine, a
password reset that lost the user's DPAPI master key) makes a new key, and then each
sealed database rebuilds as it is opened. A sealed file-vault file that does not open
is deleted and its journal starts again from the backfill. Windows has no Activity log:
`local_store_rebuilt` is the status line once the rebuilding sync ends, and
`local_store_migrating` shows centred under a progress ring after a second of
converting. No account at launch — no `account-id` in `LocalSettings`, or its Credential
Vault entry gone, which also drops the record — erases the account databases, the
sealed and cached files (`file-vault/`, `encrypted-files/`, `avatar-videos/`,
`account-profiles/`), the store key and `TempState`; device preferences stay, and a
remote wipe clears them itself ("Remote wipe"). Then the first run.

## Account spaces

Everything one account keeps on a device is its **space**: its keys, store key, files,
settings, device id, push tag, and what the client knows of its server (clock offset,
capabilities, revisions). Every client has the spaces and up to five accounts ("Several
accounts" below) since December 2026. Themes,
text size, sounds and the app lock are the device's.

**In code** (`TaoAccountRegistry.swift`, `TaoAccountScope.swift`, `TaoAppScope.swift`). A
model is made with a `TaoAppScope`, which holds the space's stores; nothing that belongs
to an account is static, and a test looks for such statics. The notification extension
makes the smaller `TaoAccountScope`. `TaoAccountPlaces` says where a process keeps its
spaces: `system()` in the app and the extensions, `hermetic()` (keys in memory, nothing
kept) in a demo and a self-test.

**The registry**, `accounts.tsl` in the `TaoS` folder (iOS: the App Group's), purpose
`accounts`, is sealed with a key of its own (`team.oranges.taos.accounts` / `primary`), so
it opens when a space is erased: `{"version": 1, "active": "<slot>", "spaces": [{"slot",
"server_url", "account_id", "device_id", "push_tag", "order"}]}`. The app writes it when
one of the values changes; the extension only reads it, except in a wipe. Optional fields of a
space: `name` (as its server knows it), `local_name` (the person's own), `lock_interval` and
`lock_exempt` ("App lock"), `tagged` (its server took the push tag); of the file: `erased`, the
names of accounts that an order erased, until the app has said so.

**A slot** names the space's keys, folders and settings, so none of them shows a server or
an account. The first space is `primary`, any other sixteen random characters:

| | `primary` | another slot |
|---|---|---|
| Keychain | the items of "Local store encryption", account name `primary` | the same services, account name = slot |
| Files | the folders of "Local store encryption" | `spaces/<slot>/` in the same roots, the same layout inside |
| Settings | the names of today | `<name>.<slot>` |

**The account of an earlier build stays where it is** and becomes `primary`. The first
launch reads, and writes one new file, the registry. Nothing is moved, renamed or sealed
again, and an earlier build still opens the account. When the identity or the store key
cannot be read, nothing is written and the next launch tries again. When only the registry
cannot be read or written, the account opens as usual, the push token is registered without a
tag, and the registry is left as it is. An earlier build knows no registry: if it changed
the account in `primary` meanwhile, the identity counts and the entry is corrected, with a new
tag; if the account left on purpose, the entry goes.

### When an identity is missing

"No identity, so erase" (the third row in "Local store encryption") holds only when all of
these do:

- the keychain answered, and the answer was "not there". A locked or refusing keychain is no
  answer, nor is a Mac build signed without the data protection keychain that finds nothing
  in the login keychain;
- there is no registry file, readable or not;
- no other slot holds an identity, and the keychain could say so.

A wipe marker ("Remote wipe") erases in any case. Otherwise the space is **damaged**:
nothing is erased, saved, sent or made, the client shows the screen of
[client-ui.md](client-ui.md) §4.22.16, and an identity that comes back opens everything as
it was. While the keys cannot be read or the space is damaged, no new account can be made
or accepted over it.

Erasing a space — a wipe, a removal, a deleted account — takes its registry entry **first**,
then its keys, then its files, and leaves every other space's. What belongs to no space
(`tmp`, caches, cookies, the settings, the app lock's time) goes with the last one.

**Whether it is the last one is asked once, before anything is deleted**, and the answer goes with every
step (`TaoAccountScope.mayHaveOtherAccounts()`): another account is here when the registry names it or the
keychain holds its identity. A registry that is missing or does not open leaves the answer to the
keychain and the folders under `spaces/`, and a keychain that does not answer rules nothing out. What lies on disk is
never the proof that nobody else is here: an account just added has no files yet, or none in the App Group.
While another account is known or cannot be ruled out, `accounts.tsl` stays, no wipe marker is written, and what
belongs to no space stays. An erase that was cut short is finished by the next launch: files and store keys of a space with neither
an entry nor an identity go.

### Pushes

With the server's capability `push-tags` ([protocol.md](protocol.md#push-tags)) the client
registers its push token, and iOS its VoIP token, with the space's `push_tag`, 16 random
bytes in base64url. The tag stays the same while the account does, whatever its server
address or device id, and is new for a new account. The token is sent again when the
account, the device id, the server address or the tag changed since it was last taken.

A push goes to the space of its tag. A tag that no space has was sent to an account that
left: nothing is shown, a tap only opens the app, and a VoIP push is reported to CallKit
and ended at once, as iOS requires. A push without a tag, or with a registry that does not
open, is the only space's; with several, "Several accounts" below. A wipe order is matched by its
device id whatever the tag.

### Several accounts

macOS and iOS (`TaoAccountsHost.swift`). A device holds up to **five** accounts
(`TaoAccountRegistry.limit`), on one server or on several. One model runs per space, each with its
own session, queue, back-off and errors, so a dead server delays nobody else. The interface shows
one of them; the switcher is client-ui.md §4.22.17.

- **Receiving.** All accounts do. The one on screen polls every 1.5 s, the others every 5 s in front; in the
  background each lives by its pushes, as one account does. An account that is not on screen is for its
  chats what an app in the background is: nothing it receives counts as read.
- **Add Account** is the first run, in a new space, with Cancel. The space joins the registry when it
  has an account; cancelled, or ended with the process, it leaves nothing (the next launch sweeps
  store keys and folders no account owns, only when the registry opens and the keychain answers).
- **An invitation and a transfer are one more account**, whether scanned, opened as a link or pasted; none
  replaces the account that is here. A transfer of an account the device holds opens that account, which asks
  about other keys or another server as before.
- **A contact link** `taos://contact-bundle/<code>?server=<origin>` goes to the account on that server;
  with none there the client says `link_other_server`. Without `server`, which is what every client makes today,
  one account takes it and several are asked about (`choose_account`): the code is never tried on a server
  it may not be for. A contact's Baukode also brings its server's mark (docs/protocol.md "Baukode"): only the
  accounts whose server has that mark count, and with none the client says `baukode_other_server`. A safety code goes to the account it names.
- **Notifications.** The tag names the account ("Pushes"). A push without one, with several accounts: a wipe
  by its device id; a message by the accounts whose server did not take a tag, and of those the
  only one that knows the chat or the sender; otherwise the neutral "New message", whose tap only opens the
  app. With several accounts the account's name stands in the subtitle, before the author in We and
  groups ("Work · Anna"); on the Mac, which has no extension, only in notifications the app adds itself. Threads
  and local ids of another space than `primary` start with its slot (`taos-<slot>-<chat>`), so
  one contact in two accounts is two conversations. A tap switches the account and opens the chat; Reply and Mark as
  Read act in their account without switching. The space a notification names in `taos_slot` counts only for one
  the app added: a push is its server's word. Reading a chat or leaving an account removes that space's notifications only.
- **The badge** is the sum. A frozen or damaged account counts nothing.
- **Calls.** One on the device: while any account has a call, another account's caller hears `busy`, told by the
  account that was called, and no account places one: the call buttons are off. The caller's name carries the
  account ("Anna · Work"). The call belongs to its account, not to the one shown: its card, screen, window, preview,
  picture in picture and camera are that account's (`TaoAccountsHost.callModel`), another account shown neither
  ends, mutes nor hides it, and it ends, the camera first, when its own account is erased, frozen, signed out,
  deleted or replaced, and with no other. The app lock and the background hold the camera of whichever account
  has the call.
- **Leaving.** An erase order, a deletion and a sign-out each erase **their account's space only**; no other
  space loses a byte. An order against one of several shows no erased screen and writes no wipe marker (to a
  launch the marker says that all may go): the client says `space_erased`. After any leave the next account in
  order is shown. With the last one everything is as it was with one account.
- A frozen account, a damaged space and every other screen that covers an account leave the switcher in reach.

### Signing out

Settings › Account › **Sign Out…**, macOS and iOS, only on a server that lists `device-sign-out`
([protocol.md](protocol.md#sign-out)); without the capability the action is not shown.

1. The device owner's check ("Confirming the device's owner").
2. The client claims its request key if it has not yet, and reads `GET /v1/devices`. With another device
   that is not being erased it asks with `sign_out_text`; without one it gives the hard warning,
   `sign_out_last_device`.
3. `POST /v1/devices/{id}/sign-out`. `"last_device": true` goes only after the person confirmed the hard warning.
   `409 last_device` (the list was out of date) shows the hard warning and asks again.
4. `200`, or `403 device_signed_out` after a request of its own, erases the space: the store key and the files first, the identity
   and its request key **last**, because a repeat after a lost answer is signed with it. A `403 device_signed_out` that no
   sign-out here asked for is an error and erases nothing.
5. No answer: `sign_out_offline`, and the person decides to erase here all the same or to try later. The device then stays in
   the account's list until another one erases it.

| Id | English | Русский | Українська |
|---|---|---|---|
| `sign_out` | Sign Out… | Выйти… | Вийти… |
| `sign_out_title` | Sign out of %@? | Выйти из аккаунта «%@»? | Вийти з акаунта «%@»? |
| `sign_out_text` | Its keys and messages are erased from this device. To come back you need another device with this account. Without one the account is lost. | Ключи и сообщения этого аккаунта будут стёрты с устройства. Чтобы вернуться, понадобится другое устройство с этим аккаунтом. Без него аккаунт потерян. | Ключі та повідомлення цього акаунта буде стерто з пристрою. Щоб повернутися, знадобиться інший пристрій із цим акаунтом. Без нього акаунт втрачено. |
| `sign_out_last_device` | This is the only device with this account. If you sign out, the account and its messages are lost for good: nobody can open it again, and the server cannot help. | Это единственное устройство с этим аккаунтом. Если выйти, аккаунт и его сообщения пропадут навсегда: открыть его снова не сможет никто, и сервер не поможет. | Це єдиний пристрій із цим акаунтом. Якщо вийти, акаунт і його повідомлення зникнуть назавжди: відкрити його знову не зможе ніхто, і сервер не допоможе. |
| `sign_out_offline` | The server can't be reached. This device stays in the account's list until you erase it from another device. | Сервер недоступен. Устройство останется в списке аккаунта, пока вы не сотрёте его с другого. | Сервер недоступний. Пристрій залишиться у списку акаунта, доки ви не зітрете його з іншого. |
| `space_erased` | The account “%@” was erased from this device. | Аккаунт «%@» стёрт с этого устройства. | Акаунт «%@» стерто з цього пристрою. |
| `link_other_server` | This link is for the server %@, and you have no account there. | Эта ссылка для сервера %@, а у вас там нет аккаунта. | Це посилання для сервера %@, а у вас там немає акаунта. |
| `baukode_other_server` | This Baukode is from another server, and you have no account there. | Этот баукод с другого сервера, а у вас там нет аккаунта. | Цей баукод з іншого сервера, а у вас там немає акаунта. |

## Several accounts on Android

A device can hold several accounts, on one server or on several (iPhone and Mac: "Account spaces" above). They are strangers to each other: no server is told of
another account, and nothing is shared between two of them, even on one server.

### The account space

Everything of one account is in its **space**, named by a `slot`: `primary` for the account of the builds before
spaces, 16 random characters (`a-z0-9`) for any other, so that a file name says neither server nor account.

| | `primary` | Any other slot |
|---|---|---|
| Keystore keys | `tao_identity_aes_gcm_v1`, `tao_local_store` | `tao_identity.<slot>`, `tao_local_store.<slot>` |
| Preferences | `tao_identity`, `tao_local_store`, `tao_clock`, `tao_order`, `tao_live_locations`, `tao_push` | the same names with `.<slot>` |
| Database | `tao-<server and account>.db` | `tao-s-<slot>.db` |
| Files | `filesDir`, `cacheDir` | `spaces/<slot>/` in each, with the same layout inside |

Each space has its own store key, its own device id (never shared: servers could join the accounts by it), its own
server address, capabilities, **clock offset**, key chains and request-key bindings, and its own memory of what
its notifications showed. To the **device** belong: appearance, text size, sounds, the app lock, the push token,
updates, and the staging folders of the camera and the recorder, which every start empties.

### The registry

The accounts and their order are in one sealed file, `accounts.sealed`, under the Keystore key `tao_accounts`, its
own, so that it opens when one space is erased. It is replaced whole, never written in place.

```json
{"version": 1, "active": "primary", "spaces": [
  {"slot": "primary", "server_url": "https://a.example", "account_id": "…", "device_id": "…", "push_tag": "…", "order": 0}]}
```

- It is written the first time an account **opens**. The first start of a build with spaces moves and renames
  nothing: it reads the account where it is and writes this one file. An older build opens `primary` as before and
  does not see the others, if it knows the database's schema version: no build opens a newer one than its own.
- Keys that are here and do not open, a Keystore that does not answer and a database that does not open are
  errors with Try Again ("An unreadable account"), and nothing is written. A space that is in the list and has no
  keys is **damaged**, never an empty device. The first run shows only when there is no list, no slot has keys, and
  nothing failed on the way.
- A list whose own key is gone is made again from the slots on disk. So is an entry for a slot that has keys and
  is not in the list: the process died between the two.
- `push_tag` is 16 random bytes in base64url, given to the broker with the push token when it lists `push-tags`
  (docs/protocol.md "Push tags and extra pushes"), and comes back in each push for the account. Another account in the same slot gets
  a new one.

### Receiving

Every account of the device receives, not only the one on screen. In front the shown account asks its server every
1.5 seconds, as before, and each of the others every 5; away, the push and the 15-minute worker check all of them,
at the same time, so that one server that does not answer keeps no other account waiting. A chat is read, and a
notification held back, only in the account that is shown. Refusals (frozen, left out of a rotation, id taken,
unreadable keys) stop one account; its page covers only that account, with **Accounts** in the corner.

An account that is not shown keeps its session. Nothing of it is released after a while: with a chat of 5,000
messages read, one costs far less than the design's limit of 40 MB (`TaoAccountsAndroidTest` holds it to that).

### Whose push it is

- A push with a `push_tag` is for the account whose entry has it, and only that one syncs. A tag nobody here has is
  of an account that left: nothing is asked and nothing shown.
- A push without one may be for any account whose broker was given none; all of those sync.
- When the inbox cannot be fetched in time, the sender's name is shown only if it is certain whose push it is: the
  tag says so, or one account knows the sender. Otherwise the notification says only that something came, and
  opens TaoS.
- A wipe push is followed by the account it names ("Remote wipe"); the others are not asked.

### Notifications

The tag and the ids of a notification carry the slot (`primary` keeps the ones of the builds before), so one person
who writes to two accounts makes two notifications. With several accounts each says its account's name in the
header (`setSubText`); Android 11 and later leave the header out of a conversation, so there its title says it too,
"Anna · Work". A tap shows that account and opens the chat; Reply and Mark as Read act in it and switch
nothing. The app icon counts the notifications of all.

### Adding and showing one

**Add Account** opens the first run's pages in a new slot, with **Cancel** until the account is being made; what was
begun is erased then, or at the next start if the process died. It stays on screen when another account leaves meanwhile. At most **five** accounts (`TAO_MAX_ACCOUNTS`).

- A transfer for an account that is already here goes to that account, which asks as before if its keys or address
  change; one for a new account gets a new slot. Nothing replaces an account any more, so **Use an Existing Account…**
  is gone from Android's Settings.
- The person's own name for an account ("Name on This Device") stays in the registry and is sent nowhere.
- A share from another app goes to the shown account; **Send to** has the account's name on top, and another one can be
  chosen there. The staged files move along; a chat picked for them before the switch does not, even when both
  accounts know the person. A chat picked in the share sheet itself brings its own account ("Chats in the share
  sheet").

### Links

- An invitation or a transfer link adds an account. At the limit a transfer is still read, as it may be for an
  account that is here.
- A contact link may name its server: `taos://contact-bundle/CODE?server=<origin>`. The account on that server opens
  it; with none there, `link_other_server` says so. Without a server, or with two accounts there, the app asks
  **Which account?**
- Android reads `?server=` and does not write it yet: the released Windows client refuses a contact link with any
  query.

### One lock

There is one app lock. Its interval is the shortest any account's server names, and the device is exempt only when
**every** account's admin exempts it: the admin of one server must not open another server's chats. Settings names the
server that is in the way. A new account is not exempt until its server says so. The live-location service is
one as well, for the shares of all accounts.

### One account leaves

With other accounts on the device a leaving account's space is erased alone: first its two Keystore keys, then its
preferences, files, databases and its list entry. The entry is marked `erasing` before that, so that a process
killed in the middle goes on at the next start. The files another account may own are never guessed at: only the
decrypted open copies ("Decrypted temporary files"), which do not say whose they are, go as well. If the list
cannot be read, the device counts as having other accounts.

A wipe order erases only the account it is for. When the device has no other, everything is erased as before
("Remote wipe") and the page says so; else the next account is shown, with "The account “…” was erased from this
device."

An account being made beside the leaving one counts as another account: the device is not erased under it. One only
begun, with nothing made yet, closes with a wiped device.

An account whose keys are not here at all has **Remove from This Device** on its page. One whose keys are here and do
not open never has it: they may open later.

### Signing out on Android

The route, its answers and the order of the steps are in [protocol.md "Signing out"](protocol.md). Android's own part:

- **Sign Out…** is in Settings › Account while the server lists `device-sign-out`.
- `GET /v1/devices` first: without another device that is not being erased the warning is the hard one
  (`sign_out_only_device`), and only its button sends `last_device`. `409 last_device` brings the same warning.
- Before the request `sign_out_asked:<account>` is written beside the keys. A `403 device_signed_out` from any
  request is followed only with that mark: so an answer lost with the process is understood later, and a broker's
  word alone never erases an account. A refusal takes the mark away; no answer, or a 5xx, keeps it.
- With no connection the person may wait, or erase only this copy (`sign_out_here`); the device then stays in the
  account's list.
- After it the space is erased as above. The only account of the device leaves a first run, not the "erased" page.

## App lock (iOS and Android)

TaoS on a phone locks itself. It is on for everyone and has no switch — but on a device the
server admin exempts (below); there is no app PIN and no dead man's switch. macOS and
Windows have no app lock.

- **Unlocking** uses the device's own authentication: iOS `LAContext` with
  `.deviceOwnerAuthentication` (Face ID or Touch ID, the device passcode as fallback);
  Android `BiometricPrompt` (androidx.biometric) with
  `BIOMETRIC_STRONG | DEVICE_CREDENTIAL` on API 30+ and
  `BIOMETRIC_WEAK | DEVICE_CREDENTIAL` on API 28–29. The lock view asks at once when it
  appears in the foreground; a cancelled or failed prompt leaves the view with its
  button.
- **When it locks** — as Signal's screen lock does: at every cold start with an account on the device (below), and when the app
  comes back after **more than 60 seconds away** — but **not within the interval after a
  successful unlock** (below). "Away" starts when the app goes to the background — iOS: a scene enters
  `.background` (not `.inactive`, so Control Center, a system alert, the Face ID prompt
  itself and the pickers TaoS presents inside itself do not count); Android: the app's last
  activity stops (`ProcessLifecycleOwner` `ON_STOP`), which covers the device locking too —
  and is measured on a clock that runs while the device sleeps (iOS
  `clock_gettime(CLOCK_MONOTONIC)`, Android `SystemClock.elapsedRealtime()`). A quick switch
  to another app and back within the minute does not lock. There is **no idle timer** while
  TaoS is on screen. A hand-off TaoS starts and waits for does not count as away: on Android
  an activity launched for a result (the camera, a photo or file picker) returns unlocked —
  unless the screen turns off meanwhile, which starts "away" as the phone locks.
  The number is one constant, `appLockGraceSeconds = 60`.
- **At most once per interval**: after a successful
  unlock the app does not ask again until the **interval** has passed since that unlock,
  whatever happens in between — a trip to the background however long, a cold start. Once
  it has passed, the rules above apply again: a cold start asks, and so does a return after
  more than 60 seconds away (away measured as above, so away that began inside the
  interval and ends past it asks). The interval counts from the unlock, not from the last
  return; being in front does not stretch it.
  - **The interval comes from the broker**: `app_lock.min_interval_seconds` of
    `GET /v1/server-info` (docs/protocol.md "App lock interval"), read at startup step 1a
    (Android also whenever it reads server-info for the capabilities). The client keeps the
    last value it read (iOS `UserDefaults` `TaoAppLockMinIntervalSeconds`, Android
    `min_interval_seconds` in `SharedPreferences("tao_app_lock")`) and uses **3600** before it
    has ever read one; a broker that leaves the field out changes nothing. A value is taken
    as 0…3600 seconds: **a broker can only shorten the interval**, never stretch it past the
    client's own hour (`server-info` is not signed) — a longer
    one, or a longer one kept by an older build, counts as the hour. A new value counts from
    the next lock decision, against the same unlock. **0** is the lock without an interval: every cold start and every return after
    more than a minute asks.
  - **Only the device's own authentication** starts the interval: the success of
    `LAContext` / `BiometricPrompt`. An account that arrives starts unlocked without one, and
    an account that leaves takes the unlock time with it, so the next account's interval
    starts with its own first unlock.
  - **The unlock time** is kept with the boot session on the monotonic clock, so neither a
    reboot nor the wall clock can stretch it: iOS `CLOCK_MONOTONIC` seconds with
    `kern.bootsessionuuid` (`kern.boottime` where that is missing), in the Keychain item
    `team.oranges.taos.app-lock` (`AfterFirstUnlockThisDeviceOnly`, like the store key: never in
    a backup, gone with a remote wipe); Android `SystemClock.elapsedRealtime()` with
    `Settings.Global.BOOT_COUNT`, sealed under the store key (purpose `app-lock/unlock`) in
    `SharedPreferences("tao_app_lock")`, which no backup takes. A time from another boot
    session, from the clock's future, or one that does not open, is no unlock: **a reboot
    always asks**.
  - **A process started in the background** (a push, a call) within the interval is away
    from its start: opened long after, past the interval, it asks like any return.
  - The interval is only about asking. **The shield and `FLAG_SECURE` stay immediate.**
- **The shield.** The moment the app stops being active (iOS: a scene goes `.inactive` or
  `.background`, when the App Switcher takes its picture), a shield covers every window
  — the background colour and the ensō, no content — and lifts when the app is active
  and unlocked. On an iPad with several TaoS windows each scene is shielded on its own
  (`UIScene.willDeactivateNotification` / `didEnterBackgroundNotification`, lifted on
  `didActivateNotification`), so a window that leaves while another stays in front is not
  pictured with its content. Android sets `FLAG_SECURE` on every activity: Recents shows a blank card,
  and screenshots and screen recordings of TaoS are refused.
- **The lock view** (client-ui.md §4.22.2) covers everything, sheets and the call screen
  included.
- **A device without a passcode** cannot lock the app: TaoS runs unlocked, and Settings ›
  Privacy & Security says `lock_no_passcode`. On iOS only `LAError.passcodeNotSet` from
  `canEvaluatePolicy` means that; any other answer (biometry locked out, a system that
  cannot answer now) keeps the lock on, with the passcode as the way in. Android: only
  `KeyguardManager.isDeviceSecure` false.
- **A device the server admin exempts** (a child's
  phone, where Face ID at every return is more trouble than protection) does not lock:
  no lock view and no prompt at a cold start or on a return. The admin chooses it in
  Server Admin (docs/protocol.md "App lock interval", `device.app_lock`); the account
  hears of it as a system message (`device.app_lock_off` / `device.app_lock_on`).
  - **Where the phone reads it**: `app_lock_exempt` of its own entry (`this_device`) in
    `GET /v1/devices`, read whenever it reads the interval — startup step 1a, and on Android
    whenever it reads server-info for the capabilities — when the broker lists
    `app-lock-exempt`, and again whenever that list loads (Settings › Devices) and whenever
    a system message `device.app_lock_off` / `device.app_lock_on` arrives. A failed read keeps
    the last value; the value is kept across launches (iOS `UserDefaults`
    `TaoAppLockAdminExempt`, Android `admin_exempt` in `SharedPreferences("tao_app_lock")`),
    false before the first read, false on a broker without the capability, and cleared when
    the account leaves the device.
  - **The exemption begins**: a locked app opens at once. **It ends**: the app locks as at a
    cold start — unless the last unlock is within the interval — and asks at once when it is
    in front.
  - **The person can still lock it** (decided 7 December 2026): Settings shows the lock as
    off with `settings_app_lock_admin_off` ("Turned off by the server admin") and a switch
    `settings_app_lock_anyway` ("Lock TaoS anyway"), off by default, kept on the device
    (iOS `TaoAppLockLockAnyway`, Android `lock_anyway`). On, the device locks as any other:
    a local switch can only add protection, never take it away, so it needs no admin.
    Turning it on does not lock the screen the person is looking at: it counts as an
    unlock of this process (not kept across launches), so the rule applies from the next
    return or cold start.
  - **What stays**: the shield, `FLAG_SECURE`, and the device-owner check before the
    dangerous actions (the transfer code, erasing another device, reissuing the keys,
    deleting the account, signing out) — those are rare, and an exempt phone still asks.
- **Several accounts** (iOS): one lock for all. The interval is the shortest any account's server
  sets, and the phone is exempt only when **every** account's admin exempts it: one admin cannot
  open another server's chats. A server that has not been read yet exempts nobody. Settings names the
  server that keeps the lock on while another exempts.
- **No account, no lock** (iOS and Android): the lock applies only while an account is on
  the device. A cold start with no account — the first run, or a start after a wipe or a
  deleted account — does not lock, and neither does a return to it: the welcome and
  onboarding pages are never behind the lock. The account they set up or bring here starts
  unlocked, and the rule applies from then on; an account that leaves takes the lock with
  it. iOS: a Keychain that cannot answer yet (before the device's first unlock) counts as
  an account.
- **Behind the lock** everything that is not on screen goes on: sync, the live socket,
  the outbox, notifications, calls, the share hand-over.
  - *Notifications* are written as usual; the system's own "Show Previews" decides the
    lock screen. Tapping one opens the lock view, then that chat.
  - *Calls (iOS)*: CallKit's screen rings, answers, declines, mutes, switches the speaker
    and hangs up without unlocking TaoS, and the call's audio runs while TaoS is locked.
    Opening TaoS from CallKit shows the lock view, then the call screen.
  - *Sharing into TaoS*: the iOS Share extension asks by itself when the lock is due, before its list
    of chats or on Send, and unlocks only that window; **Continue in TaoS** opens the lock view first. Android: the same
    through its activity.
  - *Links* (`taos://` invitation, transfer, contact bundle, safety code) wait until the
    app is unlocked.
- **Hermetic launches** (demo, tests, screenshots) neither lock nor set `FLAG_SECURE`. Android has them in debug builds
  only: a release build ignores the flag, and `checkReleaseBuild` runs before every release APK to hold it to that.

## Confirming the device's owner

A transfer hands over the account's private keys, and erasing a device, reissuing the
keys and deleting the account cannot be undone. So right before each of them the device's
own authentication asks who is holding it, **whatever the app
lock's interval** — an unlocked phone within its hour asks too — and on the Mac, which has
no app lock, this is the only barrier.

- **When.** Immediately before: showing the account transfer code (every **Export Account
  Code**), erasing another device (after **Erase…**'s confirmation; the key reissue that
  follows does not ask again), **Reissue Keys…** (after its confirmation), and Delete
  Account (after its confirmation). The automatic reissue (`key_rotation_due`) asks nobody.
  Android also asks before its sign-out — replacing the account with another through a
  transfer link or scan — and so does Windows, after the replace question. The Apple apps
  have no sign-out.
- **How.** iOS and macOS: `LAContext().evaluatePolicy(.deviceOwnerAuthentication)` (Face ID,
  Touch ID or the passcode on the phone; Touch ID or the login password on the Mac), with
  the reason `owner_check_reason` on iOS and a verb phrase on the Mac, which reads
  "“TaoS” is trying to …" (`owner_check_reason_transfer`, `…_erase`, `…_reissue`,
  `…_delete`). Android: `BiometricPrompt` with the app lock's authenticators
  (`BIOMETRIC_STRONG | DEVICE_CREDENTIAL` on API 30+, `BIOMETRIC_WEAK | DEVICE_CREDENTIAL`
  on 28–29), titled `owner_check_title`; the activity's one prompt serves both the lock and
  this check. Windows, which has no app lock: Windows Hello (`UserConsentVerifier`, owned by
  the main window: face, fingerprint or the PIN), its message `owner_check_title` — and the
  action's phrase. A cancelled or failed prompt does nothing; a second check while one is up is
  refused.
- **No passcode.** A device that cannot ask (iOS/macOS `LAError.passcodeNotSet`; Android
  `KeyguardManager.isDeviceSecure` false; Windows: Hello `NotConfiguredForUser` or
  `DeviceNotPresent`, where the title says Windows Hello is not set up) warns instead: `owner_check_no_passcode_title`,
  `owner_check_no_passcode_body`, and **Show Anyway** (`owner_check_show_anyway`, for the
  transfer code) or **Continue Anyway** (`owner_check_continue_anyway`) with Cancel. The action goes on
  only on the explicit button. Any other error is a refusal.
- **No file of the code.** Only a contact's Baukode can be saved or shared as a picture; no client writes
  the transfer code to a file or shares it.
- **As built.** Apple: one `TaoOwnerCheck` per model, whose `authenticator` is the seam the
  tests replace; a hermetic launch confirms without a prompt and never reaches
  LocalAuthentication. Android: the `TaoOwnerCheck` interface on `TaoRepository`, refusing
  everything until `MainActivity` installs the real one; hermetic launches pass. Windows:
  the static `TaoOwnerCheck` with its `Authenticator` seam, and `MainPage.ConfirmOwnerAsync`
  for the warning; Windows has no hermetic mode.

## Moving the account with a code (transfer v2)

On a broker that lists `transfer-v2` the transfer code is a Baukode that carries no keys: it is an invitation to a
rendezvous, the two devices compare a six-digit code, and the payload goes through the broker sealed
to the new device's one-time key (docs/protocol.md "Account transfer v2").
macOS, iOS, Android and Windows (since December 2026) do both sides. On Windows the transfer screen is
the dialog itself, so closing it cancels; a v2 link opened from outside or pasted waits in the transfer
field for **Connect account** (`transfer_v2_link_ready`), while the camera and a picture of the code join at once.

- **Which code.** **Export Account Code** asks the owner check first (above), then reads the
  broker's capabilities: with `transfer-v2` it offers v2, as a Baukode, and
  **never** the v1 QR code; without it, the v1 QR code as before (that link is too long for a Baukode). Every client still
  reads v1 QR codes and links, and a v2 link drawn as a QR code by an older client.
- **The device with the account (A).** It opens the rendezvous (`POST /v1/transfers`), makes the
  secret and the offer key, and shows `taos://link-device?…` as the Baukode on the same card, with
  **Copy Link** (the link alone moves nothing: the person still compares the code and taps Add) and a
  line saying it waits for the new device. It polls about every 2 s. When a device joins, A checks the
  join's proof with the secret; a proof that does not hold cancels the rendezvous and says so. A good
  one asks **Add “<label>”?** with the code A computed — Add or Cancel. **Add** seals the same payload a
  v1 QR code carries (`created_at` now, `server_url`, a reissued account's `key_chain`, fetched first if
  needed) and sends it; when the broker says `delivered`, A says the account is on that device now
  and hides the code. **Cancel**, leaving the page, the ten minutes running out or a new export cancel
  the rendezvous (`DELETE`) and hide the code. The offer key and the secret live only in memory, for
  this one rendezvous.
- **The new device (N).** Every place that reads a transfer code or link — the scanner, a picture,
  a pasted link in onboarding or Settings, the deep link — also takes `taos://link-device`. N makes
  its join key and fetch token, joins unsigned at the link's server with its own device label, and
  shows the code ("Code 123 456 — confirm it on the other device") with Cancel, polling about every
  2 s. The opened payload goes through the same reading and the same confirmation as a v1 payload
  (docs/protocol.md "Account Transfer QR", "Confirmation"): a scanned code or a picked picture counts
  as the scanner, an opened or pasted link as a link (so a link on an empty device still asks **Use
  this account?**). The payload's `server_url` must be the link's server. The device then joins the
  account under its own id with its own request key, as after any transfer (above, "Device request
  keys"). Errors: `409 transfer_taken`, `410 transfer_cancelled` / `transfer_expired`, a payload that
  does not open and a link that does not parse each have their sentence (Strings).
- **Hermetic and demo launches** never open a rendezvous or read a payload, as with v1; the demo
  shows the placeholder card.
- **A `410` here is the rendezvous's**, told apart by its `error` (`transfer_expired`,
  `transfer_cancelled`, `transfer_delivered`): the transfer routes never lead to the "account
  deleted" handling. `transfer_not_found` says the "expired" sentence; `transfer_delivered` and
  `transfer_token_invalid` on N say the "did not come through" one.
- **Before the code**, on a broker known to offer v2, the old warning that the code carries the keys is
  not shown (it no longer does). The copied link is marked sensitive and cleared from the clipboard
  after 60 s where the platform allows (Android `TaoSecretClipboard`).
- **N does not retry its join** after a network failure: it says the transfer failed, and the
  person shows a new code.
- **Bots** are N through the library (`tao_bot.link_device`, `python -m tao_bot.link`).

## Remote wipe

What a device does when its account or the server admin erases it (docs/protocol.md
"Remote wipe").

**Signals.** Any one starts the wipe. A device acts on a push only when its
`device_id` is its own (a push token can outlive its install); a `403` and a live frame
are its own by construction.

- iOS: the APNs push `kind: wipe`, handled by the notification service extension — on a
  locked phone, with TaoS not running;
- Android: the FCM data message `kind: wipe`, handled by `TaoPushService`;
- every client: the live frame `{"type": "wipe"}`, or `403 {"error": "device_wiped"}`
  from any request. The Apple apps hold no live socket (they poll the inbox), so for a
  running iOS or macOS app the `403` of its next poll or request is the signal.

**What is erased:** everything TaoS keeps on the device — the account keys and the store
key; the snapshot or database; attachments, the encrypted-file cache, offline pins,
decrypted temporary files, the avatar-video cache; drafts and the outbox; the Mini
Apps' WebView storage; delivered notifications; on iOS the App Group's notification
directory and share inbox and the push context; and the app's `UserDefaults` /
`SharedPreferences` / `LocalSettings` — **the device id and the server address
included**, unlike Delete Account, which keeps them: a wiped device id is refused for
good. Then the **wipe marker** alone is written: `{"by": "admin|account", "at": <ms>}`
(iOS: the App Group's defaults; Android: `SharedPreferences("tao_wipe")`; macOS:
`UserDefaults`; Windows: `LocalSettings`).

**The acknowledgement** `POST /v1/devices/{device_id}/wiped` is signed with the keys
still in memory *before* they are deleted, and sent after, within the request's
five-minute window. It is best-effort: the broker refuses the device anyway and drops
its push tokens after 30 days.

**Per platform.**
- **iOS extension**, the app closed and the phone perhaps locked: read the push context
  and the keys from the shared group; sign the acknowledgement; delete the identity,
  store-key and push-context items; delete the App Group's `TaoS`, `SharedInbox` and
  `TaoSTemp` (the app's decrypted temporary files);
  `removeAllDeliveredNotifications()`; write the marker; send the acknowledgement; show
  `push_wipe_done`. From then on the files in the app's container are ciphertext without
  a key. At its next launch the app finds the marker (or no identity), deletes the rest
  ("When a key is missing", third row) and shows the wiped screen. A phone restarted and
  not unlocked since cannot open its Keychain (`AfterFirstUnlock`): the extension then
  does nothing, and the broker's daily resend or the app's next `403` finishes the job.
- **iOS app, macOS, Windows**, a frame or a `403` while running: the same steps in the
  process, then the wiped screen. macOS deletes its Keychain items and `Application
  Support/TaoS`; Windows its Credential Vault entries, `local-store.key`, its databases
  and `LocalState` files and the WebView2 user-data folder, and clears its notifications
  from the notification centre. On Windows a live handshake refused with `403` is
  answered by the next signed request, which carries `device_wiped`; the portable
  build's `settings.json` is emptied rather than deleted, since the marker lives in it;
  and whatever is still held open (a player, the Mini Apps' browser on its way out)
  stays until the next launch, which finds the marker and erases again before it
  shows the wiped screen.
- **Android**, in `TaoPushService` within FCM's high-priority time: sign the
  acknowledgement; delete the Keystore keys (the identity's and `tao_local_store`);
  delete every TaoS database, the contents of `filesDir` and `cacheDir` and the
  preference files; cancel notifications and WorkManager work; write the marker; send
  the acknowledgement. WebView storage is cleared on the main thread then, or at the
  next start. A running activity switches to the wiped screen.

**Apple, as built.** The order is one function both apps share (`TaoWipeSteps`: sign,
shred the keys, erase, write the marker, then send); the extension does the same steps
inline. A running app also leaves the account in memory as a `410` does, then erases
`Application Support/TaoS`, the caches, the temporary folder (on iOS the App Group's
`TaoSTemp` too), the app's `UserDefaults` domain (and on iOS every App Group default but the
marker), the cookies (`HTTPCookieStorage`), the Mini Apps' web storage and the delivered and
pending notifications; the device id is made anew and the server address emptied. The
acknowledgement goes once WebKit has finished removing the web storage. The wipe erases the store key, so the erased screen's Continue makes a new one
before the next account needs it.

**The wiped screen** (client-ui.md §4.22.5): `wiped_title`; `wiped_body_admin`,
`wiped_body_account` or `wiped_body_keys` (a device left out when the keys were reissued,
"Key rotation") by `by`; `wiped_next`; **Continue** (`wiped_continue`) to the first
run. It shows once: Continue removes the marker.

**Erasing another device of one's own.** Settings › Privacy & Security › **Devices** on
iOS and Android, Settings › Account › Devices on macOS, Settings › Devices on Windows —
shown when the broker lists `device-wipe` (client-ui.md §4.22.5). It lists
`GET /v1/devices`: the label, `devices_this` for this one, the last time seen,
`devices_erasing` while an order waits, and the acknowledged ones as `devices_erased`.
**Erase…** on every other device asks `devices_erase_confirm_title` /
`devices_erase_confirm_body` and then sends `POST /v1/devices/{device_id}/wipe`; when the
broker lists `key-rotation`, the client then reissues the account's keys ("Key rotation"),
so the erased device is left without them even if it never erases itself. **Reissue Keys…**
sits under the list.

Hermetic launches never wipe and never reach a server for Devices.

### Signed orders

docs/protocol.md "Signed orders" (since December 2026). The signals above say **that** the
broker refuses this device; they no longer say on their own that the device erases itself. Every
client checks the order first (Windows since its December 2026 catch-up: the stop is remembered in
LocalSettings `account-stopped:{account}` as `{at, kind: left_out|wipe|deletion, by}`; it has no
push, so no `push_wipe_unconfirmed`, and no Activity log, so an unproven `key_rotated` is said on the
status line only).

**Which orders count.** A wipe order (`order`) or a deletion statement (`statement`) with its
`signer`, from the `403`, the frame, the push or the `410`, that passes the checks of
docs/protocol.md "Signed orders": its own account and device; the signer's chain holds and the
signature verifies; `account` signed by the key this device holds, or by a newer key along a chain
that goes on from it and extends the chain the device holds (`chain_extends`); `admin` signed by
the server admin this device pinned, along a chain extending the one it holds for the admin. The
pin is the groups and We pin (docs/group-chats.md); a device that has none pins the `admin` of its
first `GET /v1/groups` that names one. One function per platform does the whole check:
`tao-core` `orders` (Android, `wipe_order_problem_data`, `deletion_statement_problem_data`), Swift
`TaoSignedOrders`, `tao_bot.orders`; the shared vectors (`signed_orders`) run against each.

**A signed order** is followed as before: the wipe ("Remote wipe" above; the marker's `by` is the
order's `ordered_by`) or leaving the deleted account ("Deleting the account").

**An unsigned or unverifiable one** erases nothing. The device:

1. stops for this account as for a freeze — no sync, inbox loop, sends or retries; the outbox and
   the history stay — and keeps its keys and data;
2. shows the **unconfirmed order** screen (client-ui.md §4.22.13), the keys-left-out screen's
   (§4.22.8) with other words: which order the server gave (a wipe; a deletion), who it names
   (`by`), and that it is signed neither by the account nor by the server's admin. **Erase This
   Device** (a wipe) or **Remove from This Device** (a deletion) asks the owner check
   ("Confirming the device's owner") and then does what a signed order would; **Keep** hides the
   screen until the next launch: the history reads, nothing reaches the server, and the status
   says why;
3. keeps a flag with the account id, the kind and `by` (Apple: `UserDefaults`
   `tao.order.unconfirmed`; Android: `SharedPreferences("tao_order")`), so the screen comes back at
   the next launch;
4. asks again at launch and once a day while the flag stands, with one signed request
   (`GET /v1/devices`): a signed order that arrived meanwhile is followed, `200` clears the flag
   (the broker lifted the refusal) and the account starts again.

The iOS notification extension does the same with the push: it erases only for an order it can
check with what it holds (the identity, its generation, the pinned admin in the push context); any
other wipe push only says `push_wipe_unconfirmed` ("The server asks to erase this device. Open
TaoS.") and the app decides at its next `403`. Android's `TaoPushService` checks the same way.

**Ordering, signed.** Erase… in Devices sends `{"order": …}` signed by this account
(`ordered_by: account`, the device it erases, the time now); Delete Account sends
`{"statement": …}` (`deleted_by: account`). With a broker without `signed-orders` the bodies are
the same: an old broker ignores them.

**The admin signs its own orders.** The server admin's client reads `GET
/v1/server-admin/wipe-orders` at launch and whenever its groups revision changes, while the broker
lists `signed-orders` and this account is the admin. For each unsigned order or deletion it has not
asked about in this launch it asks natively (client-ui.md §4.22.14) — the name and label are the
broker's word, so the short account id goes beside them — and on **Sign**, after the owner check,
signs with its account key (`ordered_by` / `deleted_by` `admin`, the stored `ordered_at` /
`deleted_at` as the time) and sends `PUT …/wipe/order` or `PUT …/statement`. **Not Now** leaves it
for the next launch. The Mini App page never signs: the broker could forge it.

**`key_rotated` with a chain.** On a broker that lists `signed-orders` a client takes its package
(and, when there is none, asks as "Key rotation" says) only when `key_chain` proves the rotation:
it holds for the account, goes on from the key the device holds past its generation, and extends
the chain it holds (`key_rotated_proven`). Otherwise nothing changes: the request fails, the
activity log and status say `key_rotated_unproven` ("The server said this account's keys were
reissued elsewhere, without proof. Nothing was changed."), at most once a minute, and the next
request asks again. On a broker without `signed-orders` the package is fetched as before.

## Mini Apps and secret requests

What a bot or a person sends cannot make the app speak for it (client-ui.md
§4.22.10). On macOS, iOS and Android:

- **Mini App buttons** (`=>tao-mini-app:<instance>`) are a bot's: they are drawn only on a
  message the bot of a direct chat or a group's bot wrote (and as a preview on one's own). On
  anybody else's message the button is left out — not drawn, not offered to VoiceOver/TalkBack,
  never opened.
- **An open Mini App** shows an app-owned line over its page: "<app> · <bot> · not
  end-to-end encrypted" (`mini_app_not_e2e`). The app's name and its bot come from the
  launchpad's record of the instance (`GET /v1/mini-apps`), the button's title and the
  message's bot only when there is none. Mini Apps run on the server, so the line is always
  there.
- **On the Mac an open Mini App is a window of its own** (`TaoMiniAppWindow`): resizable, its
  size kept for the next one (`TaoMiniAppWindow` frame), one window per app — opening an app
  already open brings its window forward. A page's `<input type=file>` gets the system open
  panel; the page has the file's bytes only and still no network.
- **Secret requests.** The input sheet says, in the app's words, who gets the answer:
  `secret_answer_recipient` — "Your answer goes to <name> (<short id>)", the chat's contact.
  One Send per request: a second one while the first is on its way does nothing, and the
  request is marked answered only once the broker took the answer, so a failed send can be
  tried again.
- **Secret answers.** A `tao-silence-secret-response` is shown (the one-time alert) only when
  its `request_id` is one this account asked in that chat — an outgoing secret request held
  there, which the requester's own devices hold through self-sync. Any other answer is acked,
  never shown, and noted in the Activity log.

| key | en | ru | uk |
|---|---|---|---|
| `mini_app_not_e2e` | not end-to-end encrypted | без сквозного шифрования | без наскрізного шифрування |
| `secret_answer_recipient` | Your answer goes to %1$@ (%2$@) | Ответ получит %1$@ (%2$@) | Відповідь отримає %1$@ (%2$@) |

## Blocking and reporting

docs/protocol.md "Blocking" and "Reports". Each control appears only when the broker
lists `blocks` or `reports`.

**The block list** belongs to the account: the client reads `GET /v1/blocks` after the
roster at startup (step 4a) and when Contact Info opens, keeps a local cache, and
changes it with `PUT` / `DELETE /v1/blocks/{id}`. The cache is **kept on the device**, so a
block holds from the first moment of a launch and while the broker cannot be reached:

- Apple: `block-list.tsl`, sealed like the other local files (`TaoLocalStore`, TSL1, purpose
  `block-list`) and naming the account it belongs to; on iOS it lives in the App Group, so the
  notification extension reads it too. Android: `filesDir/block-list.tsl`, sealed with the store
  key the same way (an older plaintext preference is moved into it once and removed). Windows:
  the `blocked_accounts` table of its local SQLite store, where account ids are kept as
  every other id there is (not sealed separately).
- A successful read or change replaces it; a failed `GET /v1/blocks` keeps what was there.
  Signing out, leaving a deleted account and Erase This Device remove it.

**What a block does on this device**. The broker already stops the
blocked account's new messages; these rules cover what got through before the block, history,
and the copies the broker cannot tell apart:

- A **direct** envelope whose *signer* (`delegated_by`, else the sender — "Message
  authenticity") is blocked is acked and dropped wherever it arrives: the inbox (before any
  key lookup), history replay, the history around a message, the banner, the iPhone's
  notification extension (an empty notification) and a foreground notification. Its sender's
  messages are not shown, its reactions, edits and receipts are not applied, and an Activity
  line says it was dropped.
- Calls (Apple only): `ring()` ignores a blocked caller; on iOS the VoIP push is reported to
  CallKit, as PushKit requires, and ended at once.
- In **We and groups** a blocked member's messages are kept — threads, replies and pins hold —
  but drawn collapsed: `blocked_message_collapsed` with **Show** (`blocked_message_show`), which
  reveals that one message for as long as the row is on screen (client-ui.md §4.22.10). One's
  own messages are never collapsed. Unread counts and chat-list previews are not changed.
- Nothing goes **to** a blocked account: no read receipts, no reactions (in a direct chat).
  In We and groups the Apple apps and Android leave blocked members out of a reaction's copies,
  also when the broker reports them missing.
- The macOS app has no notification extension, so a push for a blocked sender that arrives while
  the app is in the background still shows, without a name or text; in the foreground it is
  suppressed. This stays (owner, 22 December 2026): the broker refuses a blocked account's new
  direct messages, so only what was sent before the block can do it.

**Where, on all four clients:**

| Place | Controls |
|---|---|
| Contact Info, above Remove Contact… | `block_contact` / `unblock_contact`, `report_contact` |
| A message's menu — others' messages only, not one's own, not Saved | `report_message` |
| An incoming contact request | **Block** (`block_button`) beside Accept and Decline — blocks and declines; `report_contact` in its menu |
| A Mini App's header menu (a bot's app, not Server Admin) | `report_app`; `block_contact` for its bot |
| The chat of a blocked contact | the composer gives way to `blocked_composer` with **Unblock** (`unblock_button`) |
| Settings › Privacy & Security › **Blocked** (macOS: Settings › Account; Windows: Settings) | `blocked_list_title`, each with Unblock; `blocked_list_empty` |

**Blocking** asks first (`block_confirm_title`, `block_confirm_body`, **Block** as the
destructive button, Cancel), then sends `PUT /v1/blocks/{id}`; blocking from a contact
request also revokes the request. Unblocking asks nothing. A block or unblock the broker refuses
shows `blocks_failed` with its error. The chat stays in the list
(removing the contact is separate). In We and groups the blocked member stays a member; their
messages are collapsed as above.

**Reporting** opens the report sheet (client-ui.md §4.22.3): a reason, required
(`report_reason_*`); a comment, optional; the messages to include — the last 20 the
reported account sent in this chat, newest first, as checkboxes, the one whose menu
opened the sheet already checked; and `report_also_block`, on by default. **Send
Report** posts `POST /v1/reports` with a new `report_id`, then `PUT /v1/blocks/{id}`
when also blocking, and toasts `report_sent`; a `429` shows `report_too_many`, any
other failure `report_failed`. For each checked message it sends:

- `text`: what the client shows for it — the text, else the notification body of
  "Notification text comes from the device";
- `attachments`: each one's kind, file name and MIME type, never bytes;
- `message_key`, whenever it can: it fetches the envelope with
  `GET /v1/history/{device_id}/around/{message_id}?limit=1`, checks its signature,
  derives the key as decryption does — Apple `TaoAccount.messageKey(for:)`, tao-core
  `message_key_for_envelope` for Android and Windows — and sends it base64url. A
  message the broker no longer holds goes without.

A Mini App report names the app's bot as `reported_account_id` and its instance as
`mini_app_instance_id`, with no messages.

**Being blocked.** `403 blocked` on a send marks the message `blocked_by_peer`, takes it
out of the outbox and never retries it; on a contact request or a call the same words
show as the error. Nothing else changes for the sender. On Windows such a message's
footer says ⚠ `delivery_failed` and its menu says `blocked_by_peer`; a contact request
puts **Block** beside the list and Report in a `…` menu next to it; a Mini App's `⋯`
sits in its dialog's header.

## Frozen accounts

docs/protocol.md "Frozen accounts": the server admin switched an account off. What each of
the four clients does (task Z2); every control and word appears only when the broker lists
`account-freeze`. A `403 {"error": "account_frozen", "account_id": …}` is about **this**
account when `account_id` is its own, and about the account the request reached
otherwise.

**This account is frozen.** Any signed request answering `account_frozen` with this
account's id, or the live frame `{"type": "account_frozen"}`, means it. The client:

- stops: no sync, inbox loop, live socket, history paging, sends or retries; nothing
  is erased, the keys stay and the account is not left — the outbox keeps what it held,
  and those messages go once the account is back, like after a time offline;
- shows the **frozen notice** full-screen over everything (client-ui.md §4.22.7): `frozen_title`,
  `frozen_body`, `frozen_since` with the `frozen_at` of `GET /v1/accounts/me/freeze`
  when it has it, and **Check Again** (`frozen_check`); app lock, when on, still comes
  first;
- checks `GET /v1/accounts/me/freeze` — the one request a frozen account may sign — on
  every launch while it remembers the freeze (it keeps a `frozen` flag with the account,
  so a relaunch shows the notice before any network answer), whenever the app comes to
  the foreground, every 5 minutes while the notice is up, and on Check Again
  (`frozen_still` when the answer is still `frozen: true`);
- **resumes** when the answer is `frozen: false` (or any signed request succeeds): the
  notice goes, the flag is cleared and the startup sequence runs again from step 1 — the
  live socket reconnects, the inbox and history catch up, the outbox is sent. Nothing
  else is needed: the broker kept the devices and push tokens.

Notifications stop by themselves while the account is frozen (the broker uses none of
its push tokens). A `410` still means the account was deleted, whatever the notice
shows ("Deleting the account"); a wipe signal still wipes ("Remote wipe").

**A frozen contact.** A roster entry, `GET /v1/accounts/{id}` or a We member with
`"frozen": true` (a `403 account_frozen` naming the contact sets the same mark until the
next roster read):

- the chat list and the contact list show `frozen_contact_badge` beside the name, the
  row dimmed like an offline one;
- Contact Info shows `frozen_contact_info` under the name;
- the chat keeps its history; the composer gives way to `frozen_composer` (nothing to
  unblock: only the admin can switch the account on), and the call button is hidden;
- a send that still reaches the broker and answers `403 account_frozen` for the contact
  marks the message not delivered with `frozen_peer`, takes it out of the outbox and never
  retries it — the same as `blocked_by_peer` ("Blocking and reporting"); a refused contact
  request or call shows `frozen_peer` as its error;
- in We the frozen member stays listed, marked `frozen_contact_badge`; a client may skip
  sealing its copy (the broker refuses it with `account_frozen` and never names a frozen
  member in `missing_account_ids`).

The mark goes when the roster says the contact is no longer frozen; what was refused
meanwhile is not sent again.

On the four clients (Z2): the flag lives where each keeps per-account settings — Apple's
`UserDefaults` (on the iPhone the App Group's, so the notification extension reads it:
it shows nothing while the flag is there, a wipe still runs, and it writes the flag when
its envelope fetch answers `account_frozen` for the account), Android's preferences
(`frozen:<account>`), Windows' settings (the same key); its value is `frozen_at` once a
check gave it. Only Windows holds a live socket, so only it reads the frame; the others
learn of a freeze from the next signed request. Contact Info asks `GET /v1/accounts/{id}`
as it opens, so a contact frozen since the last roster read shows marked there. All four
seal no We copy for a frozen member, and a copy refused with `account_frozen` settles
like an accepted one instead of reading the list again.

Hermetic launches never reach a server and never show the notice.

## Strings

Every user-facing string of the security block, of "The server's address", of "Frozen accounts", of "Live locations", of "Key rotation" (with "Device request keys"), of "Replies" and of "Link previews", of "Muted chats" and "Muting a chat (Android)", and of "Reply and Mark as Read in a notification", in
English (the source), Russian and Ukrainian. Apple:
`Localizable.xcstrings` of each target that shows it, keyed by the English text, except
the APNs keys `push.title`, `push.new_message` and `push.wipe`, which both Apple apps
ship under exactly those keys, and `chat.mute`, `chat.unmute`, `chat.notifications.on`,
`notification.reply_placeholder` and `notification.mark_read`, whose English text another string
of the app has already with another translation (Mute of a call's microphone); Android: `values/`, `values-ru/`, `values-uk/` under the
id; Windows: `TaoText.cs` under the id, in all three, picked by the UI language (it
also carries Android's `server_line`, `delivery_failed`, `onboarding_continue` and
`paste`). Everything else a Windows screen says is in `TaoText.Ui.cs` the same way; XAML takes
it with `{local:TaoString Id=…}`, and interop-smoke's `TaoStringsTests` fails on a word written
into the client's sources or an entry without a language; the
broker's pages: their own tables. `%@`, `%1$@`, `%2$@` stand for a name or a value.
Existing strings reused here keep their wording. The other strings of the Apple clients are in
`TaoS/Localizable.xcstrings` only, worded like Android's where both have them; the check above
("Validation Commands") keeps them complete.

| Id | English | Русский | Українська |
|---|---|---|---|
| `push.title` | TaoS | TaoS | TaoS |
| `push.new_message` | New message | Новое сообщение | Нове повідомлення |
| `push.wipe` | This device is being erased. | Это устройство стирается. | Цей пристрій стирається. |
| `push_wipe_done` | TaoS was erased on this device. | TaoS на этом устройстве стёрт. | TaoS на цьому пристрої стерто. |
| `mute` | Mute | Выключить звук | Вимкнути звук |
| `unmute` | Unmute | Включить звук | Увімкнути звук |
| `mute_hour` | For an hour | На час | На годину |
| `mute_morning` | Until morning | До утра | До ранку |
| `mute_forever` | Forever | Навсегда | Назавжди |
| `chat_notifications` | Notifications | Уведомления | Сповіщення |
| `notifications_on` | On | Включены | Увімкнено |
| `mute_until` | Muted until %@ | Без звука до %@ | Без звуку до %@ |
| `muted_forever` | Muted | Без звука | Без звуку |
| `muted_label` | Muted chat | Чат без звука | Чат без звуку |
| `muted_by_admin` | Set by the server admin. You can change it. | Так настроил администратор сервера. Вы можете это изменить. | Так налаштував адміністратор сервера. Ви можете це змінити. |
| `mute_footer` | You will not be notified of new messages in this chat on any of your devices. Calls still ring. The server and its admin can see which chats you muted. | О новых сообщениях этого чата не будет уведомлений ни на одном вашем устройстве. Звонки по-прежнему звучат. Сервер и его администратор видят, в каких чатах вы выключили звук. | Про нові повідомлення цього чату не буде сповіщень на жодному вашому пристрої. Дзвінки, як і раніше, звучать. Сервер і його адміністратор бачать, у яких чатах ви вимкнули звук. |
| `mute_failed` | Couldn't change the notifications of this chat: %@ | Не удалось изменить уведомления этого чата: %@ | Не вдалося змінити сповіщення цього чату: %@ |
| `reply_placeholder` | Message | Сообщение | Повідомлення |
| `mark_read` | Mark as Read | Отметить как прочитанный | Позначити як прочитаний |
| `unlock_to_reply` | Unlock TaoS to send your reply. | Разблокируйте TaoS, чтобы отправить ответ. | Розблокуйте TaoS, щоб надіслати відповідь. |
| `reply_not_sent` | Your reply was not sent. Open the chat to try again. | Ответ не отправлен. Откройте чат, чтобы повторить. | Відповідь не надіслано. Відкрийте чат, щоб повторити. |
| `notif_photo` | Photo | Фото | Фото |
| `notif_video` | Video | Видео | Відео |
| `notif_voice` | Voice message | Голосовое сообщение | Голосове повідомлення |
| `notif_file` | File | Файл | Файл |
| `notif_contact` | Contact: %@ | Контакт: %@ | Контакт: %@ |
| `notif_location` | 📍 Location | 📍 Геопозиция | 📍 Геопозиція |
| `notif_live_location` | 📍 Live location | 📍 Трансляция геопозиции | 📍 Трансляція геопозиції |
| `reply` | Reply | Ответить | Відповісти |
| `reply_to_name` | Reply to %@ | Ответ: %@ | Відповідь: %@ |
| `reply_you` | You | Вы | Ви |
| `reply_message` | Message | Сообщение | Повідомлення |
| `reply_deleted` | Deleted message | Удалённое сообщение | Видалене повідомлення |
| `reply_not_found` | The message is not in this chat's history. | Этого сообщения нет в истории чата. | Цього повідомлення немає в історії чату. |
| `reply_not_in_chat` | Not found in this chat | Не найдено в этом чате | Не знайдено в цьому чаті |
| `reply_show_original` | Show original | Показать исходное | Показати оригінал |
| `reply_cancel` | Cancel reply | Отменить ответ | Скасувати відповідь |
| `reply_mode_title` | Quick reply | Быстрый ответ | Швидка відповідь |
| `reply_mode_hint` | What swiping a message does (on the Mac, double-clicking it). | Что делает свайп по сообщению (на Mac — двойной клик). | Що робить свайп по повідомленню (на Mac — подвійний клік). |
| `reply_mode_auto` | Auto: in the chat with people, in a thread with bots | Авто: людям в чат, ботам в тред | Авто: людям у чат, ботам у тред |
| `reply_mode_thread` | In a thread | В тред | У тред |
| `reply_mode_chat` | In the chat, with a quote | В чат, с цитатой | У чат, з цитатою |
| `live_share` | Share Live Location | Транслировать геопозицию | Транслювати геопозицію |
| `live_period_title` | Share your location for… | Транслировать геопозицию… | Транслювати геопозицію… |
| `live_15m` | For 15 minutes | 15 минут | 15 хвилин |
| `live_1h` | For 1 hour | 1 час | 1 годину |
| `live_8h` | For 8 hours | 8 часов | 8 годин |
| `live_24h` | For 24 hours | 24 часа | 24 години |
| `live_mark` | Live | Live | Live |
| `live_until` | Until %@ | До %@ | До %@ |
| `live_updated` | Updated %@ | Обновлено %@ | Оновлено %@ |
| `live_updated_now` | Updated just now | Обновлено только что | Оновлено щойно |
| `live_minutes_ago` (Windows; the others use the platform's relative time) | %@ min ago | %@ мин назад | %@ хв тому |
| `live_hours_ago` (Windows) | %@ h ago | %@ ч назад | %@ год тому |
| `live_ended` | Live location ended | Трансляция завершена | Трансляцію завершено |
| `live_stop` | Stop Sharing | Остановить трансляцию | Зупинити трансляцію |
| `live_bar` | Sharing your location · until %@ | Вы транслируете геопозицию · до %@ | Ви транслюєте геопозицію · до %@ |
| `live_notification_title` (Android) | Sharing your location | Трансляция геопозиции | Трансляція геопозиції |
| `live_notification_text` (Android) | With %1$@ until %2$@ | Для %1$@ до %2$@ | Для %1$@ до %2$@ |
| `live_channel` (Android) | Live location | Трансляция геопозиции | Трансляція геопозиції |
| `live_fallback` | Live location | Трансляция геопозиции | Трансляція геопозиції |
| `live_stop_failed` | Couldn't stop sharing your location. Check the connection and try again. | Не удалось остановить трансляцию геопозиции. Проверьте соединение и попробуйте ещё раз. | Не вдалося зупинити трансляцію геопозиції. Перевірте з'єднання і спробуйте ще раз. |
| `notif_secret` | Secret received | Секрет получен | Секрет отримано |
| `notif_missed_call` | Missed call | Пропущенный звонок | Пропущений дзвінок |
| `call_already_ringing` | A call between you and %@ is already ringing. | Звонок между вами и %@ уже идёт. | Дзвінок між вами та %@ уже триває. |
| `lock_title` | TaoS is locked | TaoS заблокирован | TaoS заблоковано |
| `lock_unlock_face_id` | Unlock with Face ID | Разблокировать по Face ID | Розблокувати за Face ID |
| `lock_unlock_touch_id` | Unlock with Touch ID | Разблокировать по Touch ID | Розблокувати за Touch ID |
| `lock_unlock` | Unlock | Разблокировать | Розблокувати |
| `lock_reason` | Unlock TaoS to see your messages. | Разблокируйте TaoS, чтобы увидеть сообщения. | Розблокуйте TaoS, щоб побачити повідомлення. |
| `lock_prompt_title` (Android) | Unlock TaoS | Разблокировка TaoS | Розблокування TaoS |
| `NSFaceIDUsageDescription` (iOS Info.plist) | TaoS uses Face ID to unlock itself. | TaoS использует Face ID, чтобы разблокироваться. | TaoS використовує Face ID, щоб розблоковуватися. |
| `lock_no_passcode` | App lock is off: this device has no passcode. Set one in the system settings and TaoS will lock itself. | Блокировка не работает: на устройстве нет код-пароля. Задайте его в настройках системы, и TaoS будет блокироваться. | Блокування не працює: на пристрої немає код-пароля. Задайте його в налаштуваннях системи, і TaoS блокуватиметься. |
| `owner_check_title` (Android prompt) | Confirm it's you | Подтвердите, что это вы | Підтвердьте, що це ви |
| `owner_check_reason` (Android `owner_check_subtitle`) | Confirm it's you to continue. | Подтвердите, что это вы, чтобы продолжить. | Підтвердьте, що це ви, щоб продовжити. |
| `owner_check_reason_transfer` (Mac) | show the account transfer code | показать код переноса аккаунта | показати код перенесення акаунта |
| `owner_check_reason_erase` (Mac) | erase another device | стереть другое устройство | стерти інший пристрій |
| `owner_check_reason_reissue` (Mac) | reissue the account's keys | перевыпустить ключи аккаунта | перевипустити ключі акаунта |
| `owner_check_reason_delete` (Mac) | delete the account | удалить аккаунт | видалити акаунт |
| `owner_check_no_passcode_title` (Android `owner_check_no_lock_title`) | This device has no passcode (Android: …no screen lock) | На этом устройстве нет код-пароля (Android: …блокировки экрана) | На цьому пристрої немає код-пароля (Android: …блокування екрана) |
| `owner_check_no_passcode_body` (Android `owner_check_no_lock_message`) | Anyone holding this device can do this. Set a passcode (Android: a screen lock) in the system settings to protect your account. | Это может сделать любой, у кого в руках это устройство. Задайте код-пароль (Android: блокировку экрана) в настройках системы, чтобы защитить аккаунт. | Це може зробити будь-хто, у кого в руках цей пристрій. Задайте код-пароль (Android: блокування екрана) у налаштуваннях системи, щоб захистити акаунт. |
| `owner_check_show_anyway` | Show Anyway | Всё равно показать | Усе одно показати |
| `owner_check_continue_anyway` | Continue Anyway | Всё равно продолжить | Усе одно продовжити |
| `notifications_hide_text` | Hide message text in notifications | Скрывать текст сообщений в уведомлениях | Приховувати текст повідомлень у сповіщеннях |
| `notifications_hide_text_footer` | Notifications show who wrote, but not what. | Уведомления показывают, кто написал, но не что. | Сповіщення показують, хто написав, але не що. |
| `settings_privacy` | Privacy & Security | Конфиденциальность и безопасность | Конфіденційність і безпека |
| `settings_app_lock` | App Lock | Блокировка приложения | Блокування застосунку |
| `settings_app_lock_on` | On — %@ | Включена — %@ | Увімкнено — %@ |
| `lock_method_passcode` | device passcode | код-пароль устройства | код-пароль пристрою |
| `lock_method_biometrics` (Android) | biometrics or screen lock | биометрия или блокировка экрана | біометрія або блокування екрана |
| `settings_app_lock_footer` | TaoS locks when you have been away from it for more than a minute, and every time it starts. | TaoS блокируется, если вы ушли из неё больше чем на минуту, и при каждом запуске. | TaoS блокується, якщо ви пішли з неї більше ніж на хвилину, і під час кожного запуску. |
| `settings_app_lock_footer_interval` | Once you unlock TaoS, it doesn't ask again for the interval the server sets (%@), even after it restarts. Then it locks every time it starts and when you have been away from it for more than a minute. Restarting the phone always locks it. | После разблокировки TaoS не спрашивает снова в течение интервала, который задаёт сервер (%@), даже после перезапуска. Потом TaoS блокируется при каждом запуске и если вы ушли из неё больше чем на минуту. После перезагрузки телефона TaoS блокируется всегда. | Після розблокування TaoS не питає знову протягом інтервалу, який задає сервер (%@), навіть після перезапуску. Потім TaoS блокується під час кожного запуску і якщо ви пішли з неї більше ніж на хвилину. Після перезавантаження телефона TaoS блокується завжди. |
| `wiped_title` | This device was erased | Это устройство стёрто | Цей пристрій стерто |
| `wiped_body_admin` | The server's administrator erased TaoS on this device. The account, its messages and files are no longer here. | Администратор сервера стёр TaoS на этом устройстве. Аккаунта, его сообщений и файлов здесь больше нет. | Адміністратор сервера стер TaoS на цьому пристрої. Акаунта, його повідомлень і файлів тут більше немає. |
| `wiped_body_account` | TaoS on this device was erased from another device of your account. The account, its messages and files are no longer here. | TaoS на этом устройстве стёрт с другого устройства вашего аккаунта. Аккаунта, его сообщений и файлов здесь больше нет. | TaoS на цьому пристрої стерто з іншого пристрою вашого акаунта. Акаунта, його повідомлень і файлів тут більше немає. |
| `wiped_next` | To use TaoS here again, transfer your account from another device or use a new invitation. | Чтобы снова пользоваться TaoS здесь, перенесите аккаунт с другого устройства или воспользуйтесь новым приглашением. | Щоб знову користуватися TaoS тут, перенесіть акаунт з іншого пристрою або скористайтеся новим запрошенням. |
| `wiped_continue` | Continue | Продолжить | Продовжити |
| `devices_title` | Devices | Устройства | Пристрої |
| `devices_this` | This device | Это устройство | Цей пристрій |
| `devices_others` | Other Devices | Другие устройства | Інші пристрої |
| `devices_erased_header` | Erased | Стёртые | Стерті |
| `devices_last_seen` | Last active %@ | Последняя активность: %@ | Остання активність: %@ |
| `devices_erase` | Erase… | Стереть… | Стерти… |
| `devices_erase_confirm_title` | Erase “%@”? | Стереть «%@»? | Стерти «%@»? |
| `devices_erase_confirm_body` | Everything TaoS keeps on that device — the account, messages and files — will be erased as soon as it is online. This can't be undone. | Всё, что TaoS хранит на том устройстве, — аккаунт, сообщения и файлы — будет стёрто, как только оно появится в сети. Это нельзя отменить. | Усе, що TaoS зберігає на тому пристрої, — акаунт, повідомлення й файли — буде стерто, щойно він з'явиться в мережі. Це не можна скасувати. |
| `devices_erase_button` | Erase | Стереть | Стерти |
| `devices_erasing` | Erasing — waiting for the device to come online | Стирается — ждём, когда устройство появится в сети | Стирається — чекаємо, коли пристрій з'явиться в мережі |
| `devices_erased` | Erased %@ | Стёрто %@ | Стерто %@ |
| `devices_footer` | Lost a device? Erase it here: TaoS on it erases the account, messages and files the next time it goes online. | Потеряли устройство? Сотрите его здесь: TaoS на нём удалит аккаунт, сообщения и файлы, как только устройство выйдет в сеть. | Загубили пристрій? Зітріть його тут: TaoS на ньому видалить акаунт, повідомлення й файли, щойно пристрій вийде в мережу. |
| `keys_reissue` | Reissue Keys… | Перевыпустить ключи… | Перевипустити ключі… |
| `keys_reissue_confirm_title` | Reissue the account's keys? | Перевыпустить ключи аккаунта? | Перевипустити ключі акаунта? |
| `keys_reissue_confirm_body` | The new keys go to: %@. Any other device keeps only the old keys and can no longer use the account. Contacts take the new keys without a notice. | Новые ключи получат: %@. Остальные устройства сохранят только старые ключи и больше не смогут работать с аккаунтом. Контакты примут новые ключи без уведомления. | Нові ключі отримають: %@. Інші пристрої збережуть лише старі ключі й більше не зможуть працювати з акаунтом. Контакти приймуть нові ключі без сповіщення. |
| `keys_left_behind` | The account's keys will change. These devices won't get the new ones and will have to be connected again: %@. | Ключи аккаунта сменятся. Эти устройства не получат новых, и их придётся подключить заново: %@. | Ключі акаунта зміняться. Ці пристрої не отримають нових, і їх доведеться підключити знову: %@. |
| `keys_reissue_button` | Reissue | Перевыпустить | Перевипустити |
| `keys_reissued` | The account's keys were reissued. | Ключи аккаунта перевыпущены. | Ключі акаунта перевипущено. |
| `keys_reissue_failed` | Could not reissue the keys: %@ | Не удалось перевыпустить ключи: %@ | Не вдалося перевипустити ключі: %@ |
| `keys_reissue_footer` | If a device or a transfer code may be in the wrong hands, erase that device and reissue the keys: your other devices get new ones, and whatever still holds the old keys loses the account. | Если устройство или код переноса могли попасть в чужие руки, сотрите это устройство и перевыпустите ключи: ваши остальные устройства получат новые, а всё, у чего остались старые ключи, потеряет аккаунт. | Якщо пристрій або код перенесення могли потрапити в чужі руки, зітріть цей пристрій і перевипустіть ключі: ваші інші пристрої отримають нові, а все, що має старі ключі, втратить акаунт. |
| `wiped_body_keys` | The account's keys were reissued on another device, and this device did not get the new ones. The account, its messages and files are no longer here. | Ключи аккаунта перевыпущены на другом устройстве, а это устройство новых не получило. Аккаунта, его сообщений и файлов здесь больше нет. | Ключі акаунта перевипущено на іншому пристрої, а цей пристрій нових не отримав. Акаунта, його повідомлень і файлів тут більше немає. |
| `block_contact` | Block %@ | Заблокировать %@ | Заблокувати %@ |
| `unblock_contact` | Unblock %@ | Разблокировать %@ | Розблокувати %@ |
| `block_confirm_title` | Block %@? | Заблокировать %@? | Заблокувати %@? |
| `block_confirm_body` | Messages, calls and contact requests from %1$@ will stop reaching you, and %1$@ will be told so on the next try. You can unblock at any time. | Сообщения, звонки и запросы в контакты от %1$@ перестанут до вас доходить, а %1$@ при следующей попытке узнает об этом. Разблокировать можно в любой момент. | Повідомлення, дзвінки й запити в контакти від %1$@ перестануть до вас доходити, а %1$@ під час наступної спроби дізнається про це. Розблокувати можна будь-коли. |
| `block_button` | Block | Заблокировать | Заблокувати |
| `unblock_button` | Unblock | Разблокировать | Розблокувати |
| `blocked_composer` | You blocked %@. | Вы заблокировали %@. | Ви заблокували %@. |
| `blocked_by_peer` | Not delivered: %@ has blocked you. | Не доставлено: вы в списке заблокированных у %@. | Не доставлено: ви в списку заблокованих у %@. |
| `blocks_failed` | Couldn't change the block list: %@ | Не удалось изменить список заблокированных: %@ | Не вдалося змінити список заблокованих: %@ |
| `blocked_list_title` | Blocked | Заблокированные | Заблоковані |
| `blocked_list_empty` | Nobody is blocked. | Никто не заблокирован. | Ніхто не заблокований. |
| `blocked_message_collapsed` | Message from a blocked person | Сообщение от заблокированного | Повідомлення від заблокованого |
| `blocked_message_show` | Show | Показать | Показати |
| `blocked_message_show_hint` | Shows the message. | Показывает сообщение. | Показує повідомлення. |
| `report_contact` | Report %@… | Пожаловаться на %@… | Поскаржитися на %@… |
| `report_message` | Report… | Пожаловаться… | Поскаржитися… |
| `report_app` | Report This App… | Пожаловаться на приложение… | Поскаржитися на застосунок… |
| `report_title` | Report to the Server's Administrator | Жалоба администратору сервера | Скарга адміністраторові сервера |
| `report_reason_header` | Reason | Причина | Причина |
| `report_reason_spam` | Spam | Спам | Спам |
| `report_reason_abuse` | Abuse or harassment | Оскорбления или травля | Образи або цькування |
| `report_reason_illegal` | Illegal content | Незаконный контент | Незаконний контент |
| `report_reason_other` | Something else | Другое | Інше |
| `report_comment` | What happened? (optional) | Что случилось? (необязательно) | Що сталося? (необов'язково) |
| `report_messages_header` | Messages to include | Приложить сообщения | Додати повідомлення |
| `report_messages_footer` | The administrator receives the key of each message you check and can read all of it — text, attachments, quotes and location. Nothing else from this chat is sent. | Администратор получит ключ каждого отмеченного сообщения и сможет прочитать его целиком — текст, вложения, цитаты и геопозицию. Больше ничего из этого чата не отправляется. | Адміністратор отримає ключ кожного позначеного повідомлення і зможе прочитати його повністю — текст, вкладення, цитати й геопозицію. Більше нічого з цього чату не надсилається. |
| `report_also_block` | Also block %@ | Заодно заблокировать %@ | Заразом заблокувати %@ |
| `report_send` | Send Report | Отправить жалобу | Надіслати скаргу |
| `report_sent` | Report sent to the server's administrator. | Жалоба отправлена администратору сервера. | Скаргу надіслано адміністраторові сервера. |
| `report_failed` | Couldn't send the report: %@ | Не удалось отправить жалобу: %@ | Не вдалося надіслати скаргу: %@ |
| `report_too_many` | Too many reports today. Try again tomorrow. | Слишком много жалоб за сегодня. Попробуйте завтра. | Забагато скарг за сьогодні. Спробуйте завтра. |
| `welcome_body` | TaoS works on your own server. Join it with an invitation, or move your account here from another device. | TaoS работает на вашем собственном сервере. Подключитесь к нему по приглашению или перенесите сюда аккаунт с другого устройства. | TaoS працює на вашому власному сервері. Під'єднайтеся до нього за запрошенням або перенесіть сюди акаунт з іншого пристрою. |
| `welcome_invitation` | I Have an Invitation | У меня есть приглашение | У мене є запрошення |
| `welcome_transfer` | Transfer from Another Device | Перенести с другого устройства | Перенести з іншого пристрою |
| `invite_title` | Invitation | Приглашение | Запрошення |
| `invite_body` | Scan the invitation's Baukode or paste its link. | Отсканируйте баукод приглашения или вставьте ссылку на него. | Відскануйте баукод запрошення або вставте посилання на нього. |
| `invite_field` | Invitation link | Ссылка-приглашение | Посилання-запрошення |
| `invite_scan` | Scan Baukode | Сканировать баукод | Сканувати баукод |
| `invite_need_link` | Paste the whole invitation link or scan its Baukode: the code alone doesn't say which server it is for. | Вставьте ссылку-приглашение целиком или отсканируйте её баукод: по одному коду не понять, к какому серверу он относится. | Вставте посилання-запрошення повністю або відскануйте його баукод: із самого коду не зрозуміло, до якого сервера він належить. |
| `invite_https_only` | This link points to a server without HTTPS. TaoS connects only over HTTPS. | Ссылка ведёт на сервер без HTTPS. TaoS подключается только по HTTPS. | Посилання веде на сервер без HTTPS. TaoS під'єднується лише через HTTPS. |
| `transfer_no_server` | This transfer code is from an older TaoS. Update TaoS on the other device and show a new code. | Этот код переноса — из старой версии TaoS. Обновите TaoS на другом устройстве и покажите новый код. | Цей код перенесення — зі старої версії TaoS. Оновіть TaoS на іншому пристрої та покажіть новий код. |
| `transfer_key_chain_unknown` | This account's key chain has not come from the server yet. Connect to the server and try again. | Цепочка ключей аккаунта ещё не получена с сервера. Подключитесь к серверу и попробуйте снова. | Ланцюжок ключів акаунта ще не отримано із сервера. Підключіться до сервера та спробуйте ще раз. |
| `transfer_v2_scan_hint` | Scan this code with TaoS on your new device. | Отсканируйте этот код в TaoS на новом устройстве. | Відскануйте цей код у TaoS на новому пристрої. |
| `transfer_v2_waiting` | Waiting for the new device… | Ждём новое устройство… | Чекаємо на новий пристрій… |
| `transfer_v2_copy_link` | Copy Link | Скопировать ссылку | Скопіювати посилання |
| `transfer_v2_link_copied` | Transfer link copied. | Ссылка переноса скопирована. | Посилання перенесення скопійовано. |
| `transfer_v2_add_title` | Add “%@”? | Добавить «%@»? | Додати «%@»? |
| `transfer_v2_add_body` | The new device must show the code %@. Add it only if it shows the same code: it gets this account. | Новое устройство должно показывать код %@. Добавляйте, только если код тот же: устройство получит этот аккаунт. | Новий пристрій має показувати код %@. Додавайте, лише якщо код той самий: пристрій отримає цей акаунт. |
| `transfer_v2_add` | Add | Добавить | Додати |
| `transfer_v2_sending` | Sending… | Отправляем… | Надсилаємо… |
| `transfer_v2_delivered` | The account is on “%@” now. | Аккаунт теперь на «%@». | Акаунт тепер на «%@». |
| `transfer_v2_wrong_answer` | Somebody else answered this transfer code. Nothing was sent. Show a new code. | На этот код переноса ответил кто-то другой. Ничего не отправлено. Покажите новый код. | На цей код перенесення відповів хтось інший. Нічого не надіслано. Покажіть новий код. |
| `transfer_v2_code_title` | Code %@ | Код %@ | Код %@ |
| `transfer_v2_code_body` | Confirm this code on your other device. | Подтвердите этот код на другом устройстве. | Підтвердіть цей код на іншому пристрої. |
| `transfer_v2_taken` | This transfer code was already used. Show a new one on the other device. | Этот код переноса уже использован. Покажите новый на другом устройстве. | Цей код перенесення вже використано. Покажіть новий на іншому пристрої. |
| `transfer_v2_cancelled` | The other device cancelled the transfer. | Другое устройство отменило перенос. | Інший пристрій скасував перенесення. |
| `transfer_v2_expired` | This transfer code has expired. Show a new one on the other device. | Срок этого кода переноса истёк. Покажите новый на другом устройстве. | Термін дії цього коду перенесення минув. Покажіть новий на іншому пристрої. |
| `transfer_v2_unreadable` | This transfer did not come through. Show a new code on the other device. | Перенос не удался. Покажите новый код на другом устройстве. | Перенесення не вдалося. Покажіть новий код на іншому пристрої. |
| `transfer_v2_not_a_link` | This is not a TaoS transfer code. | Это не код переноса TaoS. | Це не код перенесення TaoS. |
| `replace_account_title` | Replace this account? | Заменить аккаунт? | Замінити акаунт? |
| `replace_account_message` | This transfer moves account %@ on %@ to this device and replaces “%@” here: its keys leave this device. Messages you sent from the old account stay on the server. | Этот перенос переместит на это устройство аккаунт %1$@ с сервера %2$@ и заменит здешний, «%3$@»: его ключи покинут это устройство. Сообщения, отправленные со старого аккаунта, останутся на сервере. | Це перенесення перемістить на цей пристрій акаунт %1$@ із сервера %2$@ і замінить тутешній, «%3$@»: його ключі залишать цей пристрій. Повідомлення, надіслані зі старого акаунта, залишаться на сервері. |
| `transfer_other_keys_title` | Replace this account's keys? | Заменить ключи аккаунта? | Замінити ключі акаунта? |
| `transfer_other_keys_message` | This transfer brings other keys for “%@” on %@. Replace the keys here only if you reissued them yourself on your other device. | В этом переносе — другие ключи для «%1$@» на %2$@. Заменяйте ключи здесь, только если вы сами перевыпустили их на другом своём устройстве. | У цьому перенесенні — інші ключі для «%1$@» на %2$@. Замінюйте ключі тут, лише якщо ви самі перевипустили їх на іншому своєму пристрої. |
| `transfer_other_server_title` | Move this account to another server? | Перенести аккаунт на другой сервер? | Перенести акаунт на інший сервер? |
| `transfer_other_server_message` | This transfer moves “%@” to %@; it is on %@ now. Continue only if you moved the account yourself. | Этот перенос переместит «%1$@» на %2$@; сейчас аккаунт на %3$@. Продолжайте, только если вы сами переносите аккаунт. | Це перенесення перемістить «%1$@» на %2$@; зараз акаунт на %3$@. Продовжуйте, лише якщо ви самі переносите акаунт. |
| `transfer_opened_link_title` | Use this account? | Использовать этот аккаунт? | Використати цей акаунт? |
| `transfer_opened_link_message` | This link sets up account %@ on %@ on this device. Continue only if you made it yourself on your own device: whoever made it holds the account's keys. | Эта ссылка настроит на этом устройстве аккаунт %1$@ с сервера %2$@. Продолжайте, только если вы сами создали её на своём устройстве: у того, кто её создал, есть ключи аккаунта. | Це посилання налаштує на цьому пристрої акаунт %1$@ із сервера %2$@. Продовжуйте, лише якщо ви самі створили його на своєму пристрої: той, хто його створив, має ключі акаунта. |
| `server_moved` | Server moved to %@. | Сервер переехал на %@. | Сервер переїхав на %@. |
| `local_store_rebuilt` | Local data couldn't be opened and was loaded again from the server. | Локальные данные не открылись и заново загружены с сервера. | Локальні дані не відкрилися й наново завантажені з сервера. |
| `local_store_migrating` | Encrypting local data… | Шифруем локальные данные… | Шифруємо локальні дані… |
| `frozen_title` | Your account was switched off by the server's administrator | Администратор сервера отключил ваш аккаунт | Адміністратор сервера вимкнув ваш акаунт |
| `frozen_body` | Your messages and files are kept, but you can't send or receive anything. TaoS checks from time to time and opens again as soon as the administrator switches the account back on. | Ваши сообщения и файлы сохранены, но отправлять и получать ничего нельзя. TaoS время от времени проверяет и откроется снова, как только администратор включит аккаунт. | Ваші повідомлення й файли збережено, але надсилати й отримувати нічого не можна. TaoS час від часу перевіряє й відкриється знову, щойно адміністратор увімкне акаунт. |
| `frozen_since` | Switched off %@ | Отключён %@ | Вимкнено %@ |
| `frozen_check` | Check Again | Проверить снова | Перевірити знову |
| `frozen_still` | The account is still switched off. | Аккаунт всё ещё отключён. | Акаунт досі вимкнено. |
| `frozen_contact_badge` | Switched off | Отключён | Вимкнений |
| `frozen_contact_info` | The server's administrator switched this account off. Nothing you send reaches it. | Администратор сервера отключил этот аккаунт. Ничего из отправленного до него не дойдёт. | Адміністратор сервера вимкнув цей акаунт. Нічого з надісланого до нього не дійде. |
| `frozen_composer` | This account is switched off. | Этот аккаунт отключён. | Цей акаунт вимкнено. |
| `frozen_peer` | Not delivered: this account is switched off. | Не доставлено: этот аккаунт отключён. | Не доставлено: цей акаунт вимкнено. |
| `keys_left_out_title` | This account's keys were reissued on another device | Ключи этого аккаунта перевыпущены на другом устройстве | Ключі цього акаунта перевипущено на іншому пристрої |
| `keys_left_out_body` | This device did not get the new keys, so it has stopped connecting. Its messages and keys stay here until you choose. | Это устройство не получило новые ключи и перестало подключаться. Его сообщения и ключи остаются здесь, пока вы не решите. | Цей пристрій не отримав нових ключів і перестав підключатися. Його повідомлення й ключі залишаються тут, доки ви не вирішите. |
| `keys_left_out_erase` | It was me — erase this device | Это я — стереть это устройство | Це я — стерти цей пристрій |
| `keys_left_out_not_me` | It wasn't me | Это не я | Це не я |
| `keys_left_out_not_me_body` | Someone else may have this account. On another device of yours that still works, reissue the keys again (Settings › Devices › Reissue Keys…) and erase the devices you don't recognise. If you have no other device, contact this server's administrator. | Возможно, аккаунтом владеет кто-то ещё. На другом своём устройстве, которое ещё работает, перевыпустите ключи заново (Настройки › Устройства › Перевыпустить ключи…) и сотрите устройства, которых вы не знаете. Если других устройств нет, напишите администратору сервера. | Можливо, акаунтом володіє хтось інший. На іншому своєму пристрої, який ще працює, перевипустіть ключі знову (Налаштування › Пристрої › Перевипустити ключі…) і зітріть пристрої, яких ви не знаєте. Якщо інших пристроїв немає, напишіть адміністраторові сервера. |
| `device_key_bound_title` | This device's ID is taken by another installation | ID этого устройства занят другой установкой | ID цього пристрою зайнятий іншою інсталяцією |
| `device_key_bound_body` | Another installation of TaoS registered this device's ID on the server first. If it isn't yours, someone may have this account's keys. Move this device to a new ID, then erase the old one in Settings › Devices; that reissues the keys. | Другая установка TaoS первой зарегистрировала ID этого устройства на сервере. Если это не ваша установка, у кого-то могут быть ключи этого аккаунта. Переведите это устройство на новый ID, затем сотрите старый в Настройках › Устройства — ключи будут перевыпущены. | Інша інсталяція TaoS першою зареєструвала ID цього пристрою на сервері. Якщо це не ваша інсталяція, хтось може мати ключі цього акаунта. Переведіть цей пристрій на новий ID, потім зітріть старий у Налаштуваннях › Пристрої — ключі буде перевипущено. |
| `device_key_bound_move` | Move to a New ID | Перейти на новый ID | Перейти на новий ID |
| `device_key_bound_moved` | This device has a new ID. Erase the old one in Settings › Devices. | У этого устройства новый ID. Сотрите старый в Настройках › Устройства. | Цей пристрій має новий ID. Зітріть старий у Налаштуваннях › Пристрої. |
| `device_key_bound_failed` | Couldn't move to a new ID: %@ | Не удалось перейти на новый ID: %@ | Не вдалося перейти на новий ID: %@ |
| `key_reissued_footnote` | %@ reissued their keys. Compare the safety code again to mark them verified. | %@ перевыпустил(а) ключи. Сверьте код безопасности снова, чтобы отметить контакт проверенным. | %@ перевипустив(-ла) ключі. Звірте код безпеки знову, щоб позначити контакт перевіреним. |
| `key_reissued_ok` | OK | ОК | ОК |
| `key_unsigned_footnote` | %@ has no signed key yet. Sending is paused until you compare the safety code or accept the key. | У %@ ещё нет подписанного ключа. Отправка приостановлена, пока вы не сверите код безопасности или не примете ключ. | %@ ще не має підписаного ключа. Надсилання призупинено, доки ви не звірите код безпеки або не приймете ключ. |
| `key_unsigned_toast` | %@ has no signed key yet. | У %@ ещё нет подписанного ключа. | %@ ще не має підписаного ключа. |
| `key_unsigned_accept` | Accept Key | Принять ключ | Прийняти ключ |
| `we_membership_unknown` | We's member list is not signed yet; the message waits. | Список участников We ещё не подписан; сообщение ждёт. | Список учасників We ще не підписано; повідомлення чекає. |

The broker's pages (`Server/web/server-admin.html`, `Server/web/invite.html`):

| Id | English | Русский | Українська |
|---|---|---|---|
| `admin_address` | Address | Адрес | Адреса |
| `admin_no_address` | No address set. Invitation links and notification avatars need TAO_PUBLIC_BASE_URL. | Адрес не задан. Для ссылок-приглашений и аватаров в уведомлениях нужен TAO_PUBLIC_BASE_URL. | Адресу не задано. Для посилань-запрошень і аватарів у сповіщеннях потрібен TAO_PUBLIC_BASE_URL. |
| `admin_erase` | Erase… | Стереть… | Стерти… |
| `admin_erase_all` | Erase All Devices… | Стереть все устройства… | Стерти всі пристрої… |
| `admin_erase_confirm` | Erase “%1$@” of %2$@? Everything TaoS keeps on it will be erased as soon as it is online. This can't be undone. | Стереть «%1$@» (%2$@)? Всё, что TaoS на нём хранит, будет стёрто, как только оно появится в сети. Это нельзя отменить. | Стерти «%1$@» (%2$@)? Усе, що TaoS на ньому зберігає, буде стерто, щойно він з'явиться в мережі. Це не можна скасувати. |
| `admin_erase_all_confirm` | Erase every device of %@? Everything TaoS keeps on them will be erased as soon as they are online. This can't be undone. | Стереть все устройства %@? Всё, что TaoS на них хранит, будет стёрто, как только они появятся в сети. Это нельзя отменить. | Стерти всі пристрої %@? Усе, що TaoS на них зберігає, буде стерто, щойно вони з'являться в мережі. Це не можна скасувати. |
| `admin_wipe_ordered` | Erasing since %@ | Стирается с %@ | Стирається з %@ |
| `admin_wipe_done` | Erased %@ | Стёрто %@ | Стерто %@ |
| `admin_reports` | Reports | Жалобы | Скарги |
| `admin_reports_empty` | No open reports. | Открытых жалоб нет. | Відкритих скарг немає. |
| `admin_report_verified` | Verified | Подтверждено | Підтверджено |
| `admin_report_unverified` | As the reporter wrote it | Со слов автора жалобы | Зі слів автора скарги |
| `admin_report_resolve` | Resolve | Закрыть | Закрити |
| `admin_report_resolved` | Resolved %@ | Закрыта %@ | Закрито %@ |
| `admin_freeze` | Freeze Account… | Заморозить аккаунт… | Заморозити акаунт… |
| `admin_freeze_confirm` | Freeze %@? Every device of the account shows that the server's administrator switched it off, and nothing sent to it is delivered until you unfreeze it. Nothing is deleted. | Заморозить %@? На всех устройствах аккаунта появится сообщение, что администратор сервера его отключил, и ничего отправленное ему не доставляется, пока вы его не разморозите. Ничего не удаляется. | Заморозити %@? На всіх пристроях акаунта з'явиться повідомлення, що адміністратор сервера його вимкнув, і нічого надіслане йому не доставляється, доки ви його не розморозите. Нічого не видаляється. |
| `admin_frozen` | Frozen %@ | Заморожен %@ | Заморожено %@ |
| `admin_unfreeze` | Unfreeze | Разморозить | Розморозити |
| `admin_frozen_list` | Frozen accounts | Замороженные аккаунты | Заморожені акаунти |
| `admin_report_freeze` | Freeze and Resolve | Заморозить и закрыть | Заморозити й закрити |
| `admin_report_frozen` | Account frozen | Аккаунт заморожен | Акаунт заморожено |
| `admin_files` | Files | Файлы | Файли |
| `admin_files_scan` | Check Files | Проверить файлы | Перевірити файли |
| `admin_files_unreferenced` | Not in any message | Ни в одном сообщении | У жодному повідомленні |
| `admin_files_untracked` | Uploaded before references were kept | Загружены до учёта ссылок | Завантажені до обліку посилань |
| `admin_files_missing` | Missing on disk | Нет на диске | Немає на диску |
| `admin_files_stray` | On disk without a record | На диске без записи | На диску без запису |
| `invite_page_type_link` | On another device, type this link: | На другом устройстве наберите эту ссылку: | На іншому пристрої наберіть це посилання: |
| `settings_chats` | Chats | Чаты | Чати |
| `settings_link_previews` | Link Previews | Превью ссылок | Прев'ю посилань |
| `settings_link_previews_footer` | In personal chats, TaoS loads the title and picture of links from this device, and the site sees your IP address. Off: no requests, links stay plain text. Applies to all your devices. | В личных чатах TaoS загружает заголовок и картинку ссылок с этого устройства, и сайт видит ваш IP-адрес. Выключено: никаких запросов, ссылки остаются текстом. Действует на всех ваших устройствах. | В особистих чатах TaoS завантажує заголовок і зображення посилань із цього пристрою, і сайт бачить вашу IP-адресу. Вимкнено: жодних запитів, посилання лишаються текстом. Діє на всіх ваших пристроях. |
| `settings_youtube_in_app` | Play YouTube in TaoS | Смотреть YouTube в TaoS | Дивитися YouTube у TaoS |
| `settings_youtube_in_app_footer` | Videos play in TaoS without your YouTube account. Off: they open in the YouTube app or the browser. Applies to all your devices. | Видео играют в TaoS без вашего аккаунта YouTube. Выключено: они открываются в приложении YouTube или в браузере. Действует на всех ваших устройствах. | Відео грають у TaoS без вашого акаунта YouTube. Вимкнено: вони відкриваються в застосунку YouTube або в браузері. Діє на всіх ваших пристроях. |
| `link_preview_remove` | Remove Link Preview | Убрать превью ссылки | Прибрати прев'ю посилання |
| `link_preview_a11y` | Link: %1$@, %2$@ | Ссылка: %1$@, %2$@ | Посилання: %1$@, %2$@ |
| `link_open_browser` | Open in Browser | Открыть в браузере | Відкрити в браузері |
| `youtube_a11y` | YouTube video: %@ | Видео YouTube: %@ | Відео YouTube: %@ |
| `youtube_watch` | Watch in TaoS | Смотреть в TaoS | Дивитися в TaoS |
| `youtube_open` | Open in YouTube | Открыть в YouTube | Відкрити в YouTube |
| `youtube_unavailable` | Video unavailable | Видео недоступно | Відео недоступне |
| `youtube_cant_play` | This video can't be played in TaoS. | Это видео нельзя посмотреть в TaoS. | Це відео не можна переглянути в TaoS. |
| `mute` | Mute | Выключить звук | Вимкнути звук |
| `unmute` | Unmute | Включить звук | Увімкнути звук |
| `mute_hour` | For an hour | На час | На годину |
| `mute_morning` | Until morning | До утра | До ранку |
| `mute_forever` | Forever | Навсегда | Назавжди |
| `notifications_on` | On | Включены | Увімкнено |
| `mute_until` | Muted until %@ | Без звука до %@ | Без звуку до %@ |
| `muted_forever` | Muted | Без звука | Без звуку |
| `muted_label` | Muted chat | Чат без звука | Чат без звуку |
| `muted_by_admin` | Set by the server admin. You can change it. | Так настроил администратор сервера. Вы можете это изменить. | Так налаштував адміністратор сервера. Ви можете це змінити. |
| `mute_footer` | You will not be notified of new messages in this chat on any of your devices. Calls still ring. The server and its admin can see which chats you muted. | О новых сообщениях этого чата не будет уведомлений ни на одном вашем устройстве. Звонки по-прежнему звучат. Сервер и его администратор видят, в каких чатах вы выключили звук. | Про нові повідомлення цього чату не буде сповіщень на жодному вашому пристрої. Дзвінки, як і раніше, звучать. Сервер і його адміністратор бачать, у яких чатах ви вимкнули звук. |
| `mute_failed` | Couldn't change the notifications of this chat: %@ | Не удалось изменить уведомления этого чата: %@ | Не вдалося змінити сповіщення цього чату: %@ |
| `system_chat_muted_until` | The server admin muted the chat “%1$@” until %2$@. | Администратор сервера выключил звук чата «%1$@» до %2$@. | Адміністратор сервера вимкнув звук чату «%1$@» до %2$@. |
| `system_chat_muted` | The server admin muted the chat “%1$@”. | Администратор сервера выключил звук чата «%1$@». | Адміністратор сервера вимкнув звук чату «%1$@». |
| `system_chat_unmuted` | The server admin unmuted the chat “%1$@”. | Администратор сервера включил звук чата «%1$@». | Адміністратор сервера увімкнув звук чату «%1$@». |
| `unlock_to_reply` | Unlock TaoS to send your reply. | Разблокируйте TaoS, чтобы отправить ответ. | Розблокуйте TaoS, щоб надіслати відповідь. |
| `reply_not_sent` | Your reply was not sent. Open the chat to try again. | Ответ не отправлен. Откройте чат, чтобы повторить. | Відповідь не надіслано. Відкрийте чат, щоб повторити. |

## Windows

Where the Windows client differs; everything else is as the sections above and the Apple clients have it.

- **Chats** are read in pages, off the UI thread, and again only when the chat changed: triggers in the local store count
  each chat's changes (`chat_changes`). Search runs off the UI thread, 250 ms after the last key.
- **Notifications** have a reply box and Mark as Read only with `chat-mute`. A reply's message id is made from the message it
  answers and its words, so an answer Windows hands over twice is one message. A secret has neither. There is no app lock.
- **Link previews**: every resolved address must be public and the connection goes to the address that was checked, on every
  redirect. YouTube plays in a private WebView2 window without the person's cookies.
- **Several accounts**: one page per account, all of them receiving. The first account stays where it always was; others live in
  `spaces/<slot>` with their own keys and store key. An erase first reads the registry, and what it cannot rule out counts as
  another account: then only this account's own files and keys go. An unreadable key, registry or store is never "no account".
- **Voice notes** are not transcribed here: Windows has no on-device recogniser this client could ship with, and no sound is
  sent anywhere for it. Transcripts that come with a message are shown and copied.
- **Drag and drop** takes files, pictures, text and links anywhere over a chat or a thread; nothing is sent by it.
- **Calls** have the engine of the Apple clients, the card with an agent's tiles, the window and the ringing notification, but are **switched off**
  until a real one has passed ([windows-calls.md](windows-calls.md)): no call buttons, no ringing and no `calls=1`. Call lines and
  call summaries in chats are shown. When they are on, calls ring only while TaoS runs, the camera is held while the PC is locked, and a call
  whose frames cannot be encrypted or decrypted ends with those words.

## The new-version notice (Windows)

As on the Mac and Android: ten seconds after the launch and then every six hours the client asks the download page for
`GET /download/windows/latest`, with the download token and nothing else, no account, device or version. A redirect, a refusal
or anything that is not a release is no answer, and it asks again in half an hour. A newer build stamp shows a bar over the chats;
**Open** opens the download page in the browser. Nothing is downloaded or started. Closed, the bar stays closed until the next
check; Settings turns the checks off. The address and the token come in at build time (`Client/TaoWindows/README.md`); a build
without them never asks and shows no setting.

## Validation Commands

Each part of the repository has its own suite; they are independent, so run them side by side.

The Apple clients also have `scripts/apple-strings-check.py`. It fails
when a text the app shows is missing from its string catalog, when a catalog entry lacks Russian or
Ukrainian, a plural form or a format argument, and when a plain literal that reads like a text is
neither localized nor listed in `scripts/apple-strings-allowlist.txt` (diagnostics, demo launches,
protocol). Run it after a Debug build made with `SWIFT_EMIT_LOC_STRINGS=YES`:
`scripts/apple-strings-check.py <DerivedData>`.

The shared core's tests:

```bash
cd Client/tao-core && cargo test
```

The bot library's tests:

```bash
cd Bot && uv run pytest
```

Server tests:

```bash
cd Server && cargo test
```

macOS build:

```bash
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoS -destination platform=macOS -derivedDataPath /tmp/taos-macos-derived CODE_SIGNING_ALLOWED=NO build
```

iOS simulator build:

```bash
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoSiOS -destination generic/platform=iOS\ Simulator -derivedDataPath /tmp/taos-ios-derived CODE_SIGNING_ALLOWED=NO build
```

macOS unit tests:

```bash
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoS -destination platform=macOS -derivedDataPath /tmp/taos-macos-derived CODE_SIGNING_ALLOWED=NO test -only-testing:TaoSTests
```

The macOS app is the test host, and a normally launched macOS build shares its
sandbox container and Keychain identity with an installed copy of TaoS. Both
clients therefore detect an XCTest host (and the DEBUG `-TaoSDemoMode YES`
launch) and run **hermetic**: no Keychain access, no snapshot read or write, no
network, no notification registration. Never run the app or the tests on a tree
where that guard is missing, and use demo mode — not a real account — to look at
the UI:

```bash
xcrun simctl launch <sim> <bundle id> -TaoSDemoMode YES -TaoSDemoRoute chat:Mom
```

See `docs/client-ui-implementation.md` for the full flag list and the macOS
equivalent.

Android (from `Client/TaoAndroid`; see its README for the SDK and NDK setup):

```bash
./gradlew :app:assembleDebug :app:testDebugUnitTest
./gradlew :app:connectedDebugAndroidTest
```

The instrumented tests uninstall the app afterwards, account included, so run
them on an emulator.
