# Saved Messages, encrypted attachments, and local search

## What ships in the native clients

- **Saved Messages** (Избранное / Збережені повідомлення) is a built-in conversation with your own account, available from the chat list. It does not require subscribing to yourself or adding yourself to the broker roster.
- Notes and attachments synchronize to sibling devices. Saved messages, including their edit/reaction controls, use one quiet self-addressed envelope, never an ordinary message plus a second self-copy. No push notifications or automatic unread increments are generated for Saved.
- Saved history is excluded from the broker's ordinary retained-message limit and the Apple client's ordinary 500-message snapshot window. This does not restore previously deleted/pruned messages.
- New attachments on a broker advertising `encrypted-files` are encrypted separately and referenced by their encrypted message metadata. Receiving/replaying history and searching never downloads those files. Open, Play, Download to View, Share/Save, and Keep Offline are explicit loading actions. Remote media initially shows a filename/download placeholder; old inline media remains readable.
- An **airplane** means **Keep Offline** on this device. Pinning first downloads and verifies the file, durably retains its decryption reference/message metadata, then keeps its encrypted bytes out of all automatic eviction. Apple snapshots also preserve an old pinned peer message and its thread root beyond the normal 500-row window, so its key and navigation do not disappear while the ciphertext remains. Unpinning permits normal cleanup. A pin is not copied to other devices. “Permanent” excludes automatic cleanup, not uninstalling/clearing application data or explicitly deleting its local source history/contact; those deliberate operations can remove the entry/key too.
- Settings has two limits for **unpinned** encrypted files: maximum time since last cache access and maximum total storage (LRU). Defaults: **30 days / 1 GiB**. Offline pins are exempt even if they exceed that budget. Pending local sends and legacy inline attachments are not evicted: deleting their only copy would lose data.
- **Search messages** searches decrypted history retained on the device, globally or within one conversation. Text, captions, filenames, and voice transcript/description metadata are searchable without opening an attachment. A result opens the original retained message, including its thread. No query or plaintext index is sent to the broker. Messages neither retained locally nor available in broker history cannot be recovered by search.

The native implementations target macOS, iOS/iPadOS, Android, and Windows. The small experimental browser client is not covered by this native-client implementation.

## Optional household-server access

When the broker advertises `file-vault`, Settings offers **Allow the server to access files**
(**Разрешить серверу доступ к файлам** / **Дозволити серверу доступ до файлів**).
It is **off by default** and synchronized for the account, not just this device.
The explanation names the configured server (`TAO_FILE_VAULT_LABEL`): Saved files
can be opened in the household browser/app and shown to assistants; chats remain
hidden, and already-shared files remain on the server after switching this off.

- macOS/iOS: the switch is in Settings, above File Cache. Android/Windows: open
  Files/File cache settings; the account-wide switch is above the device cache limits.
- While enabled, ongoing intake comes **only from this device's successful Saved
  sender**, never from a sibling replay/history scan. The full locally retained Saved
  blob history is backfilled **only on the device where the person explicitly turns
  the switch on**, for that action. New devices do not automatically re-share history.
  Changing the configured vault never triggers a historical backfill; new local Saved
  files may go to the new vault. Inline-only attachments are skipped. A reader POST
  proves the account uploaded the file; foreign/removed files cannot be granted.
- A private durable account/server/device/vault outbox retains file metadata/key and
  reuses the same encrypted envelope after a lost response/restart. It never blocks or
  fails the Saved send. The desired switch PUT is also retained/retried; pending OFF
  pauses grants instead of being overwritten by a stale GET. Queue encoding/IO is off
  UI threads and unchanged state is not rewritten. Receivers deduplicate by file ID/content.
  A progress/result line reports files shared.
- The ordinary suppressed E2E grant goes only to the configured vault, without a
  subscription/roster change, self-copy, visible message, unread count or notification.
  Native clients discard this control before contact discovery, including history replay.
- Only that attachment's key/metadata is disclosed. No account private keys, text
  notes/captions outside the attachment, unrelated chats or Saved history are shared.
  Turning off pauses future grants; it does **not** revoke readers, erase server copies
  or claw back keys. A legacy Saved message without a client ID uses its original
  transport ID as a source-reference fallback, without rewriting its signature.

The switch is hidden without a configured existing vault account. Operators set
`TAO_FILE_VAULT_ACCOUNT_ID` and optionally `TAO_FILE_VAULT_LABEL` (default `server`).
The unreleased schema16 migration includes the preference and explicit reader tables;
no schema17 is introduced. See [the protocol](protocol.md#file-vault-optional-household-server-file-access)
for the narrow consent-based messaging exception and SDK receiver contract.

## Privacy and compatibility

Every hosted file gets an independent random AES-256-GCM key and 12-byte nonce. The stored wire bytes are `nonce || ciphertext || 16-byte tag`. A zero-byte file therefore occupies 28 encrypted bytes. The SHA-256 is calculated over these combined encrypted bytes.

The broker receives only ciphertext, generated file IDs, uploader/recipient account IDs, encrypted byte length/digest, and creation time. Filename, MIME type, transcript, plaintext byte count, and decryption key stay inside the E2E message's optional `blob` descriptor. By default a signed download is restricted to the uploader or declared recipient. Explicit opt-in vault readers are additionally authorized as described above; unsubscribe or switching off does not destroy access already shared. The descriptor never supplies an arbitrary URL.

Clients check bounds, SHA-256, AES-GCM authentication, and plaintext length before opening or pinning content. Signed file transports reject redirects. On-device managed file caches store ciphertext rather than a second durable plaintext copy. Opening/exporting a file can create temporary plaintext files for native viewers/share sheets; explicit user exports are outside automatic cache cleanup.

On Apple clients, importing another account archives the previous account's retained local history and restores the incoming account's archive (if present), rather than relabeling old plaintext as belonging to the new identity. Snapshot owner markers protect startup recovery. Identityless old history is preserved as unclaimed, not silently assigned to the next imported identity; backup/ownership failures stop replacement writes. Account archives contain ordinary local decrypted history metadata, not identity private keys. Legacy attachment-store pruning is conservatively suspended when account archives exist so it cannot erase an archived account's only inline attachment copy.

Android and Windows bind their local message stores/search/outbox to the account and server. A proven existing identity claims its legacy database once without moving/deleting DB/WAL files; other identities use separate databases. Unknown legacy ownership is preserved as unclaimed and fails closed, not guessed. Historical rows already mixed by an older application cannot retrospectively be attributed. Windows also archives ambiguous legacy own-profile globals without claiming them: offline first upgrade may show an account placeholder until canonical server profile hydration; proven scoped profiles are preserved.

Server-trusted bots use matching bearer `POST /v1/bot-api/files` and `GET /v1/bot-api/files/{file_id}` routes, with the bot account taken from the token and the same file ACL/quota. Both account-key and token Python clients support explicit `download_encrypted_file`. The existing trust exception is unchanged: a server-trusted bot's message API is plaintext to a broker that holds its identity keys, so files in those bot chats are not E2E **against that broker**, even though the opaque file store itself contains only ciphertext.

New blob messages require upgraded receiving clients/bot code. Bot handlers should use inline `attachment.data` for old messages, or explicitly fetch `attachment.blob` through their client's download helper; parsing does not fetch it automatically. Capability negotiation here describes the broker, not the version of each peer device. Roll out the broker first and update clients/bot handlers together.

Existing signed envelopes are never rewritten. An old inline attachment is already part of its encrypted message and cannot retroactively become a lazy server reference without a migration/copy operation; it remains readable and outside the managed encrypted-file cache. When a broker does not advertise `encrypted-files`, new attachments retain the legacy inline format. The explicit Saved endpoint requires a broker advertising `saved-messages`; ordinary self-sync keeps using `/v1/messages` and remains subject to its normal retention policy.

## Broker operations

The broker uses schema/user_version **16**, migration `0016_saved_messages_and_files.sql`. Deploy the broker before expecting capable clients to use hosted files or Saved:

- `POST /v1/saved-messages`: signed own-account/own-device envelope. Normal message response; persist Saved classification before pruning. Envelope-ID retries are idempotent within the same retention class; reusing an ordinary message ID as Saved (or vice versa) is a conflict.
- `POST /v1/files`: signed JSON `{ "recipient_account_id": "…", "ciphertext": "<base64url>" }`.
- Response: `{ "file_id": "<hex32>", "sha256": "<hex64>", "size_bytes": 1234, "created_at": 1792506388000 }`, where this size is **encrypted** bytes and creation time is Unix milliseconds.
- `GET /v1/files/{file_id}`: signed binary `application/octet-stream`, private/no-store/nosniff. Unknown, foreign, and malformed IDs return 404.
- `POST /v1/bot-api/files` / `GET /v1/bot-api/files/{file_id}`: equivalent bearer-authenticated file operations for the token's bot account. Revoked tokens and inactive canonical bot devices are denied; a caller cannot choose a different owner/device.

A sender must be active and may upload to itself or an accepted peer. The uploader and declared recipient may subsequently download. Saved uploads live under the uploader account's `saved/` directory; ordinary peer uploads under its `chat/` directory, using generated IDs, never supplied filenames.

Configuration (both implementations):

| Variable | Default | Meaning |
|---|---|---|
| `TAO_FILE_DIRECTORY` | Beside the broker database | Ciphertext storage root; use a persistent volume and back it up **with the database** |
| `TAO_FILE_MAX_BYTES` | 64 MiB | Maximum encrypted file size; configurable downward, capped at 64 MiB |
| `TAO_FILE_OWNER_QUOTA_BYTES` | none (`0`; 2 GiB before schema 27) | Aggregate committed ciphertext quota per uploading account, when set |
| `TAO_FILE_VAULT_ACCOUNT_ID` | Unset | Optional existing household-server recipient account; enables discovery/consent APIs |
| `TAO_FILE_VAULT_LABEL` | `server` | User-facing recipient label in the explicit opt-in explanation |

There is deliberately no automatic server file expiry/GC in this slice. Removing a message or unsubscribing does not silently delete another device's source file. Interrupted uploads may leave orphan ciphertext; normal database-insertion failures clean up their newly published file. Request buffering is bounded per request, not a global concurrency/memory quota. Operators should retain normal reverse-proxy concurrency/body/time limits.

See [the protocol](protocol.md#saved-messages-and-encrypted-lazy-files-schema-16) and [the Python bot library](python-bot-library.md) for detailed wire/SDK contracts. Production deployment, client distribution, and physical-device verification are separate release steps; building this feature does not perform them.
