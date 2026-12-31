# Tao Silence for Windows

The Windows client is a native WinUI 3 desktop app with the shared Rust `tao-core` library. It supports importing an existing account, adding contacts, syncing the roster and encrypted history, queued text and attachment sends, reactions, edits, deleting messages for both sides, contact cards, read receipts, threads, pins, search, bot streaming, AI actions, voice recording/playback, video messages, profile names, photos and video avatars, and cross-device self-sync. Message updates are replay-safe across history and inbox delivery. Calls are written but switched off ("Calls" below): this client neither places nor rings them. Images and videos can be staged from files, drag-and-drop, or the clipboard (`docs/client.md`, "Copy and paste of photos and videos"; Windows has no clipboard format for video data, so a video pastes as a file from Explorer), and the message menu copies them: up to ten attachments go as one message (`docs/protocol.md`, "Several attachments"), and a message's photos and videos show as one album grid (`TaoAlbum`, rows of two or three square tiles).

Account keys are kept in Windows Credential Vault. Contacts, message history and the outbox are stored in the app's local SQLite database, one per account and server, with every column that holds message content sealed (AES-256-GCM, the `TSL1` format) under a per-install store key that DPAPI keeps for the current Windows user in `LocalState\local-store.key` (docs/client.md "Local store encryption"). The first start of this version converts an existing database in place, in one transaction; a database that does not open with the key is rebuilt from the server. The file-vault journals are sealed `.tsl` files too, and the decrypted copies opened in other apps live only in `TempState`, emptied at every start and hourly. Windows has no app lock.

## Server address, remote wipe, blocking, reports and frozen accounts

No server is built in (docs/client.md "The server's address"). The first run offers **I Have an Invitation** — a pasted `taos://invite` or `https://<server>/invite/<code>` link or the camera's Baukode, "Server: <host>" from it, the profile name; the code is checked on that server before any keys are made — and **Transfer from Another Device**, whose payload carries `server_url` (written by this client, read through tao-core's `tao_transfer_payload_info_json`; an older one without it says so). There is no server field: Settings shows the server read-only. An address is an `https` origin, normalized through tao-core; `http` only for this PC's loopback, in every build. An install with an account and no stored address (older builds relied on a default) gets the former default written once at launch. Each sync reads `GET /v1/server-info` (startup step 1a): when `public_url` names another address that answers naming itself and knows this account (a signed `GET /v1/accounts/{own}`), the account's database, profile, file and avatar-video caches move to the new address's names and the file-vault journals are sealed anew there (`TaoServerMove`), the address is stored, the client reconnects and the status line says `server_moved`; a failed move is put back and tried again at the next start.

Remote wipe (docs/client.md "Remote wipe"): the live frame `{"type":"wipe"}` or `403 device_wiped` from any signed request erases TaoS here — the acknowledgement `POST /v1/devices/{id}/wiped` is signed first and sent last, and in between go every `TaoSilence` Credential Vault entry, `local-store.key`, every `LocalState` file and folder, `TempState`, the WebView2 user-data folder (`%LOCALAPPDATA%\TaoSilence\WebView2`), notifications and all settings, device id and server included; then the marker `tao-wipe` `{"by","at"}` alone is written and the erased screen shows once (Continue leads to the first run). Anything held open is erased at the next launch, before anything else. Settings › Devices… (when the broker lists `device-wipe`) lists `GET /v1/devices` and erases another device after a confirmation.

Blocking and reports (docs/client.md "Blocking and reporting", where the broker lists `blocks` / `reports`): the block list is read after the roster and when Contact info opens, and kept in the account's database; Block… (after a confirmation) and Unblock sit in Contact info above Remove Contact…, beside a contact request (declining it too), in a Mini App's `⋯` for its bot (not Server Admin) and in the bar that takes a blocked chat's composer; Settings › Blocked… lists them. Report… — from Contact info, a request, someone else's message or a Mini App — opens a dialog with the reason, a comment, the last 20 messages that account sent in the chat (the one it was opened from checked) and Also block; `POST /v1/reports` carries each checked message's text as shown, its attachments' kind, name and type, and `message_key` from tao-core whenever the broker still holds the envelope and it verifies. A send refused with `403 blocked` leaves the outbox for good (⚠ Not sent; its menu says why). The words are in `TaoText.cs`, in English, Russian and Ukrainian.

Frozen accounts (docs/client.md "Frozen accounts"): `403 account_frozen` from any signed request (`TaoServerClient.AccountFrozen`, with the `account_id` it names) or the live frame `{"type":"account_frozen"}`. This account's own id fills the window with the frozen notice (`FrozenPanel`: frozen_title, frozen_body, frozen_since, Check Again with its ring and frozen_still), stops the inbox timer, the live socket, the sync and the outbox — nothing is erased — and keeps the flag `frozen:<account>` (frozen_at, 0 when unknown) in the settings, so a relaunch shows the notice before any answer. `GET /v1/accounts/me/freeze` runs then, when the window comes forward, every 5 minutes and on Check Again; `frozen: false` clears the flag and runs the session from step 1 (`POST /v1/devices`, the live socket, the sync). Another id, the roster's `frozen: true` and Contact info's `GET /v1/accounts/{id}` mark the contact: frozen_contact_badge after its name and its avatar at half opacity, frozen_contact_info in Contact info, frozen_composer in place of the composer; a send refused for it is stored `frozen` (⚠ Not sent, its menu says frozen_peer, no Retry) and leaves the outbox for good. We seals no copy for a frozen member, and its info marks the member.

Pushes carry no text (docs/protocol.md "What a push carries", schema 27): nothing this client seals carries a `push_preview` — not a message, a contact card or a secret response — and every envelope whose payload is a message with encrypted files (`blob.file_id`, or every part's for a file in `blob.parts`) names them in the unsigned `file_ids` (1 to 32, in order, once each): the real message, its self-sync copy, a Saved message and every We copy. `TaoDeletionKeys.Attach` adds them beside the deletion keys in `TaoCore.CreateMessageEnvelopeJson`, which every envelope goes through. Windows registers no push of its own, so there is nothing to change on the receiving side; its desktop notifications are written from the decrypted message as before.

## Security audit (December 2026)

What the audit of December 2026 changed on Windows. The new core calls are additive C ABI exports in `Client/tao-core/src/ffi_security.rs` (and two in `group.rs`), wrapped by `TaoCoreSecurity.cs`; `interop-smoke/TaoCoreSecurityTests.cs` runs the shared vectors through them.

- **Transfers.** Every transfer QR/link carries the account's key chain (fetched if this PC has none; no chain, no QR); importing asks (`TaoTransferConfirmation.cs`) when it would replace another account, the same id with other keys, another server, or a link opened/pasted on an empty PC — only the camera, a picture of the code or the same keys on the same server go on at once. On a broker with `transfer-v2` Settings shows the v2 rendezvous (`taos://link-device?v=2…`, six-digit code, sealed payload; `TaoTransferV2.cs`, `MainPage.TransferV2.cs`) as a Baukode instead of the v1 QR; both sides work.
- **Owner check.** Windows Hello (`TaoOwnerCheck.cs`, `UserConsentVerifier`) before the transfer code, Erase, Reissue Keys, Delete Account and replacing the account; without Hello a warning with Show/Continue Anyway.
- **Device side.** Per-device request keys and canon v3 (`TaoDeviceKeys.cs`, `TaoServerClient.DeviceKeys.cs`; the "ID taken" panel with Move to a New ID); signed wipe orders and deletion statements checked by the core, an unconfirmed one stops the account without erasing (`TaoSignedOrders.cs`, `MainPage.SignedOrders.cs`, LocalSettings `account-stopped:{account}`), a left-out device no longer erases itself, `key_rotated` acted on only with a proving chain, and the admin's PC signs unsigned admin orders in a native dialog. Secrets are copied outside clipboard history and cleared after 60 s (`TaoSecretClipboard.cs`); TempState is also cleared at quit; the API handler follows no redirects and keeps no cookies (`TaoApiHttp.cs`); an unreadable Credential Vault record is an error screen, never "no account".
- **Content side.** Safety-code links only compare unless the in-app camera read them; contact bundles ask first; files of at most 500 parts with no allocation from the sender's size; unsigned first keys hold sending on a `key-bundle-v2` broker; the block list drops direct envelopes from blocked accounts, collapses their We/group messages and seals no reactions or receipts to them; delegated self-sync, quotes, secret answers and Mini App buttons as docs/client.md says; an unknown sender is acked and dropped (`TaoContentSecurity.cs`).
- **Wave 3.** Retired-key windows with `learned_at` marks (`key_chain_marks`), chain replacement only by extension, the outbox signed again after a key change, the admin re-signing its groups and We (`TaoRetiredKeys.cs`); `chat_revision` on every group/We payload and its verdicts on receipt, with held copies (`TaoChatRevision.cs`); the update order key and stream `seq` (`TaoUpdateOrder.cs`, a copy of `Bot/tests/update_order_vectors.json` in `interop-smoke/vectors/` — copy it again when the Bot's changes); envelope v1 only from history before 2026-11-11.
- **Not applicable here:** remote markdown images and YouTube `t=` (Windows draws no markdown images and no link previews), the app lock and lock-exempt devices (only the `device.app_lock_off/on` system lines), hiding notification text (toasts never carry it), push-only strings. With no Activity log, what Android writes there Windows says on the status line.
- **Broker e2e.** The broker tests run when `TAO_GROUP_E2E_URL` names a broker started with an operator token; they also need `TAO_GROUP_E2E_ADMIN`, `TAO_GROUP_E2E_INVITE` (an invitation for every test account: the broker is invite-only) and `TAO_GROUP_E2E_TOKEN`. They run groups, signed orders, device request keys, transfer v2 and retired keys against the real broker.

## Deleting messages and contact cards

Delete… (the message menu; right-click on a thread reply) is offered when the broker lists `message-delete` and always deletes for both sides (`docs/protocol.md`, "Deleting Messages"): any message of a direct chat, the other side's too, and anything in Saved Messages. Deleting a thread's root deletes the whole thread, every reply included ("Delete thread?"). After the confirmation the message leaves the local store and the screen at once, with its reactions, edits, cached file bytes and this account's pins on it; a message the broker never accepted is only dropped. The `tao-silence-delete` tombstones (to the peer and the self-sync copy; Saved Messages: the Saved copy only) and `POST /v1/messages/delete` wait in the `pending_deletions` outbox until the broker accepts each of them. Tombstones are applied from the inbox and from history within their own chat, and `deleted_messages` remembers every deleted id per chat, so a late copy, reaction, edit, stream chunk or reply to a deleted root never brings a message back. Every envelope the client seals carries the unsigned deletion keys (`client_message_id`, a reply's `thread_root_id`, `target_client_message_id`).

A contact card (`docs/protocol.md`, "Contact Cards") is sent from Contact info → Share Contact… to any chat, Saved Messages included. A received card shows the account's avatar, name and kind with **Message** (in the roster) or **Add**, which adds nothing unless `GET /v1/accounts/{id}` serves the card's keys, then upserts the roster entry with the card's kind and requests the subscription.

## Groups

Groups (docs/group-chats.md, docs/protocol.md "Groups"; brokers that list `groups`) run on tao-core's group code through the C ABI (`TaoGroups.cs`: `tao_group_*_json`, `tao_chat_route_json`, `tao_identity_sign_group_*_json`), generalizing We. `GET /v1/groups` is read before the history at start, whenever the inbox's `groups_revision` grows (the live socket asks for its `groups` frame with `?groups=1`, which wakes the inbox), on a copy from a group this PC does not know and on a send answered with `missing_account_ids` or `rejected`. Every document is checked by rules 1–4 (the admin's key or its key chain, the group's admin and the server's admin pinned — a new group from another admin shows "Managed by a different admin…" in the composer's place until Accept Admin, revisions only growing, `previous` matching); a group seen for the first time or changed is read with its chain (`…/revisions`), and every leave is checked under the leaver's own key. The members' keys are pinned like contacts' in the pin store We already keeps (`we_state` `pin:`, the roster's pin for a contact): a changed key holds only that member's copies ("{name}: the security key has changed…" above the timeline, with Compare Safety Code and Accept New Key, which sends them under the same `client_message_id`). The account's groups, the authors of their messages with `addressed_to`, the held controls and the queued copies live in the sealed `group_state` table.

A copy routes by both chat marks (direct, We, a group, else acknowledged and dropped), its author must have been in the group when the broker stored it (`group_member_at` over the chain) and only messages, reactions, edits and deletes are kept; edits and deletes only from the author. A send seals for the people of the checked document and this account, and for the group bot only by `sealsForBot` — a message addressed to it also carries the history package, in the bot's copy alone — 1,000 copies per `POST /v1/groups/{id}/messages`; attachments are group files (`/v1/files/raw/{group_id}`). The chat list shows a group with the People glyph on a palette colour and "Anna: …" previews; the timeline puts the author's name over each series (Bot after the bot's), and the system lines (created, who came and went, renamed, archived, left) are drawn from the signed revisions at their `after_sequence`, never unread. `@` in either composer offers the members, bot first; a pick addresses the message, and "{bot} will read this and the group's conversation" shows while the draft or the thread is addressed to the bot. Group Info (the chat's info button or its row's menu) lists the members with the member card (safety code, Baukode, Mark as Verified, Accept New Key, Message) and Leave Group…, which signs the statement and takes the chat off this PC; a sibling does the same when `GET /v1/groups` shows the leave. A former member's group stays read-only ("You are no longer in this group."), as does an archived one. The server's admin also gets New Group (the button beside Add contact: You, People, Guests of the outer circle and the group bot), Rename…, Add Members…, Remove from Group, Archive/Unarchive and Settings › Groups, and its client drops leavers and deleted accounts in the next revision by itself. A group's tray notification is its title, the author and "New message", and opens the group. Groups have no pins, read receipts, streaming, buttons, live locations or calls. The words are in `TaoText.cs` in English, Russian and Ukrainian. `interop-smoke/TaoGroupTests.cs` runs `group_vectors.json` through the C ABI, the client model and the group routes; `TaoGroupBrokerTests` runs against a real broker (the test signs at the broker's clock, since the PC's may be off): the admin's group, a member's copies, the signature, route and author check on the other side, a group file, leaving and the admin's clean-up revision.

## Video

A picked or dropped video goes out as the protocol's `video` attachment (`docs/protocol.md`, "Video attachments"): Windows' own `MediaTranscoder` re-encodes it to an MP4 with H.264/AAC of at most 1280 px when it is bigger or in another format (MOV, WebM, AVI…; a turned phone video comes out upright), and it carries a ≤ 320 px JPEG `poster` of the first frame, `duration_ms` and the displayed `width`/`height`. There is no size limit: a video, or any file, over 64 MiB goes in parts (`docs/protocol.md` "Big files in parts") — each part sealed under the file's one key and uploaded in turn, a part whose upload breaks off sent again on its own, the parts already up kept while the app runs so a failed send uploads only what is missing when tried again; reading fetches, checks and caches part by part (a file over 2 GiB does not fit one .NET array and cannot be opened yet). One Windows cannot decode at all goes as an ordinary file. A received video shows its poster (a dark tile of the right shape without one) with a play button and its length; the encrypted blob is fetched only when it is played, in an in-app player with the usual controls, and "Open" still hands it to the default app.

Contacts' avatars come from the roster (shrunk once to a 512 px JPEG, kept while the roster sends the same picture) and from IAMs; an IAM without an avatar keeps the one the contact has. A contact's video avatar is downloaded from the broker once per SHA-256, checked, cached under `%LOCALAPPDATA%\TaoSilence\LocalState\avatar-videos` and played muted and looped in Contact info (a rounded square as wide as the dialog, at most 420 px, with initials on the account's gradient when there is no picture) and the profile editor, not when Windows animations are off. In the chat list a click on such an avatar plays it once, muted, in place (a second click stops it, one at a time, and the row is not opened); everywhere else shows the still. The own avatar picker takes a photo (always re-encoded to a 512 px JPEG) or a video, which becomes the centre square of its first ten seconds as a silent 480×480 H.264 MP4 plus its first frame as the still; the still is published first and the video second, only when the broker lists `avatar-video`.

## Portable build (the default)

A Windows client is delivered as a **portable x64 ZIP**. In PowerShell, in this directory
("Build on Windows" below says what the PC needs):

```powershell
.\build.ps1
```

It rebuilds the Rust DLL, runs the interop checks and publishes an unpackaged self-contained app. No MSIX
registration, .NET installation or Windows App SDK installation is required on the
receiving PC. Fixed-version WebView2 is bundled for Mini Apps, downloaded from
Microsoft's official page and checked for a valid Microsoft signature. Fixed
WebView2 updates arrive with the next portable bundle, not through Evergreen.

The outputs are in the build user's home:

- `TaoS-builds\TaoS-Windows-x64-latest.zip`
- `TaoS-builds\TaoS-Windows-x64-latest.zip.sha256`
- `TaoS-builds\latest\TaoWindows.exe` (ready to run)
- `TaoS-builds\TaoS-Windows-x64-<UTC-build>\` and its versioned ZIP/checksum.

Extract the **whole** ZIP, then run `TaoWindows.exe` (or `Start TaoS.cmd`). Keep all
DLLs/assets together. The versioned folder is preserved if a client is running;
`latest` is only replaced when no TaoWindows process is running. The script never
terminates the user's client. Windows 10 users may need `Prepare-WebView2.cmd` to
grant sandbox read/execute access to the bundled runtime; Windows 11 needs no such
preparation. The EXE is currently unsigned, so SmartScreen may warn about an
unknown publisher. Portable means portable **binaries**: account secrets remain
in Windows Credential Vault and state in the per-user data store, not in the ZIP.
Copying the folder does not transfer an identity. Unpackaged data lives at
`%LOCALAPPDATA%\TaoSilence\LocalState` (stable across build folders); existing MSIX
storage is unchanged. Portable/MSIX installs do not implicitly copy each other's
identity/history: use explicit account import.

The application has the canonical TaoS icon (not the WinUI template), with ten ICO
sizes from 16 through 256 px, Explorer metadata and an absolute window-icon path
that works when launched from a different current directory. Regenerate branding:

```sh
uv run Client/TaoWindows/generate-icons.py
```

The portable publisher verifies required local runtime files, a self-contained
runtime configuration and the actual unpackaged EXE (`--portable-check <report>`)
from a foreign working directory with global .NET lookup disabled. The check
opens no window, reads no identity, makes no network call and tests native ABI,
SQLite, unpackaged storage/settings, Credential Vault (a temporary sentinel only),
embedded browser presence and the EXE icon resource. Only its own short-lived
random temporary/settings/credential probes are created and removed.
`portable-build.json` identifies source/build; `portable-check.json` records the
result. `verify-portable.ps1` also extracts and rechecks the actual latest ZIP in a
path containing spaces, checks its checksum/no user-data entries and verifies
Explorer branding. This is run automatically on every publication.
Optional `TAO_WEBVIEW2_RUNTIME` / `-WebView2RuntimePath` selects an existing
fixed-version runtime directory instead of downloading the current official one.

A client you hand out should carry the licences of what is in it: `build.ps1 -ThirdPartyLicences <text>` takes a text about the
native libraries (`tao_core.dll`, `livekit_ffi.dll`), and `collect-licences.ps1` adds the NuGet packages, .NET, the compiler's
and Microsoft's runtimes and writes `THIRD-PARTY-LICENCES.txt` into the client. `-PortableOutput <folder>` keeps such a build
apart from the ones in `TaoS-builds`. `-WithoutWebView2` leaves the browser out: the fixed runtime carries parts (Widevine,
tracking lists) with terms of their own, and the app then uses the WebView2 Runtime installed in Windows. Without one, YouTube
and maps open in the browser and a Mini App offers Microsoft's download page. `-WithoutCalls` leaves `livekit_ffi.dll` out
([docs/windows-calls.md](../../docs/windows-calls.md) "Packaging" says why).

### The new-version notice

A build can tell its user that a newer one is out. The notice's address (`…/windows` of your download page) and the
bearer token that reads it come from the environment variables `TAO_UPDATE_URL` and `TAO_UPDATE_TOKEN` when
`publish-portable.ps1` runs; it removes the intermediate files that hold them. The delivered client itself contains the
token, as the APK and the Mac app do. A build
without them shows no notice.

## Build on Windows

Requirements (build machine only):

- Windows 10/11 x64 with Windows SDK 10.0.26100 or later.
- .NET 10 SDK.
- Visual Studio/Build Tools x64 MSVC redistributable directory if the SDK publish does not already supply app-local VC runtime DLLs. The publisher refuses a bundle missing the required CRT DLLs.
- Rust stable with the `x86_64-pc-windows-gnu` target.
- A complete x64 MinGW-w64 GCC toolchain with `libgcc.a` and `libgcc_eh.a` (for example, MinGW-Builds from `scoop install mingw`). LLVM-MinGW's `gcc.exe` is a Clang alias and does not provide these GCC runtime libraries.

From this directory, run in PowerShell:

```powershell
.\build.ps1
```

The script validates the compiler's target and runtime libraries before building, skipping incompatible compilers on `PATH`. To select a compiler explicitly, pass `-GccPath C:\path\to\gcc.exe` or set the `TAO_WINDOWS_GCC` environment variable (process or persistent user scope). An invalid explicit selection fails immediately with a diagnostic instead of falling through to another compiler.

The script builds `tao-core`, stages its DLL beside the WinUI app, builds the x64 application, runs the Rust/.NET interop smoke test and then creates the portable release via `publish-portable.ps1`. Use `-BuildOnly` for a compile/interop check without packaging. Portable-only publication is also available through `publish-portable.ps1` (which builds first unless `-SkipBuild` is passed). 

### Building over SSH

The interop smoke's local store tests use DPAPI, and Windows gives a key-based SSH logon no DPAPI
master key: they pass only while the build user also has an interactive session on that PC. Without
one they stop at `TaoLocalStoreSealTests` with "DPAPI refused the local store key".

MSIX is optional, not the normal delivery format. For a packaged install, build the MSIX package from `TaoWindows.csproj` with the standard Windows App SDK packaging properties and a signing certificate.

## Calls

**Switched off** (`TaoCallMedia.IsSwitchedOn`): compiled and unit-tested on 24 December 2026, never used for a real call. Why it is built this way, what only a
run can settle and the order of the first calls: [windows-calls.md](../../docs/windows-calls.md).

- `TaoCallEngine*.cs`: the engine. `TaoCallRoom.cs`: the interfaces it needs, and the switch. `TaoCallViews.cs`, `MainWindow.Calls.cs`: the screens.
- `TaoLiveKitWire.cs`, `TaoLiveKitFfi.cs`, `TaoLiveKitRoom.cs`: the room over LiveKit's `livekit-ffi`; its encryption parameters are in `TaoCallEncryption` and nowhere else.
- `TaoCallSound.cs`: the mixer that decides what is heard, and the echo canceller. `TaoCallAudio.cs`: microphone and speaker (AudioGraph).
- `TaoCallCapture.cs`: the camera. `TaoCallPicture.cs`: frames on the screen. `TaoLiveKitMedia.cs`: puts them together at launch.
- `fetch-livekit.ps1`: `build.ps1` runs it to download the DLL, pinned by SHA-256.

`interop-smoke/TaoLiveKitTests.cs` covers the layer against a pretended library; it needs neither the DLL nor a device.

## Windows parity and verification

- **We:** member discovery without adding members to the roster, verified/pinned keys, signed member list with revision chain (`GET /v1/we/revisions`), author admission by signed lists (`we_member_at`), system lines (`Now in We`, `No longer in We`, admin hand-over and frozen notice), an account-scoped durable fanout queue with exact-copy retries and membership repair, double broker/payload routing checks, history, author names, attachments uploaded as We files, thread replies, contact cards, reactions and author-only edits/deletes. A removed member keeps local history read-only. We has no pins, read receipts, streaming or calls.
- **Admin hand-over:** groups and We follow hand-over revisions signed by the previous admin (`tao_group_hand_over_verify_json`, `tao_group_is_hand_over_json`, `tao_identity_sign_group_hand_over_json`), moving the pinned server admin along checked chains while remembering former admins. A group or We not signed by the current server admin shows its frozen notice in the timeline and Group Info (`Waiting for hand-over` in Settings › Groups); the previous admin is prompted to hand them over.
- **Request canon v2, device clock & signed stats:** signs requests with canon v2 (`x-tao-signature-version: v2` over path and raw query) once `server-info` lists `request-v2` or on `400 request_v2_required`; adopts `server_time` offsets (`TaoClock`, persisted locally, < 30 s treated as 0) with a single automatic retry on `400 clock_skew` and clock-adjusted envelope/transfer timestamps; supports signed `GET /v1/server-info/stats` (`signed-stats`).
- **System messages:** when the broker lists `system-messages`, subscribes with `?system=1` on the live socket, pulls `GET /v1/system-messages`, marks read via `PUT /v1/system-messages/read`, caches the feed in sealed `we_state`, renders a read-only Server feed row localized in en/ru/uk, and appends a local clock-skew warning at most once per day when the PC's clock is off by 5+ minutes.
- **Technical accounts & default contacts:** honours `"technical": true` on roster/account/server-admin responses (refreshed on every roster pull; hidden from pickers, counts, contact-card actions and empty chat lists, shown in Chats only while holding messages); runs a daily roster refresh from the poll loop so operator-added default contacts appear without relaunch.
- **Quote replies (`reply_to`):** reply bar above main and thread composers, clickable quote blocks inside bubbles (preferring the live original, marking deleted originals, ignoring self/cross-chat/cross-thread quotes, preserving across edits, dropping on forwards), addressing the group bot when quoting it, per-device **Quick reply** setting (`auto` / `thread` / `chat`) ordering Reply vs Reply in thread, and sealed `message_replies` storage.
- **Themes & notification sounds:** colour themes from `docs/themes.json` (including Wuxing, Xuanmo, Qingci, Qinglu, per-theme dark variants) in Settings, and all 18 wooden-fish WAV notification sounds from `docs/notification-sounds.json` (`Assets\Sounds\tao_*.wav`), chosen per sender (`notification_sound` or bot/person default).
- **Unread:** local counts and anchors (including replies, excluding quiet/own/unsequenced messages), badges and an unread separator, Mark as Read/Unread, account-wide read positions/revisions and coalesced/retried reports. Draft text and staged attachments persist per chat; thread drafts persist too, separately (`thread_drafts`, sealed). The total is a number on the taskbar button and in the tray tooltip.
- **Message text:** Markdown (bold, italic, strikethrough, code, lists, quotes, headings, tables), links limited to http(s), mailto and TaoS's own, selectable text, Copy and Copy Code. The reader (`TaoMarkdown.cs`) is the client's own, without a package, and is covered by `TaoMarkdownTests`; pictures at a web address are only a button that opens the browser.
- **Sending:** a chat that cannot send does not hold the others or the inbox; a refused message says "Not sent · Retry" (docs/client.md "Inbox And Outgoing Messages"). After a start without the network the launch sync runs when the connection returns.
- **Strings:** every word is in `TaoText.cs` / `TaoText.Ui.cs` in English, Russian and Ukrainian (docs/client.md "Strings"); `TaoStringsTests` reads the sources and fails on any other.
- **Forward:** choose one or several chats, including Saved Messages and We. The first author is retained. File bytes are fetched and re-encrypted/uploaded for each recipient, never forwarded as an inaccessible old descriptor; contact cards and locations survive forwarding/self-sync.
- **Accounts:** create an account from an invitation link or its Baukode (never a bare code: it names no server), import a transfer link or a picture of its code, export a transfer, compare a contact's safety code/Baukode, and confirm account replacement. A v1 transfer QR/link (a broker without `transfer-v2`; too long for a Baukode) has a full-access warning and moves the account for ten minutes (docs/protocol.md "Account Transfer QR"): the shown QR is hidden when they are up (Show New QR makes another), and every import reads the payload first, so an expired one says so at once, the same account imports without a question and replacing another account asks **Replace this account?**, naming it.
- **Account trust:** a server-trusted bot (roster or account `trust: "server"`, docs/protocol.md "Account trust") wears 🤖 before "Bot" in the chat header and Contact info (read as "Server bot"), Contact info says the server's operator can read what is sent to it, and a secret answer to it first asks **Send the secret?**. Trust is kept per contact; a source that does not say keeps what the roster said. Settings offers Delete Account; a signed `410` also removes the identity and its scoped local data, preserving device preferences. Locked files are retried at launch, and a launch with no account erases what other accounts left here too, with the store key (docs/client.md "When a key is missing").
- **Settings/notifications:** system/light/dark appearance, sound, desktop notifications and on-screen media download preferences, plus existing cache/file-vault controls. Notifications contain no plaintext preview. Closing the window keeps the client in the native tray by default; **Quit TaoS** really exits. A signed, reconnecting, call-free WebSocket wakes the authoritative inbox/ACK path immediately, with HTTP polling as fallback. Autostart at sign-in is opt-in and per-user; no Windows service or Azure/WNS registration is required for the tray.

The portable publisher includes `TaoWindows.pri` and the application's four XBFs explicitly (a new XAML file is added to both lists of `publish-portable.ps1`); the extracted-ZIP check refuses a bundle without them. An ABI-only probe cannot detect a blank/crashing XAML window. For an additional real-window check, run `verify-ui.ps1 -ExePath <extracted TaoWindows.exe> -ReportPath <json>` in an **interactive** Windows user session, optionally with `-ScreenshotPath <png>`. It refuses to touch a running client, verifies the main page through UI Automation and politely closes only its own process. A scheduled task with `LogonType Interactive` can run it on a build machine.

- **Windows integration:** per-user `taos://` activation (transfer, invite, contact bundle and safety code), a single-instance activation router, native tray Open/Quit, optional sign-in startup, and a window that opens where it was, kept within a present monitor's work area (860 × 560 at least). Transfers are staged for confirmation; invitation links never replace an existing account or its server. Windows notification permission, registration/last-delivery diagnostics and OS privacy settings are reachable from Settings. Windows does not support these notifications from an elevated app: run TaoS normally, not as administrator. The portable publisher includes the signed SDK Insights resource omitted by ordinary self-contained publish, without installing a runtime MSIX.
- **Baukodes** (docs/protocol.md "Baukode"): tao-core draws and reads them (`TaoCoreBaukode.cs`). `MainPage.QrCode.cs` shows a figure at the display's own pixels and falls back to a QR code for a text without one; `TaoCodeReader.cs` reads camera frames and pictures, a Baukode first, then a QR code; the server mark of a contact's Baukode chooses the accounts that may take it (`TaoLink.Bundle.IsFor`). `interop-smoke/TaoBaukodeTests.cs` covers them, with copies of some shared pictures in `interop-smoke/vectors/baukode`.
- **Camera/contact workflows:** local-only live camera reading of Baukodes and older clients' QR codes, camera choice and permission/no-device fallback; camera and microphone capture stop on hiding/quitting/switching accounts. Contact/family Baukode creation and selective import, incoming requests with Accept/Decline, cross-device roster removal, pinned/recent chat ordering and diacritic-insensitive chat filtering. We membership never creates roster entries by itself. Settings selects the voice microphone and media speaker, with System Default and unavailable-device handling.
- **Background safety:** tray delivery does not mark the hidden chat read or send read receipts. Replayed/deleted messages never notify again. Secret replies wait in memory until the window is active; they are not stored in history or notification previews. Explicit Quit stops delivery; this is intentionally not WNS delivery to a terminated process.

What needs a package identity is not there: Windows' share sheet (a share target must be an MSIX or a signed sparse package, [Microsoft](https://learn.microsoft.com/en-us/windows/apps/develop/windows-integration/integrate-sharesheet-receive)) and the on-device speech recogniser of Windows AI, which is also experimental ([Microsoft](https://learn.microsoft.com/en-us/windows/ai/apis/speech-recognition)). `interop-smoke/PortableFilesSmoke.csproj` runs five of the tests without Windows' own APIs and lists the client files they need by hand: a new partial of `TaoLocalStore` or `TaoServerClient` goes into it and into `InteropSmoke.csproj`.

Trusted signing and MSIX distribution are not set up; normal delivery is the self-contained portable ZIP. Calls are switched off ("Calls" above). Physical camera/microphone tests require real hardware; the build VM exercises no-camera/permission fallback and codec/Baukode/QR/transport regressions.

`interop-smoke/verify-platform-ui.ps1 -ExePath <EXE> -ArtifactDirectory <dir> -ExpectNoCamera` verifies actual tray close/quit, single-instance activation, OS protocol links and per-user startup in an isolated interactive Windows test account. It refuses a running client or configured credentials, restores device preferences/startup registration and never force-kills a process. It does register that test executable as the `taos://` handler, so do not run it on a production user profile.

For hermetic encrypted tray-delivery checks, the smoke console also accepts `--ui-broker <temporary directory>`. It binds only to loopback, generates fresh fixture identities, and writes `fixture.json` for the test client. `POST <server>/test/publish` queues a signed encrypted direct message; `?chat=we` queues We, and `GET <server>/test/state` reports live sockets/ACK progress. Use only an isolated Windows user, import only that fixture, verify real notification clicks, then delete the fixture account, stop with `POST <server>/test/stop` and remove the temporary fixture keys. No production account or external server is involved.

`interop-smoke/verify-tray-ui.ps1 -ExePath <exe> -FixtureDirectory <fixture> -ArtifactDirectory <artifacts>` drives this check from an elevated **test controller**, launches the actual client in a separate Limited task and verifies its native token is non-elevated. UAC must be enabled. It verifies direct and We messages while the window is closed, real notification clicks into a different chat, decrypted bodies, live WebSocket and ACKs; only its owned fixture client is politely closed. Some Windows images expose no notification-center descendants to UIA: inspect the captured image before explicitly passing `-AllowInspectedCenterLayout` for the known 1280×800 layout. The VM passed both real notification navigation cases; no-camera fallback passed, but physical camera/microphone hardware remains untested.
