# Tao Android

Native Android client built with Kotlin and Jetpack Compose. It follows the client contract of
`docs/client.md` and the UI of `docs/client-ui.md` the way the Apple clients do; the shared
`tao-core` Rust library provides account keys, request signatures and end-to-end message
encryption through generated UniFFI bindings.

## What it does

- **Accounts.** No server is built in (`docs/client.md` "The server's address"): the first run offers
  I Have an Invitation and Transfer from Another Device, nothing else (`docs/client-ui.md` §4.22.1).
  An invitation is a scanned Baukode or a pasted `taos://invite` or `https://<server>/invite/<code>` link,
  which names the server (an `https` origin; plain `http` only to the development stack in a debug
  build, else "This link points to a server without HTTPS"; a bare code alone says to paste the whole
  link); Continue checks the code on that server, then Your Profile — photo and name, the server
  read-only — creates the account with it, and a code the broker refuses asks for another there. A
  transfer — its code scanned or its link pasted (Settings › Account › Transfer to Another Device on
  the other device) — brings the account and its server together
  (`server_url`; an older code without one says to update TaoS on the other device). An install from
  before this, with an account but no stored address, keeps the old built-in one, written once. The
  broker's own `public_url` (`GET /v1/server-info`, read right after registration and with every
  capabilities refresh) is followed when it differs: once the new address answers naming itself and
  knows this account, the store, the file cache and the file-vault ledgers take the new address's
  names, the account reopens there and the Activity log says "Server moved to …"; one that does not
  check out is logged once and tried again at the next start. Onboarding follows the iPhone's pages
  (`docs/client-ui.md` §4.1); an imported one gets its own profile page, its name and photo filled in from the server, unless its first
  roster brings its people; then Add Your People (scan, Photos, Files, a pasted link or code,
  Download Contacts, "N contacts ready.", Start Messaging or Skip for Now). The page an account still
  has ahead of it survives a restart. Settings › Transfer to Another Device shows this account's
  transfer code — to a camera only (a v2 link may be copied), never shared — so an account that started on Android moves to
  an iPhone or a Mac; it moves the account for ten minutes, so the code is hidden once they are up
  (Show New Code makes another), and an import of an older one says it has expired. Use an Existing
  Account… replaces the account here with one scanned, or read from a photo or a file. A transfer
  link opened, or a transfer code scanned or read, while an account is here asks first (Replace this
  account?, naming the account that would go and that its keys leave the phone; docs/protocol.md
  "Account Transfer QR"). Keys are kept encrypted with an AES-GCM key held by Android Keystore.
- **Several accounts.** Up to five, all receiving (`docs/client.md` "Several accounts", `docs/client-ui.md`
  §4.23): the switcher from Settings' Accounts row or a long press on the Settings tab.
- **Profile and Settings.** Settings has the iPhone's rows (`docs/client-ui.md` §4.16.1): the
  profile (Edit Profile: Add / Choose / Remove Photo and the name; Save sends the profile `PUT` — the
  photo only when it changed — and an IAM with name and photo to every person, never a bot), My
  Baukode, Appearance (below), Chats › Message text size (System, or one of the iOS sizes, which the message rows follow and
  nothing else), Files, Audio › Speech language (below), Notifications (Allowed / Off; a tap opens the
  system's page), Account (Account
  ID that copies with "Copied ✓", Device ID, Your Key Fingerprint, Transfer to Another Device,
  Sign Out… where the server lists `device-sign-out`) and Advanced: Server Info (`GET /v1/server-info`, with Refresh), Connection &
  Activity (the latest status, Connected / Updating… / Offline, the first sync's phase, push, the
  address, the device and the version, then the last 100 notices and status lines with Copy All) and
  Storage (Clear Local History… after a confirmation: messages, unread runs, thread notices and edits
  go; contacts, pinned chats, drafts and sends on their way stay; history comes back at the next
  launch). A photo is checked as on iOS — PNG, JPEG, GIF, WebP or HEIC, at most 4 MB — then kept and
  published upright at 512 px as JPEG, without the camera's metadata; a transferred account's server
  photo is kept at that size too. A video picked there (Add / Choose Photo or Video, in Edit Profile
  and onboarding) becomes a **video avatar** (`docs/protocol.md` "Video avatars"): its first frame is
  that 512 px still, and its first ten seconds a square 480×480 H.264 MP4 without sound, at most
  4 MiB; the profile `PUT` sends the still, then `PUT /v1/accounts/me/avatar-video` the video when
  the broker lists `avatar-video` (else only the still goes, and the app says so), and the IAM names
  it. Choosing a photo or removing it drops the video with the still; the broker's answer to the
  profile `PUT` says which video it still holds, and that is what the app keeps.
- **Appearance.** Settings › Appearance (`docs/client-ui.md` §2.10): Mode — Light, Dark or System (the default) —
  and Theme, a grid of cards each drawn in its theme's colours for the current mode, the chosen one marked, with
  chips under a theme that has several dark variants (the choice remembered per theme). Kept on the device in the
  `tao-ui` preferences and applied at once, status and navigation bar icons included. The palettes are
  `docs/themes.json`, which the build copies unchanged into the app's assets (`taoThemesAsset` in
  `app/build.gradle.kts`): edit that file and build again, nothing is generated. The house theme TaoS is the
  paper-green constants of `TaoTheme.kt`, untouched; every other theme's tokens and Material scheme are derived from
  its palette by §2.10's rules, step for step as the other clients do it (`TaoThemesTest` pins some reference
  values). Use `TaoTheme.dark`, not `isSystemInDarkTheme()`: the mode can override the phone.
- **Contacts.** Add people and bots by contact link (`taos://contact-bundle/…`, its `https` form,
  or the code) or by account id; opening a `taos://` link from anywhere does the same. Settings ›
  My Baukode shows this account's card and code, with Share Link, Share Baukode (the picture) and Copy
  Link. The server roster is canonical: contacts removed on another device disappear here too. People who add you wait under Requests at the top
  of Chats for Accept or Decline. Chats › ✎ New Chat is the contacts directory of the Apple
  clients: Add Contact, My Baukode and Scan Baukode over People, then Bots, each with its short
  account id, searchable by name or id; ⓘ opens Contact Info, and a long press offers Message,
  Contact Info, Pin Chat, Talk and Remove Contact….
- **Chat list.** Pinned chats first — the one pinned last on top, on this device only — then by last
  activity, then the rest by name; Saved Messages is a tab of its own, as on the iPhone. Rows read as
  on iOS: "You: " after the delivery tick, a red "Draft:", "typing…", "Photo · caption", "File · name",
  "Voice message 0:07" (once the note has been measured), "Say hello 👋" or "Bot · tap to start". A long
  press offers Pin Chat, Mark as Unread (the badge shows at least 1) or Read, Contact Info, Talk and Remove Contact…; a
  swipe toward the trailing edge uncovers Unread and Pin — a full one marks unread or read — and toward
  the leading edge Remove. **Unread follows the account across devices** when the broker lists
  `read-state` (`docs/protocol.md` "Read State"): opening a chat, a message arriving in the chat on
  screen and Mark as Read report the highest `server_sequence` the chat holds (roots, thread replies
  and our own; only when it is past what the broker has, or the chat is marked unread there), and
  Mark as Unread reports `{"unread": true}` — after a one-second pause that gathers a burst, kept in
  memory and sent again with the next inbox poll while the broker cannot be reached; one it refuses
  with an HTTP error (404 for a peer it does not know, 400) is dropped, the others still go. Saved Messages,
  which never has unread, is never reported. `GET /v1/read-state` is read once after each start and
  whenever the inbox names another `read_state_revision`, before that poll's messages: a row only
  lowers a chat's count, to the incoming, non-quiet messages above its position (one without a
  sequence never counts), and at zero the chat's first-unread anchor, thread notices and
  notification go; `unread: true` keeps it at 1 at least. A message the account read elsewhere
  before it got here counts no unread and raises no notice or notification. The rows and the
  revision are kept in the local store, so a relaunch starts from them. 🔍 filters the rows by name, account id or preview, and ⋮ › Search messages
  is the history search. "Updating…" shows while the first sync runs; pull to refresh says "Up to
  date" or "N new messages"; with no chats yet the list offers Add Contact and Show My Baukode.
- **Chats.** Text with Markdown (headings, lists, quotes, code, tables, links, and inline images —
  `data:;base64` at once, http(s) after a tap), jumbo emoji, inline and lazily fetched encrypted
  attachments (uploaded as raw bytes where the broker lists `raw-file-upload`; a download that
  breaks off resumes where it stopped; a file over 64 MiB goes in parts — `docs/protocol.md` "Big
  files in parts" — read from the picked file a part at a time on the way up and written to the open
  cache part by part on the way down, never whole in memory; `largeHeap` is on because the platform's
  AES-GCM holds a 64 MiB part about four times over) with image previews, video posters (the play mark and the length; the file
  downloads as soon as the bubble shows, the mark turning into its ring, so a tap plays at once) and file chips ("PDF · 1.2 MB"),
  a message's two or more photos and videos as one album in wire order (rows of two, then rows of
  three so none holds one — 4 is 2 + 2, 5 is 2 + 3, 10 is 2 + 2 + 3 + 3; square tiles cropped to
  fill, 2 dp apart; a tap opens the viewer on that one) with its files and voice notes below,
  bot keyboards (a press sends the
  button's `message_text` and shows its `chat_text`, then spends the keyboard), streaming replies
  with "typing…", reactions, editing your own messages, read receipts (✓ / ✓✓), threads, secret
  requests (answered to the bot only, never stored; to a server-trusted bot only after "Send it
  anyway?"), Saved Messages, forwarded and origin
  captions, day separators, bubble grouping and the unread band. A person gets our name (IAM)
  before our first message. Each chat and each thread keeps its own composer — the draft, an edit in
  progress, the staged files — when it is left and when Android stops the app; cancelling or saving
  an edit gives back the draft it interrupted (docs/client.md "Local State That Is Per Chat").
- **Timeline.** A chat opens where it was left this session, else at its unread band, else at the
  latest message. The day being read floats over the top edge; the jump button counts what arrived
  below and stops at an unseen unread band first; pull to refresh says "Up to date" or "N new
  messages". An empty chat invites a first message ("Loading messages…" while the history is on its
  way, and for a bot who can read what is sent); a contact removed on another device while its chat
  is open leaves "Contact Missing" and the way back. A message asked for — a pinned one, a history
  search result — comes with the history around it when it is not here yet
  (`GET /v1/history/{device}/around/{id}`), opens its thread when it is a reply, and flashes.
- **Pins, banners, presence.** The pinned bar above the timeline shows the newest pin with its photo;
  a tap jumps to it and moves on to the next older one, the list button lists them all, a long press
  offers Unpin and Show All Pinned Messages (Contact Info's list); the message menu has Pin / Unpin
  (thread replies too). Pins live on the server
  (`/v1/chats/{id}/pins`) and are asked for when the chat opens. A bot's banner
  (`GET /v1/chats/{bot}/banner`, decrypted) is a Markdown card with its buttons — a press is a
  `suppress`ed reply, never a bubble — collapsed to one line until expanded, which is remembered per
  bot, and folded while the keyboard is up. Bots show "Bot" or "Bot · online" under their name and
  a presence dot on their avatar, from `GET /v1/presence/{id}` every third poll; one of the broker's
  server-trusted bots (`trust: "server"` in the roster and `GET /v1/accounts/{id}`, docs/protocol.md
  "Account trust") wears 🤖 before those words ("🤖 Bot · online").
- **Contact Info.** A tap on a chat's header — or Contact Info in a chat row's menu, or New Chat's ⓘ,
  which open the chat first — shows the page of `docs/client-ui.md` §4.15 over the chat: the avatar
  as a square as wide as the page (at most 480 dp) with rounded corners — the picture, the video
  avatar looping over it, or the initials on the contact's gradient — then the name and "Person",
  "Bot" or "Bot · online", and for a server-trusted bot "🤖 Bot · online" with why (the
  server's operator can read what is sent to it); Talk, Pin Chat and Mark as Unread / Read; the account id
  as a copy row that says "Copied ✓"; the key fingerprint (SHA-256 of the encryption key, first 16
  bytes, as on the Apple clients) to compare; for bots About Bots and Other Apps, the switch that lets
  the bot post what was written to it in the browser into the chat (`GET /v1/delegations`,
  `PUT`/`DELETE /v1/delegations/{bot}`; it flips at once and back on a failure); the chat's pins,
  newest first, each a jump; Media (photos and videos), Files and Voice — roots and thread replies,
  newest first, six then See All — Share Contact… and Remove Contact…. A contact removed meanwhile
  takes the page away.
- **Contact cards.** Share Contact… picks a chat — a contact's, Saved Messages or We — and sends it
  the contact's card (`docs/protocol.md` "Contact Cards": account id, keys, name, kind) at once. A
  card shows in its bubble with the account's avatar (its public picture, the initials until then),
  the name and Bot / Person / Contact, and **Message** for someone in the roster, **Add** for anyone
  else, "This is you" for this account. Add first compares the card's keys with
  `GET /v1/accounts/{id}` and adds nothing when they differ; then the roster entry (with the card's
  kind) and the subscription request, as adding by account id does.
- **Live locations.** In a direct chat (not Saved Messages, We or a thread) "Send your location?"
  also has Share Live Location for 15 minutes, 1 hour, 8 hours or 24 hours (`docs/protocol.md` and
  `docs/client.md` "Live locations"). The start goes as a location message with `live.until`;
  `TaoLiveLocationService`, a foreground service of type `location` started by that tap (no
  background location permission), takes a fix every 20 s from the LocationManager, and
  `TaoLiveSharing` sends an update when the phone moved max(25 m, accuracy) after 15 s and at least
  every 5 minutes — straight to the broker with `supersede: "location"`, never queued. The share ends
  at its time, on Stop (its notification, the bar over the chat, the card) or on another device's
  self-synced stop; a stop goes through the outbox. A process that comes back without its service
  (a restart, a reboot) stops the shares it finds in its preferences. Cards of a live location show
  a Live mark, "Until 18:40 · Updated 2 minutes ago" and, on the account's own, Stop Sharing.
- **Locations.** `+` › Location shares one point (`docs/protocol.md` "Locations"): precise or
  approximate access, as the person allows — never in the background — then one fix from the
  platform's LocationManager (no Play services: the fused provider and GPS at once, else GPS and the
  network; a fix the phone had in the last two minutes when none answers in 30 s), "Send your
  location?" with the point on the map, and only Send sends it: five decimals, the accuracy, when
  it was taken and a fallback line in the app's language (`📍 lat, lon (±12 m)`); a notification of
  one says "📍 Location" or the place's title, never the coordinates. A location — in a chat, a thread, Saved Messages or We, and
  forwarded — is a card: a still map with the pin, the place's title and address, the coordinates
  small; a tap opens the map full screen (pan, zoom, Open in Maps through `geo:` or
  openstreetmap.org, Copy Coordinates). Copy gives the coordinates; a location is never edited.
  Maps are MapLibre with the style the server names (`GET /v1/maps/config` when it lists `maps`,
  the dark one in a dark theme): asked once a day, kept in memory only, never logged; stills are
  cached in memory by point, size and theme. Without styles the card shows the coordinates.
- **Video avatars.** A contact's `avatar_video` (roster, account, contact bundle, IAM) is kept with
  the contact; its file comes once per digest from the public `GET /v1/accounts/{id}/avatar-video`,
  is checked against the SHA-256 and kept in `filesDir/avatar-videos/<sha256>.mp4`, and files nobody
  names any more are dropped. It plays muted and looped, over the still until its first frame, only
  in large avatars — Contact Info, the own profile in Settings, the profile editor — and only while
  the screen is in front; Battery Saver and Remove animations keep the still. Elsewhere (headers,
  notifications) the still is all there is, but in the chat list, New Chat and the Forward picker a
  tap on a video avatar plays it in place — muted, from its start, once, then the still again —
  instead of opening the chat ("Play video avatar" for TalkBack): a second tap stops it, one plays
  at a time, a row scrolling away stops it, and a file not fetched yet is fetched first. An asked-for
  tap plays in Battery Saver too. A tap on an avatar without a video is the row's, as before.
- **Media viewer.** A photo — in a bubble, a Markdown image, Contact Info's grid — opens full screen
  over black: pinch to 5×, double tap 1× ↔ 2.5×, swipe between the chat's photos (up to 10 earlier
  and 9 later, roots and thread replies), swipe down to close, tap to hide the bars. The top bar
  says whose photo and when ("Mom · Today 14:05"), with Copy Image, Copy Link (an http(s) Markdown
  image), Show in Chat and Info (name · size · type) under ⋮; the bottom bar has Share, Save (to
  Pictures/Tao, Android 10 and later) and Reply (Reply in Thread). A video is a page of its own: its
  poster while its file is fetched and decrypted (with how far that got), then ExoPlayer with sound,
  play / pause and the position; it plays only while it is the page on screen and pauses when the
  app leaves the front, and Save puts it in Movies/Tao. Files still open in the app the system picks.
- **Message menu.** A long press — on the text, a photo or a file — opens the menu of
  `docs/client-ui.md` §4.14.1 in its order: the iOS quick reactions (👍 ❤️ 😂 🎉 🔥 😮 😢 🙏), Message
  Details, Reply in Thread, Forward…, Copy, Select Text, Copy Image for one photo, Copy Video for one
  video or Copy Album for several (a file on the broker is fetched first, an album keeps its order),
  Copy Link, Copy Transcript, Copy Code, Translate and Extract Tasks (main chat only, when the server advertises `ai-gateway`;
  `POST /v1/ai/complete` after a warning that the text leaves end-to-end encryption), Edit (captions too), Share… (the system share sheet), Save
  to Gallery (MediaStore, Android 10 and later) and Delete… (below). A forward is an ordinary message that names its
  first author in `forwarded_from`; its files are fetched and uploaded again for the new recipient.
  A reaction chip's long press lists who reacted, "You" first. A double tap or a swipe toward the
  leading edge opens a message's thread. A paste into the composer, from the clipboard or the
  keyboard, stages every photo and video of the clip in the tray, in order, and never sends them;
  its text goes into the field as usual, and nothing is staged while a message is being edited.
  Their bytes are copied out at once, because the read grant ends with the paste. PNG, JPEG, GIF,
  HEIC and WebP keep their bytes, so a GIF stays animated and a JPEG keeps its metadata, as a picked
  photo does; other formats become PNG. A video is prepared on Send like any other. Only `content`
  uris are read, so another app cannot point a paste at this app's private files.
- **Sharing into Tao.** Tao is in the system share sheet for photos, videos, files and text
  (`ACTION_SEND`, `ACTION_SEND_MULTIPLE`). What is shared is copied out at once, by the paste's
  rules and only from another app's `content` provider; Send to (the forward picker) asks for the
  chat, which opens with the files in its tray and the text in its field. Nothing is sent until
  Send (docs/client.md "Sharing into TaoS"). From Android 10 the chats written to last stand in the share sheet
  themselves, each opening in its own account (`TaoShareTargets`, docs/client.md "Chats in the share sheet").
- **Threads.** A reply names its root by the root's client id, as the Apple clients do, and a
  reply naming the root's transport id is in the thread too (docs/client.md "Threads"). While a
  chat has threads, the header's thread button lists the 8 answered last — by the chat's causal
  order, not the senders' clocks — with each root's preview, its reply count and the time of the
  newest reply; a pick opens the thread. Under a root, "3 Replies · 14:10 ›". A reply into a thread
  nobody has open raises the "New Replies in a Thread" pill over the timeline (a tap opens the
  thread answered last) and an accent dot on the root's link and the Threads button; opening the
  thread or the chat serves it. An unread run that began with a reply puts its band above the root.
- **Voice messages.** With nothing typed, the Send button is a mic: hold it to record, release to
  send, slide toward the start to cancel; a tap shorter than half a second only says "Hold to
  record". TalkBack's double tap toggles a recording instead (🗑 cancels, Send sends). Notes are
  what iOS records — AAC in MPEG-4 (`audio/mp4`, `.m4a`), mono, 44.1 kHz — and play from memory with
  the 30-bar waveform the Apple clients hash out of the same bytes, so a note looks alike on every
  platform. A note whose encrypted upload fails goes inside the message through the outbox
  when it has at most 512 KiB; a longer one stays in the composer's tray, sealed on disk, for Send to
  try again, so a recording is never lost. A recording goes on when the phone is turned, and a note
  that does not load says so with Try Again. Under the note its transcript, four lines and More, or
  "Voice message".
- **Transcription.** Voice notes are turned into text on the phone, never by a speech service on
  the network: the note is decoded to 16 kHz mono PCM in memory and handed through a pipe to the
  on-device recognizer (`SpeechRecognizer.createOnDeviceSpeechRecognizer` with
  `RecognizerIntent.EXTRA_AUDIO_SOURCE` in a segmented session, Android 13 and later). A note sent
  — recorded, or an audio file — carries its transcript in the attachment's `description`, made
  while it uploads; a note received inline without one gets one while the app is in front, as on
  iOS (a note in an uploaded file is not fetched for it), kept in the local cache. Settings › Audio
  › Speech language picks the language from the recognizer's own (the phone's language by default)
  and says what the phone can do: transcribes, the language is not downloaded (Download asks the
  recognizer to fetch it), is downloading, is not offered, or — before Android 13, with no on-device
  recognizer, or one caught opening the microphone instead of the recording — that notes go without
  a transcript. The recognizer checks the microphone permission even for a recording, so without it
  received notes are not transcribed; nothing asks for it, and a failure goes to the Activity log
  only.
- **Walkie-Talkie.** Talk — in the chat's header, in Contact Info, and in the chat row's and New
  Chat's long-press menus — opens the full-screen push-to-talk of `docs/client-ui.md` §4.19 over the
  chat (or Contact Info): hold the 198 dp button to record, let go to send to the chat itself, slide
  100 dp away to cancel, a press shorter than half a second sends nothing; TalkBack's double tap
  toggles, with Cancel Recording as its action. The status line shows "Recording… 0:07", "Sending…",
  "Microphone access denied." with Open Settings, and failures. While it is open a voice note from the
  contact plays and text — a streamed answer once complete, never a quiet message — is read out by
  the phone's text-to-speech in a voice of the text's language (`TextClassifier`, Android 10 and
  later; else the phone's), on the phone only, ducking other sound; a note playing keeps the floor
  from text, a newer note replaces it, and nothing sounds while a recording runs. "Reading Alice's
  reply…" / "Playing Alice's voice message… 0:04" come with Stop; Close, Back and leaving the app
  silence it.
- **Camera and photos.** `+` › Camera takes a photo with the system camera app; it is decoded
  upright and written again as JPEG at 88 % without metadata — no location leaves the phone — and
  staged with a thumbnail for a caption, as on iOS. Record Video records one with the camera app.
  Photos and videos opens the system photo picker, File the document picker; both pick several at
  once. Everything attached — picked, shot, recorded or pasted — joins the composer's tray, up to
  10 files for one message ("A message can carry up to 10 attachments." refuses the rest); one is
  shown as before, several as a row of 64 dp thumbnails and file chips, each with its own ✕. Send
  sends them all as one message, the text its caption, each file uploaded on its own.
- **Video messages.** A staged video — recorded, picked or a video file — is prepared on Send, one
  after another, with Media3 Transformer (`docs/protocol.md` "Video attachments"), "Preparing
  video… 42 %" in the composer: an MP4 of H.264 and AAC at most 1280 px on its longer side, its H.264 track only copied
  when it already is one (whatever its size), else re-encoded at 2.5 Mbit/s, HDR tone-mapped to SDR, and with none of the camera's
  metadata (no location). Its first frame goes inline as a ≤ 320 px JPEG `poster` with
  `duration_ms` and the displayed `width`/`height`; the file is written to the cache and read a
  part at a time for the encrypted upload. There is no size limit: a video over 64 MiB goes in parts;
  one Transformer cannot read goes as a plain file, and the app says so. Forwarding keeps every
  field.
- **Baukodes.** What is shown to a camera is a Baukode (`docs/protocol.md` "Baukode"), drawn from the
  cells tao-core gives: the contact code with its server's mark, the v2 transfer, the safety codes. Only
  the v1 transfer link, and a text the writer refuses, are drawn as a QR code. Add Contact › Scan Baukode
  and onboarding's Scan Transfer Code read a Baukode or an old QR code from the camera (CameraX, decoded
  on the device: ZXing first, then tao-core with 80 ms a frame) or from a picture in the photo library; a
  transfer code imports at once, and the wrong kind of code is refused with the reason. A contact's
  Baukode goes to the account whose server has its mark; several are asked about, and with none the app
  says so and asks no server. Camera and
  microphone access are asked for when first used; without them the scanner and the mic say so
  and offer Settings.
- **Deleting.** Delete… is for both sides, always (`docs/client.md` "Deleting Messages"), offered
  when the broker lists `message-delete`: in a chat and Saved Messages any message, in We only one's
  own. After "Delete message?" the bubble goes at once; a send the broker never took only leaves the
  outbox; anything else queues the `tao-silence-delete` tombstone (to the contact with its self-sync
  copy, only the copy in Saved Messages, a copy per member in We) and then
  `POST /v1/messages/delete`, both retried until the broker takes them. A tombstone — live, from the
  inbox, from history — removes its targets from its own chat only (in We only its sender's), with
  their cached files, search entries, pins and notification; the deleted ids are kept per chat, so a
  late copy, reaction, edit or stream chunk is dropped. A thread goes with its root: the root and every
  reply, whoever wrote it (in We too, when the root's author deletes it) — "Delete thread?" says how
  many replies go — and a reply that comes later is dropped. Every envelope sent carries the unsigned
  deletion keys (`client_message_id`, a reply's `thread_root_id`, `target_client_message_id`) so the
  broker finds every copy and the whole thread.
- **We.** The server's shared chat (`docs/client.md` "We") once `GET /v1/we` says this account is in
  it: a direct chat's composer but the walkie — attachments, camera, voice and video go up once as a
  We file (`we-files`) — threads, forwards into We, contact cards, reactions, edits and deletes of
  one's own, sent as copies for every member (reactions, edits and tombstones never announced);
  authors are named over their runs. No read receipts, pins, streams or buttons. Out of We it stays
  read-only, with "You are not in We.".
- **Groups.** Chats whose member list the server admin signs (`docs/group-chats.md`, `docs/client.md`
  "Groups"), read with `GET /v1/groups` before history, again when the inbox's `groups_revision` grows
  and when a copy names a group not known here; a group seen for the first time, or changed, has its
  chain read (`…/revisions`), and every document and leave is checked through tao-core (`TaoGroups.kt`:
  the admin's signature, the group's and the server's admin pinned, revisions only growing). A copy
  lands only when both marks name the group and its author was a member at its `server_sequence`.
  A message goes as a copy for every person of the checked document, this account's own included,
  and to the group bot only when it is addressed to it — an `@Name` picked in the composer's
  suggestion or a reply in the bot's thread, said by "{bot} will read this and the group's
  conversation" — with the history package since the bot was last addressed. A member whose key
  changed gets their copy once Accept New Key is pressed (a `group-held` outbox entry); the rest go
  at once. Authors over their runs (the bot with its badge), system lines from the chain at their
  `after_sequence`, Group Info with the members and their cards (safety code, Mark as Verified),
  Leave Group…, read-only bars, Accept Admin for another admin's group. The server admin gets New
  Group (New Chat), Rename…, Add Members…, Remove from Group, Archive and Settings › Groups, and
  tidies away leavers in a revision of its own. Store version 17 keeps the groups, the members' pins
  and `addressed_to`. `TaoGroupsCoreTest` runs the shared vectors and the model on the host build of
  tao-core (`testDebugCoreUnitTest`); `TaoGroupScreensUiTest` (`-e groupScreenshots true`) saves the
  group screens in English, Russian and Ukrainian, light and dark. `TaoAccountScreensUiTest`
  (`-e accountScreenshots NAME`) saves the account screens and a notification as the device is set:
  its app language, theme and text size.
- **Voice and video calls** (`docs/client.md` "Calls on Android"), end-to-end encrypted, with the Apple
  clients and with bots that talk (voice only). A call rings through the FCM push of kind `call`, the
  live socket while the app is in front, and the poll; it has a call notification, a full-screen
  intent, Telecom, a foreground service and picture in picture. The buttons are there only where the
  broker lists `calls`, and `calls-video` for video. What a bot that talks shows is on the call screen as tiles, and its
  summary in the chat as a card.
- **Sync.** The inbox is polled every 1.5 s while the app is in front, as on iOS; history is
  replayed once per launch, oldest first. Sends go through a persistent outbox, per chat and in
  order: a message to someone who has not accepted us yet waits ("Waiting for … to accept you")
  instead of blocking other chats; a refused one is marked and can be retried.
- **Away.** When the broker advertises `fcm-push` and the build has a Firebase app ("Push" below),
  the broker's FCM message wakes the app and it checks its inbox at once — and again two minutes
  later, for what the broker's one push per sender every two minutes held back. WorkManager also
  checks about every 15 minutes, which is all a phone without Google Play services gets. New
  messages become one notification per chat — a conversation with its authors' names and pictures — decrypted on the phone (content hidden on the lock
  screen) and worded by `docs/client.md` "Notification text comes from the device": the text on one
  line (at most 180 characters), else Photo, Video, Voice message, File, the contact card's name or
  the place, a secret answered as "Secret received". A push carries no text and nothing sent from here
  carries a `push_preview` (sends name their encrypted files in `file_ids`); a push whose message
  cannot be fetched in ten seconds shows the sender's name as this phone knows it (else "TaoS") and
  "New message" until a later check does. A tap opens the chat at the first new message
  (its thread, for a reply in one), fetching it if needed; a sender who is not a contact yet is
  waited for ten seconds. Read receipts for them wait until the chat is opened. Notifications are
  asked for once an account exists; denied, nothing shows. A notification knocks with its sender's
  sound (`docs/protocol.md` "Notification sounds", `docs/client.md` "Who knocks how"): each sound of
  `docs/notification-sounds.json` (`TaoNotificationSounds.kt`, `res/raw/tao_<id>.wav`) has its own
  channel, `messages_<id>`, made the first time a message needs it, in the group People (Family,
  Friends) or Bots. The sound is the contact's `notification_sound` from the roster or
  `GET /v1/accounts/{id}` (kept in `tao.db`), else the FCM push's, else Rise for a bot and Family for
  anybody else; in We and groups, the newest message's author's. The old `messages_muyu` channel is
  deleted.
- **Muting and notification actions** (`docs/client.md` "Muting a chat", "Acting on a notification"), where the broker lists
  `chat-mute`: a chat muted for an hour, until morning or for good is on every device of the account; the list is in `tao.db`
  (`mutes`) and is asked by `TaoNotifier` by the server's clock. Reply and Mark as Read go to
  `TaoNotificationActionReceiver`, which keeps the action as a sealed file before `TaoNotificationActionWorker` does it, so
  that a killed process neither loses nor repeats one. While TaoS's lock is due a reply waits in the chat's draft.
- **Blocking and reporting** (`docs/client.md` "Blocking and reporting", `docs/client-ui.md` §4.22.3–4),
  each control only where the broker lists `blocks` / `reports`. The block list (`GET /v1/blocks`, read
  after the roster and when Contact Info opens, kept per account for the next launch) changes with
  Block… — asked first, "Block %@?" — and Unblock: in Contact Info above Remove Contact…, on a
  contact request (Block beside Decline and Accept, which declines it too; a long press offers
  Report), in a Mini App's ⋮ for its bot (never Server Admin), in the bar that takes a blocked chat's
  composer, and in Settings › Privacy & Security › Blocked. Report… (Contact Info, a request, someone
  else's message in its menu, a Mini App) opens the full-screen sheet: a reason, a comment, the last
  20 messages the account sent in this chat newest first (the one whose menu opened it checked) and
  Also block, on; Send Report posts `POST /v1/reports` with each message's text as shown, its
  attachments' kind, name and type, and its `message_key` when the envelope is still on the broker
  and verifies (`GET /v1/history/{device}/around/{id}?limit=1`, tao-core `message_key_for_envelope`),
  then blocks if asked; "Too many reports today" for a 429. A send the broker refuses with
  `403 blocked` leaves the outbox for good, its bubble says Not sent and a tap "Not delivered: %@ has
  blocked you." — no Retry; a contact request so refused says the same.
- **Remote wipe** (`docs/client.md` "Remote wipe"). FCM's high-priority `kind: wipe` for this
  install's device id (any other is ignored: a token can outlive its install), or `403 device_wiped`
  from any request, erases TaoS here: the acknowledgement `POST /v1/devices/{id}/wiped` is signed with
  the keys still in memory, then the Keystore keys (the account's and `tao_local_store`), every TaoS
  database, `filesDir`, `cacheDir` and TaoS's preference files go — the device id and the server
  address too — notifications and WorkManager work are cancelled, the marker
  `SharedPreferences("tao_wipe")` `{"by","at"}` is written, the acknowledgement is sent and the Mini
  Apps' WebView storage is cleared (else at the next start). The app shows "This device was erased",
  who did it and what to do, and Continue leads to the first run. Settings › Privacy & Security ›
  Devices (when the broker lists `device-wipe`) lists `GET /v1/devices` — this device, the others with
  their last activity or "Erasing — waiting for the device", the erased ones — and Erase… asks, then
  sends `POST /v1/devices/{id}/wipe`. Android has no live socket, so no wipe frame.
- **Frozen accounts** (`docs/client.md` "Frozen accounts"). `403 account_frozen` from any request
  (`TaoServerClient`'s `onAccountFrozen`, with the `account_id` it names): this account's own id
  shows the frozen notice over the whole app (after the app lock) and keeps `frozen:<account>` in the
  preferences, so a relaunch shows it before any answer; the poll loop then only asks
  `GET /v1/accounts/me/freeze` — at once, in the foreground, every 5 minutes and on Check Again — and
  the background sync does nothing. Nothing is erased; the outbox keeps its messages. `frozen: false`
  clears the flag and the loop runs from step 1 again (registration, server-info, roster, inbox,
  history, outbox). Another id marks that contact until the next roster read, as the roster's and
  Contact Info's `GET /v1/accounts/{id}` `frozen: true` do: "Switched off" after its name and the
  avatar at half opacity in the chat list and the contacts sheet, the words under its name in Contact
  Info, a bar in place of the composer; a send refused for it is marked `frozen` (Not sent, a tap
  says why, no Retry) and leaves the outbox for good. We seals no copy for a frozen member.
- **Technical accounts** (`docs/client.md` "Technical accounts"). The roster's and
  `GET /v1/accounts/{id}`'s `"technical": true` sets `TaoContact.technical` (kept in `tao.db`,
  version 20); every roster pull decides it again, and a contact bundle keeps the roster's word. Such
  a contact keeps its keys, subscription, notifications and Mini Apps, but `taoListedContacts`
  (`TaoTechnical.kt`) leaves it out of the contacts sheet and every picker (New Chat, Forward, Share,
  Share Contact), the contact counts and the onboarding roster check; History Search offers it as a
  scope only while its chat is listed; a contact card naming it shows no button; the group picker drops
  the server-admin snapshot's `technical` people. Its chat is in Chats only while it holds a message
  (`taoChatListed`), and is an ordinary chat then.
- **System messages** (`docs/client.md` "System messages"). Where the broker lists `system-messages`,
  what the server says to the account is the **Server feed** (`docs/client-ui.md` §4.17.0,
  `TaoSystemFeedUi.kt`): a row in Chats titled with the server's `name` ("TaoS" until it is read),
  the line "Server" over the preview and Material `dns` on a grey circle, sorted by its last line
  among the unpinned chats; its long press offers only Mark as Read, and it has no swipes. Inside,
  no bubbles and no composer: full-width lines with their time on the right under date separators,
  `security` ones with `gpp_maybe` on a faint warning tint, the clock line with `schedule`; a long
  press offers Copy only. Unread is `id` above
  `read_up_to_id`, in the row and the Chats badge; opening the feed sends
  `PUT /v1/system-messages/read`. `GET /v1/system-messages?after=…` pages after the start and
  whenever the inbox's `system_revision` passes the newest id here (Android polls, so there is no
  live socket nor `system=1`). The words come from `code` and `params` (`taoSystemWords`), `text`
  for a code it does not know. The lines, the read mark and the title are in `tao.db`, version 21,
  sealed. FCM `kind: system` reads the messages, then notifies their words on the messages channel
  ("Message from the server" if it cannot); a tap opens the feed.
- **Signed requests and the clock** (docs/protocol.md "Request canon v2", "The device's clock").
  Once `GET /v1/server-info` lists `request-v2`, every request is signed over its raw query too, with
  `x-tao-signature-version: v2`, else v1 as before; a `400 request_v2_required` is signed v2 and
  sent again. `400 clock_skew` keeps `offset = server_time − now` (`TaoClock`, one for each account, in the `tao_clock`
  preferences), and the request goes once more with the corrected time and a new nonce, never twice;
  each successful `server-info` sets the offset again (under 30 s it is 0). Signatures, envelopes'
  `sent_at` and the transfer QR's `created_at` and ten minutes use the corrected clock; while it is
  off by five minutes or more the Server feed gets the local `clock.skew` line, at most once a day.
  Settings › Server Info reads its counts from the signed `GET /v1/server-info/stats` where the
  broker lists `signed-stats`, and shows "—" for them while that read fails. `TaoRequestSigningCoreTest` runs the `request_v2` vectors.
- **Local store encryption** (`docs/client.md` "Local store encryption"). One random store key per
  install, wrapped by the Keystore key `tao_local_store` (no user authentication, so background sync
  opens the store) and kept as `wrapped_key` in `SharedPreferences("tao_local_store")`. It seals the
  content columns of every `tao.db` — message text, attachments, contact cards, locations,
  forwarded-from, secret requests, the outbox's text and payload, retained edits, drafts, each chat's
  pins and banner — as
  `TSL1` ‖ nonce ‖ AES-256-GCM ciphertext ‖ tag in a BLOB, bound to `db/<table>.<column>`, and the
  file-vault ledgers (`.tsl`). Version 16 seals an older store once, at the launch after the update
  ("Encrypting local data…" under the logo after a second), then rewrites the file. A store the key no
  longer opens is deleted and rebuilt from the server ("Local data couldn't be opened…" in the Activity
  log); drafts and unsent messages are lost then. `TaoLocalStoreUpgradeTest` opens a store of every
  version there was: a new version adds its own SQL to that test's list. The caches of decrypted bytes empty at every start,
  and the files handed to other apps after an hour.
- **App lock** (`docs/client.md` "App lock"). On for everyone, like Signal's screen lock: TaoS locks at
  every start and when it comes back after more than a minute away (the app in the background or the
  phone locked, on `elapsedRealtime`); a quick switch does not lock, nor does any time on screen, nor a
  camera or picker it waits for — and after a successful unlock it does not ask again within the
  broker's interval (`app_lock.min_interval_seconds` of server-info, an hour until read, kept in
  `SharedPreferences("tao_app_lock")` with the unlock time sealed under the store key and tied to
  `Settings.Global.BOOT_COUNT`, so a reboot asks). The lock view — the ensō, "TaoS is locked", Unlock — replaces the
  whole app, sheets included, and asks `BiometricPrompt` at once (a strong biometric or the screen lock;
  weak on Android 9–10). `FLAG_SECURE` on every activity: Recents shows a blank card, screenshots are
  refused. A phone without a screen lock runs unlocked, and Settings › Privacy & Security says so. Links
  and a tapped notification's chat wait for the unlock; a share is copied in at once. The first run (no
  account) never locks; instrumented tests that start `MainActivity` set `TaoAppLock.hermetic`, which only a debug
  build obeys (`checkReleaseBuild`, a part of every release APK's build).
- **Link previews and YouTube** (`docs/client.md` "Link previews", `docs/client-ui.md` §4.9.1). In direct
  chats and Saved Messages a message's first `https` link gets a card, made on this phone while its bubble
  is on screen, and the composer shows the one it is about to send, with ✕ to send without. `TaoGuardedHttp`
  is an HTTP client of our own because the platform's cannot be told which address to connect to: it
  resolves a name once, refuses it when any address is not public, opens TLS to an address it checked and
  does the same for each redirect. Previews are kept sealed in `cacheDir/link-previews`. A YouTube link plays
  in the app, in YouTube's embedded player: a web view with a profile of its own (`youtube`), full screen
  through the player's button, at the same second after the phone is turned. Settings › Chats has the two
  switches, which are the account's (`tao-silence-settings`), not the phone's; until the account's history was
  read here once, nothing is previewed. A remote picture in a message still waits for a tap, which now
  fetches it through the same client.
- Mini Apps: the launchpad is the bottom bar's Apps tab, a destination of its own whenever the
  server advertises `mini-apps` — even with no apps yet, when it says so — and remembered per
  account, so the tab is there from launch, before the first sync or without a network.
- The file cache and file-vault settings, and on-device history
  search are kept from the MVP.

Not done yet: nothing the gap audit found on the iPhone.

## Code map

| File | What it holds |
| --- | --- |
| `TaoWire.kt` | Every payload of `docs/protocol.md` this client reads or writes, parsed once. |
| `TaoChatEngine.kt` | The chat rules (ingest, delegation, streams, edits, receipts, unread), pure Kotlin: no I/O. |
| `TaoReadState.kt` | Unread across devices: the broker's read-state rows and reports, and the rules for reporting and applying them. |
| `TaoLocalStore.kt` | SQLite cache: messages, contacts, chat state and pins, thread notices, retained edits, composers, the broker's read state, outbox — one transaction per engine step; content columns sealed. |
| `TaoLocalSeal.kt`, `TaoLocalStoreKey.kt`, `TaoLocalCaches.kt` | The sealed format v1, the Keystore-wrapped store key (`erase()` crypto-shreds), the caches of decrypted bytes. |
| `TaoAppLockPolicy.kt`, `TaoAppLock.kt` | When the app locks (pure rules, the interval after an unlock), and the process's lock: lifecycle, screen off, hand-offs, the kept unlock time, `FLAG_SECURE`, the lock view, the Settings row. |
| `TaoRepository.kt` | The session: poll loop, history replay, outbox, accounts, contacts, profile. |
| `TaoChatList.kt`, `TaoChatScreen.kt`, `TaoSettings.kt`, `TaoOnboarding.kt` | Compose screens in the colours of `TaoTheme.kt` (the paper-green house theme, or a colour theme). |
| `TaoTheme.kt`, `TaoThemes.kt`, `TaoAppearanceSettings.kt` | The app's colour tokens and Material scheme; the colour themes of `docs/themes.json` (reading it, the derivation of `docs/client-ui.md` §2.10, the mode and theme kept on the device); Settings › Appearance. |
| `TaoChatTopStack.kt` | The bars above a chat: the pinned bar and the bot banner, and their rules. |
| `TaoTimelineChrome.kt` | What floats over the timeline (the day, the jump button, the reply pill), its empty and missing-contact states, the header's status line. |
| `TaoMarkdown.kt` | The Markdown blocks and inline styles bubbles draw; inline images and their loader. |
| `TaoLinkPreview.kt`, `TaoLinkFetcher.kt`, `TaoLinkPreviews.kt` | Link previews without a screen: which link, YouTube's links, a page's fields, public addresses (the vectors of `link_preview.json`); the guarded HTTP client and the fetches; the sealed cache and the fetches under way. |
| `TaoLinkPreviewUi.kt`, `TaoYouTubePlayer.kt` | The card, the composer's strip, the two switches and where a tapped link goes; the YouTube player. |
| `TaoMessageActions.kt` | The message menu and what it offers (pure rules), reaction summaries, Select Text, Message Details, the AI sheet. |
| `TaoLocation.kt`, `TaoLocationUi.kt` | A shared location (parsing, rounding, the fallback line, `geo:`), the server's map styles; MapLibre, the bubble's still map, the full-screen map, the one fix and its dialogs; a live location's rules (`TaoLiveLocation`, `TaoLocationUpdate`), its card, period picker and chat bar. |
| `TaoLiveLocation.kt` | The live locations this phone shares (`TaoLiveSharing`) and their foreground service (`TaoLiveLocationService`). |
| `TaoContactsDirectory.kt` | New Chat and the Forward picker: People, then Bots. |
| `TaoContactInfo.kt` | Contact Info and See All: its rules (fingerprint, sections, shared items, the Other Apps switch) and its page. |
| `TaoMediaViewer.kt` | The full-screen media viewer: its pages and their window, zoom and paging, the bars. |
| `TaoVoice.kt`, `TaoVoiceUi.kt` | The recording gate (hold, release, slide, toggle — the Apple clients' state machine), recorder, player, waveform; the mic and the voice bubble. |
| `TaoSpeech.kt` | Transcription: what the phone can do for the speech language, the language, decoding to 16 kHz PCM, the on-device recognizer session. |
| `TaoWalkie.kt` | The Walkie-Talkie: what it plays or reads out, the voice for a text, the speaker, the page and its button, the Talk capsule. |
| `TaoCamera.kt` | Camera photos: upright, metadata-free JPEG, staged like a picked file; camera videos, staged as recorded; pasted images and videos, copied out into the same folder. |
| `TaoShare.kt` | Another app's share (pure rules and the copy out): what an intent carries, which uris may be read, the names the files go by, the picker's line. |
| `TaoShareTargets.kt` | The chats in the system's share sheet: each account's sealed list of random ids, the shortcuts Android gets, their end with the lock, and the switch. |
| `TaoPaste.kt` | What a pasted clip holds (pure rules): which items are photos and videos, the room left, the formats that keep their bytes, the names they go by; the copy out of a clip's uri. |
| `TaoVideo.kt` | The MP4s this phone makes with Media3 Transformer: a video for a message (its plan, poster, length, size) and a video avatar. |
| `TaoVideoUi.kt` | A video's poster tile in a bubble, an album and Contact Info, and the media viewer's video page with ExoPlayer. |
| `TaoAlbum.kt` | A message's photos and videos as one album: which attachments, the rows rule, the grid and its photo tiles. |
| `TaoAvatarVideo.kt` | Video avatars: how account JSON and the IAM name one, the files kept by digest, the muted looping layer of a large avatar. |
| `TaoSettingsModel.kt` | Settings' rules: onboarding stages, the sync phase and connection words, push status, the Activity log, server info, message text size. |
| `TaoProfileAvatar.kt` | The account's own photo: what may be one, and the display-scale JPEG it is kept and published as. |
| `TaoCodePicture.kt` | A code to be scanned: the Baukode as shapes, the QR code for what does not fit, the picture to share. |
| `TaoQr.kt`, `TaoQrScanner.kt` | What a scanned code is and how frames and pictures are decoded, Baukode and QR; the scanner layer over the app. |
| `TaoNotifications.kt`, `TaoNotificationFace.kt` | Local notifications — a conversation per chat, with its shortcut's short life — and the background inbox worker; a chat's or an author's face as a bitmap. |
| `TaoAccountScope.kt` | One account's space: its preferences, files, databases, Keystore entries, and its memory of the server (clock, key chains, bindings, capabilities). `primary` keeps the names of the builds before spaces. |
| `TaoAccountRegistry.kt` | The sealed list of the device's accounts (`accounts.sealed`), each with its push tag. |
| `TaoAccountsHost.kt`, `TaoAccountsUi.kt` | All accounts of the device: a `TaoRepository` for each, which one is shown, adding and leaving, whose a push or a link is — and the switcher, Sign Out and whose chats these are. |
| `TaoMutes.kt`, `TaoMuteUi.kt` | The muted chats — in force, their ends, the words for one — and the Notifications row, the bell and We's page. |
| `TaoNotificationActions.kt` | Reply and Mark as Read: the kept action, its receiver and its job. |
| `TaoNotificationSounds.kt` | The notification sounds' catalog (`docs/notification-sounds.json`) and which sound, so which channel, a notification takes. |
| `TaoCallEngine.kt`, `TaoCallSession.kt`, `TaoCallCamera.kt` | A call from start to end, pure Kotlin over four interfaces (host, room, devices, phone): its states, who counts in the room, the camera, mute and hold. |
| `TaoCallWire.kt`, `TaoCallData.kt`, `TaoCallLive.kt` | The call object, invite and call line; the sealed `tao.call` packets; the live socket with `calls=1`. |
| `TaoCallRoom.kt`, `TaoLiveKitRoom.kt`, `TaoCallTrackGate.java` | The room as the engine sees it, and LiveKit behind it: encryption, one owner per local track, no sound before it was taken, closing without a crash. |
| `TaoCallShown.kt` | A call with a bot that talks: the avatar's ring, the tiles, the summary's card and chips. |
| `TaoCallCenter.kt`, `TaoCallPhone.kt`, `TaoCallAudio.kt` | The process's calls: accounts, pushes, the lock; Telecom, the notification, the service, ringing; where the sound goes. |
| `TaoCallActivity.kt`, `TaoCallScreen.kt`, `TaoCallVideo.kt` | The call's own task over the lock screen, picture in picture; the voice screen, the pictures, the strip, the header's button. |
| `TaoPush.kt` | FCM: starting Firebase, the token the broker gets, and what a push does. |
| `TaoUpdater.kt` | Updates from the download page: the check, the download and its checks, the install, its worker and receiver. |

All engine work runs on one serial thread; the screens read one `StateFlow<TaoAppState>`,
the shown account's. Inline
attachment bytes stay in SQLite: chats in memory hold a marker and load the bytes when shown.

## Build and test

Requirements:

- JDK 17–24 (tested with JDK 21)
- Gradle fetches AndroidX Media3 **1.9.4** (ExoPlayer, UI, Transformer, Effect) for video messages
  and video avatars: the newest line that builds with `compileSdk` 35 (1.10 needs 36)
- Gradle fetches MapLibre Native **13.7.1** (`org.maplibre.gl:android-sdk-opengl`) for maps: the OpenGL
  ES build, as plain `android-sdk` renders with Vulkan since 13.0. Only `arm64-v8a` and `x86_64` are
  packaged, the ABIs `libtao_core.so` is built for
- Android SDK platform 35 and Android NDK `27.2.12479018`
- Rust targets `aarch64-linux-android` and `x86_64-linux-android`
- `cargo-ndk` (`cargo install cargo-ndk`)

Set `ANDROID_HOME` and `ANDROID_NDK_HOME`, accept the Android SDK licenses, then run:

```sh
./gradlew :app:assembleDebug :app:testDebugUnitTest
./gradlew :buildSrc:test                   # the google-services.json reader
./gradlew :app:connectedDebugAndroidTest   # needs a device or an emulator
```

The Gradle pre-build task regenerates Kotlin bindings from the host Rust library and builds
`libtao_core.so` for arm64 and x86-64 Android. Generated binding source is checked in; native
libraries and Gradle build output are not.

`connectedDebugAndroidTest` uninstalls the app when it finishes, and with it any account on that
device: run it on an emulator, not on a phone that holds a real account.

`TaoSignOutBrokerTest` is skipped unless the run names a real broker and an invitation there (`adb reverse` brings a
local one to the emulator): `-Pandroid.testInstrumentationRunnerArguments.taoBroker=http://127.0.0.1:1033` and
`-Pandroid.testInstrumentationRunnerArguments.taoInvite=CODE`.

### Release APK

`./gradlew :app:assembleRelease` signs `app/build/outputs/apk/release/app-release.apk` when four
Gradle properties name the release key. Keep them in `~/.gradle/gradle.properties`, never in this
repository:

```properties
taoReleaseStoreFile=/absolute/path/to/tao-release.jks
taoReleaseStorePassword=…
taoReleaseKeyAlias=tao
taoReleaseKeyPassword=…
```

Without them the release APK is left unsigned. Android installs an update only over an app signed
with the same key, so back the keystore and its password up: a phone whose app was signed with a
lost key has to uninstall it, which takes the account on that phone with it. Install with
`adb install -r app-release.apk`, or copy the file to the phone and open it there (Android asks
once to allow installs from that app). The APK runs on 64-bit Android 9 and later.

Give every release a build number: `-PtaoBuild=yyyyMMddHHmmss`, its UTC moment ("Updates" below).

An APK you hand out should carry the licences of what is in it. `./gradlew :app:releaseLibraries` lists its libraries in
`app/build/release-libraries.txt`; `-PtaoLicencesFile=<text>` puts your text into the app as the asset
`THIRD-PARTY-LICENCES.txt`.

### Updates

A release can update itself from a download page of your own. Two more Gradle properties, kept with
the release key, tell it where releases are published and the bearer token that fetches them (at least
32 characters):

```properties
taoUpdateUrl=https://downloads.example.org/android
taoUpdateToken=…
```

The build's UTC moment, `-PtaoBuild=yyyyMMddHHmmss`, is its number: that stamp is `BuildConfig.TAO_BUILD` and the build the download page
publishes, and the version code is the same moment in minutes (`buildSrc/.../TaoBuildNumber.kt`), so
every release installs over the one before. A debug build, or one without these properties, never
looks for updates.

`TaoUpdater.kt` asks `<taoUpdateUrl>/latest` every six hours (and from Settings → Updates); a later
build is downloaded, checked against the published size and SHA-256, and against this app's package
and signing key, then installed with PackageInstaller. From Android 12 the app updates itself without
a prompt once the person has let Tao install apps (`UPDATE_PACKAGES_WITHOUT_USER_ACTION`); on Android
9–11, and whenever Android asks anyway, the system's install prompt opens — at once in front, else
from a notification. An update found while the app is in front waits until it leaves the screen, and one found during a
call until the call is over, whoever asked for it.
A phone with a build from before this — version code 1 — needs the new APK installed by hand once.

### Push

FCM needs the Firebase app's `google-services.json`, which stays outside this repository as well:
a Gradle property names it, again in `~/.gradle/gradle.properties`:

```properties
taoGoogleServicesFile=/absolute/path/to/google-services.json
```

The build reads the project id, app id, API key and sender id of `team.oranges.tao` from it into
`BuildConfig` (`buildSrc/src/main/kotlin/TaoGoogleServices.kt`) and the app starts Firebase itself;
there is no google-services plugin. Without the property those fields are empty and push is off —
the app keeps polling. The broker sends through FCM when it runs with
`TAO_FCM_SERVICE_ACCOUNT_FILE` for the same Firebase project and then advertises `fcm-push`
(`docs/protocol.md`, push tokens); only then does the app register its token.

## Against a local server

Debug builds may use plain HTTP to the development machine (`10.0.2.2` from the emulator,
`127.0.0.1`/`localhost` through `adb reverse`); release builds accept only HTTPS.

```sh
cd Server && TAO_BIND=127.0.0.1:18734 TAO_DB=/tmp/tao-android.sqlite3 cargo run --release
```

Then choose "Create an account", tap the server line and enter `http://10.0.2.2:18734`.
`tools/qa_bot.py` is a bot that exercises streaming, Markdown, buttons, secrets and reactions,
and `tools/person.py` is a second human account to talk to (messages, reactions, edits, read
receipts, photos, voice notes; `inbox DIR` saves what it receives); both run from `Bot/` with
`PYTHONPATH=.`, see their headers.

The emulator's camera can show a picture: start it with `-camera-back imagefile:card.jpg`. Its
frames are the picture turned a quarter and cropped to the left 720 columns of a 1280×960 card, so
a code meant for the scanner goes around (360, 480); the file is read again each time the camera
opens, so another picture needs no restart. In this mode the preview stays black —
only the analysis stream gets the picture — but scanning works; `-camera-back emulated` shows a
live preview.

Maps need a style: start the broker with `TAO_MAP_STYLE_URL` (and `TAO_MAP_DARK_STYLE_URL`), e.g.
OpenFreeMap's keyless `https://tiles.openfreemap.org/styles/positron` and `…/styles/dark`. Without
it location cards show coordinates. `adb emu geo fix LON LAT` gives the emulator a fix — send it
again once Location is waiting for one — and `person.py location` shares a point back.

`adb shell am broadcast -n team.oranges.tao/.TaoDebugSyncReceiver` (debug builds) runs the
background inbox check now instead of waiting for WorkManager. A local broker started with
`TAO_FCM_SERVICE_ACCOUNT_FILE` pushes too, and an emulator with a Google APIs image receives it.

The local SQLite cache is app-private, and its message content is sealed under the store key ("Local store encryption" above).

### Calls

Calls use `io.livekit:livekit-android` 2.28.2 (Apache-2.0; later versions bring a second native library) and
`androidx.core:core-telecom` (Apache-2.0). They need a broker that runs with LiveKit (`readme.md`).
Of JAIN SIP, which LiveKit brings to read session descriptions, only the SDP parser goes into the app (`sdpParserJar` in
`app/build.gradle.kts`, `TaoSdpParserTest`).

`tools/call_interop/call_interop.py` proves them against the Apple clients' own engine. It starts a
`livekit-server`, a broker and a headless peer built from the Apple app's sources (`ApplePeer.swift`), and runs
three instrumented classes on one device: `TaoCallInteropTest`, the room alone; `TaoCallAppTest`, the whole app with its
engine, notification, service and screens; and `TaoCallAgentAppTest`, the app and a bot of the real Bot library
(`agent_bot.py`): its tiles, the tap that interrupts it, and its summary. Both sides send a tone and a drawing, and each test asks whether the other side
decoded them; no microphone or camera is recorded. Without the tool the three are skipped.
`TaoCallAccountsAndroidTest` needs none of it: two accounts, two made-up servers and the process's one call.

```sh
ANDROID_SERIAL=emulator-5590 TAO_BROKER_BINARY=…/tao-silence-server PRODUCTS=…/Build/Products/Debug \
  tools/call_interop/call_interop.py
```

It needs a Mac with `livekit-server` and a Debug build of the Mac app (`PRODUCTS`). `BOT_PYTHON` names a Python with the Bot
library's `calls` extra (default `Bot/.venv`); without one the bot's class is left out. `TEST` picks a class or
`class#method`. `TaoCallAppTest` sets a PIN on the device and takes it away again: use an emulator of your own.
