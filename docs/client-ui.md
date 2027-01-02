# TaoS Client UI Specification (macOS + iOS/iPadOS)

> **Status:** the design the shipped clients implement, written 2026-09-11 and kept up to date
> since. It is the reference for any further UI work: change this document
> when the design changes.
>
> **What it covers.** The 2026-09 redesign that rebuilt both native clients as a mainstream
> messenger. The base is an Apple-native skeleton (one `NavigationSplitView` plus one trailing
> `.inspector` on every device, system components first, Liquid Glass only on the control layer),
> with a Telegram-style equal-width bot keyboard, swipe-left-to-thread, an always-visible connection
> lamp, and a family-first Talk entry, activity log and a composer tray that takes several dropped files at once.
>
> **Scope.** View work plus the minimal local model additions listed in §7 (referenced by their
> gap ids `G-…`). Features that need protocol or server work — group chats, human typing
> indicators, presence for people, muting, delete-for-everyone, quote-reply, forward, contact
> rename — are recorded as non-goals in §9 and appear nowhere as UI.
>
> **Verification notes.** Every SwiftUI/QuickLook API named here was checked against the Xcode SDK
> `.swiftinterface` files; §0 and the per-API notes below record which are iOS 26 / macOS 26 only
> and therefore gated, and which are unavailable on macOS and live inside `#if os(iOS)`. Colour
> contrast was computed with the WCAG 2.x formula; every custom text token measures at least 4.5:1.
>
> **Reading order.** §0 is the one-page summary. §2 and §10 give the tokens and the shared
> `TaoUI.swift` file; §3 and §4 are the screens; §5 covers platform doors and §6 accessibility. §7
> is the model contract, §8 the feature-parity map, §9 the non-goals, §11 the demo data set and the
> screenshot proof.
>
> Implementation notes — file layout, the shared design system, demo mode, tests and verification —
> are in [client-ui-implementation.md](client-ui-implementation.md); the client's sync contract is
> in [client.md](client.md).

---

## 0. Summary — selected direction

**Decision:** use concept 3 ("Workspace") with concept 2's light paper-and-green palette. Keep system-controlled dark appearance as a supported alternative; the visual direction and supplied mockups are light-first. Contacts remain reachable from New Chat / Quick Actions rather than taking one of the four iPhone destinations. The rest of this specification records the common cross-platform structure and platform-native implementations.

1. **One product, four iPhone destinations.** The shared conversation skeleton is a Chats list leading to a Chat detail, with **one trailing inspector** for Contact Info or a Thread. It collapses to a stack plus a thread sheet on iPhone, shows columns on iPad and Mac, and becomes Messages-for-Mac on desktop. The iPhone tabs are **Chats · Saved · Apps · Settings**; Contacts open from New Chat / Quick Actions. iPad and Mac retain their split/sidebar navigation, with the same destinations and actions available in the sidebar, toolbar, or profile area. The Mac keeps the detached Thread window and native Settings scene. iPad never wraps the split view in `.sidebarAdaptable`. On iOS, selected chat and navigation path remain **model-owned** (G-29), exactly like Mac selection; iPad windows mirror them (per-window state is G-30, out of scope).
2. **The Chats list is the home and is never empty while contacts exist.** Active chats are sorted by last activity, with pinned chats first. Contacts without messages come next, labelled "Say hello 👋" for people and "Bot · tap to start" for bots, so a fresh family import shows everyone. Each row has a photo or initials avatar (bots use a rounded-square avatar and a small **Bot** badge), a relative time (14:05 / Yesterday / Mon / 12 Mar), a 2-line preview with "You:", **Draft:** and "typing…", delivery ticks, and an unread badge. Rows support swipe and menu actions: Pin Chat, Mark Unread/Read, Contact Info, Talk and Remove. Search filters contacts and chats (G-22 scope); there is no message search.
3. **A familiar chat screen.** The header is tappable and shows the avatar, the name and a status line ("Bot · online", "typing…", "Updating…", "Offline"). Below it sits a compact top row: a pinned-message preview with a banner toggle, or a one-line bot summary. Banners start collapsed and expand on request. The timeline has sticky day capsules and an **Unread Messages** band, and a chat opens at that band. A jump-to-latest button shows a count of new messages, and every jump briefly highlights its target message.
4. **Messenger bubbles in forest and paper.** Mine use the deep paper-green accent with white text; incoming bubbles are warm ivory on a soft paper background. The last bubble of a group has a tail. For text, time, "edited" and the delivery glyph normally appear only on the last bubble of a group (pending and streaming states remain visible). When shown, they sit inside the bubble: inline for single-line text, otherwise on a compact trailing row. The ticks keep today's meaning and words — ✓ **Sent**, ✓✓ **Read** (a receipt means the message reached the peer's device; changing that is G-18, out of scope). Media runs edge-to-edge, and voice notes show a duration and a pseudo-waveform. Files and videos open in Quick Look. Reaction **chips** toggle on tap; long-press or hover shows who reacted. Bot buttons form an **equal-width keyboard grid**, so the six dice fit on one row, and threads get an **"N Replies ›"** link.
5. **The composer follows the Messages layout.** It is a `+` button plus a capsule field with the **mic inside the capsule that turns into Send**. Drafts, edits and staged attachments are kept per chat, keyed by contact (G-05). Pasting or dropping media stages it with a preview instead of sending it (G-27). An edit accessory shows the original text. Recording stays **hold-to-record** (hold the mic or ⌘R), now with an elapsed timer, slide/drag-away and Esc cancel, a fix for the start/stop race, and a real accessibility toggle action (G-26). On iPhone the software Return key inserts a newline; a hardware keyboard sends with Return.
6. **Threads stay threads.** They open by double-tap (iOS, kept) or double-click (Mac, kept), by swiping left on a bubble (iOS; this never fights back navigation), from the hover bar, from the context menu, from the "N Replies" link, or from the header's list of the chat's latest threads (§4.7.2). Replies are edited in the thread's own composer through `submitEdit(messageID:text:)`. On the Mac, the detached Thread window is kept, its red-button close bug is fixed, and drops and pastes are accepted.
7. **Status is quiet but never hidden.** iOS always shows a small connection lamp, green, orange or red, and switches the title to "Updating…" / "Offline" when the client is not ready. The Mac keeps its footer with a live reconnect countdown. Failures of an action the user took appear as a toast at the place where they happened; background loops never toast. Every `status` string — each one is classified in §4.21 — is kept in **Settings › Advanced › Connection & Activity**, a ring buffer of the last 100 entries that is one tap from the lamp or footer.
8. **Honest trust.** The app never claims "end-to-end encrypted" (server-trusted bots exist, and contact kind is not reliable). Contact Info shows a key fingerprint with a neutral "compare with their device" note, and bots also get an "About bots" caution. A server-trusted bot (the server reads its chat, [protocol.md](protocol.md#account-trust)) wears 🤖 before "Bot". A transfer that would replace another account, bring other keys for this one, move it to another server, or set up an account from a link on an empty device asks first (§4.18); the other identity confirmations stay deferred (N-05, §9).
9. **The Mac is keyboard-complete and discoverable.** The existing `NSEvent` monitor remains the engine for every existing custom shortcut. Each monitor acts only on its own window and never while a sheet is open, and a new **Chat** menu mirrors those shortcuts. **⌘N stays New Window**; New Chat uses **⇧⌘N** (the only new key equivalent). Media and files open in Quick Look. Drops and pastes are staged in the composer's tray, several files at once included, and the tray goes as one message.
10. **Accessible by construction.** Every gesture also has a menu item or button and a VoiceOver action. There are rotors for unread, voice and pinned messages, Magic Tap starts and stops recording (iOS), and the Large Content Viewer works on icon-only controls. Every existing label and hint is kept verbatim. Custom colour tokens measure at least 4.5:1, and white is never placed on a light accent.
11. **Minimal model work.** Only the in-scope gap ids are added, plus four small bug-fix hooks. Every new persisted field is Optional or decoded with `decodeIfPresent`. Every new `@Published` value is assigned only when it changes (the existing equality-gating practice), and playback progress and the activity log live on separate `ObservableObject`s. The iOS UIKit composer bridge keeps all its stability invariants; its four behavioural edits are listed in §4.10.
12. **One small shared file, provable by screenshots.** `Client/TaoS/TaoS/TaoUI.swift` (prefix `TaoUI…`) holds only tokens (colour, metrics, materials with iOS 18 fallbacks), the avatar palette/initials/avatar view, the bubble and ensō shapes, date formatting and message grouping helpers. Every other component is written per target (`Tao…` / `TaoIOS…`, §10.8). A DEBUG-only demo mode seeds a family of 5 people and 5 bots with no network or Keychain access and drives a scripted screenshot matrix in light and dark (§11).

---

## 1. Design principles

1. **Familiar first.** Anyone who uses Telegram, WhatsApp, iMessage or Signal should manage without a hint. That means a list sorted by recency with times, ticks and badges, tailed bubbles, long-press for actions, a swipe to reply (here: *Reply in Thread*), holding the mic to record, and a tab bar with Settings on iPhone. The ink-and-paper identity is a restrained skin and never replaces a convention.
2. **It shipped with the OS.** Reach for `List`, `NavigationSplitView`, `.inspector`, `.searchable`, `TabView`, `Settings`, toolbars, context menus, `ShareLink`, `PhotosPicker`, Quick Look and `ContentUnavailableView` before building anything custom. Custom drawing is limited to the bubble, the composer, the recording state and the bot keyboard grid. The iOS long-press overlay is **not** custom: we use the system context menu with a reaction palette.
3. **Conversations first, plumbing last.** The first screen shows the people and bots you talk to. Device labels, server URLs, registration buttons, raw keys and broker statistics all still exist but live one level down, under Settings › Account / Advanced.
4. **Quiet by default, never silent about problems.** Routine noise stays off the main UI: "Received 3 messages", "Sent.", "Ready.". Connection state is always visible but small (a lamp or footer line). Failures of something the user did appear next to where they acted; background failures show through the connection state. Nothing is dropped: every status line has a surface named in §4.21 and reaches the Activity log.
5. **Bots are contacts that can do more.** They share the same list, chat and bubbles. A bot adds a rounded-square avatar, a "Bot" badge, an optional banner, inline buttons, streaming "typing…" and presence. Bots never need a place of their own.
6. **Every action has three doors:** a visible control (button or menu), a platform gesture or shortcut, and a VoiceOver action. Nothing is reachable only through a hidden gesture.
7. **Honest trust.** Make no encryption claims we cannot prove. Show fingerprints for verification. Identity actions keep today's semantics; adding confirmations to them is deferred (N-05, §9).
8. **Green on paper, sparingly.** Use one forest-green accent, one warm paper tone behind conversations, one ensō mark (drawn in code) in onboarding and empty states plus a 6 % watermark in Walkie-Talkie, and New York serif only for the three welcome headlines. Everything else uses San Francisco and system colours.
9. **Same words, same icons, same order.** A menu item, a settings section and a placeholder keep their name, SF Symbol and position on Mac, iPad and iPhone (e.g. Settings › Advanced › Connection & Activity and Settings › Advanced › Storage on both; "Voice message" on both). Platform idioms change the *door*, never the *room*. The one deliberate exception is the persistent connection word, where each platform keeps its shipped string: iOS "Connected" (I-LIST-07) and macOS "Online" (M-LIST-06).
10. **Per-chat memory.** A draft, an edit in progress, a staged photo and an unread position belong to *that* chat and never leak into another conversation.
11. **Stable while typing.** No redesign element may republish unchanged model state while the user types. Without this rule the iOS keyboard kept disappearing.

---

## 2. Visual language & tokens

All tokens live in the shared file `Client/TaoS/TaoS/TaoUI.swift` (§10.1–§10.7); components are written per target (§10.8). Component names written `Tao[IOS]X` mean `TaoX` in the macOS target and `TaoIOSX` in the iOS target. The shared file is compiled into both app targets: the macOS synchronized folder picks it up automatically, and it must be added by hand to the iOS target's PBXFileReference, PBXBuildFile, group and Sources phase, exactly like `TaoCore.swift`.

### 2.1 Colour

`Color(taoLight:dark:contrastLight:contrastDark:)` builds dynamic colours. On macOS it uses `NSColor(name:dynamicProvider:)` and matches `.aqua / .darkAqua / .accessibilityHighContrastAqua / .accessibilityHighContrastDarkAqua`. On iOS it uses `UIColor { traits in … }` with `userInterfaceStyle` and `accessibilityContrast`. Hex values below are sRGB; "@ n %" means opacity.

**Accent: the two-token rule (Sumi & Pine house theme).**

| Token (`TaoUIColor.…`) | Light | Dark | Increase Contrast L / D | Use | Measured |
|---|---|---|---|---|---|
| `accentFill` | `#234B3A` | `#2C5E49` | `#18382B` / `#214A39` | **every interactive surface that carries white text or glyphs**: unread badge, send button, `.borderedProminent`/`.glassProminent` buttons, iPad sidebar selection, recording-lock pill | white on it 9.84 / 7.55 / 13.21 / 10.17 |
| `accentText` | `#1F4F3C` | `#89C4A8` | `#143A2B` / `#A7DBC1` | accent **text and glyphs on backgrounds**: links, "N Replies", "typing…", unread row time, pinned-bar label, borderless buttons, bot-button titles, toolbar glyphs | on white 9.4; on washi 8.5; dark on obsidian 9.2; IC dark 13.1 |

- **AccentColor asset:** light `#234B3A` in both targets. Dark differs per target: macOS `#2C5E49` for filled controls; iOS `#89C4A8` for glyphs and labels. White-on-accent controls explicitly use `TaoUIColor.accentFill`; the iPad sidebar uses `accentText` on its soft selection fill. The iOS target needs `ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor`. Verify selected rows, contrast and tint in both appearances.

**Conversation surfaces (Sumi & Pine)**

| Token | Light | Dark | IC L / D | Use | Measured (text ≥ 4.5 required) |
|---|---|---|---|---|---|
| `chatBackground` | `#F6F4EF` (washi) | `#111312` (obsidian) | `#FAF9F5` / `#0A0C0B` | timeline, thread, walkie, onboarding hero | — |
| `outgoingBubble` | `#1E332A` (sumi-pine) | `#1F3A30` (sumi-pine) | `#15261F` / `#183027` | my bubbles (separated from `accentFill` in house theme) | white 13.56 / 12.24 |
| `outgoingText` | `#FFFFFF` | `#FFFFFF` | — | text in my bubbles; links white + underline | 13.56 / 12.24 |
| `outgoingSecondary` | `#C4D4CC` | `#B5C9BF` | `#FFFFFF` / `#FFFFFF` | time, ticks, "edited", duration in my bubbles | 8.7 / 7.1 / 13.56 |
| `incomingBubble` | `#FFFFFF` (crisp white) | `#1B1E1C` (dark slate) | `#FFFFFF` / `#202422` | their bubbles | — |
| `incomingStroke` | `#191B1A` @ 10 %, 0.5 pt | `#EEF0EC` @ 11 %, 0.5 pt | @ 22 % / @ 24 %, 1 pt | **always drawn**, keeping clean bubble edges on washi and obsidian | — |
| `incomingText` | `#191B1A` (sumi ink) | `#EEF0EC` (washi ink) | `#0B0D0C` / `#FFFFFF` | their text | 17.3 / 14.4 |
| `incomingSecondary` | `#5D625E` | `#98A09A` | `#3F4440` / `#BAC2BC` | time, "edited", sizes, durations in their bubbles | 5.7 / 7.0 |
| `codeBackground` | incoming: `#191B1A` @ 5.5 %; outgoing: white @ 11 % | incoming: white @ 7 %; outgoing: white @ 12 % | + 0.5 pt stroke | inline code, code blocks, table header | — |
| `bannerBackground` | `#234B3A` @ 6 % over washi | `#89C4A8` @ 11 % over obsidian | + 1 pt `accentText` @ 60 % | bot banner card (content, never glass) | — |
| `bannerStroke` | `#234B3A` @ 20 %, 0.5 pt | `#89C4A8` @ 26 % | 1 pt | banner edge | — |
| `unreadBandFill` / `unreadBandHairline` | `#234B3A` @ 7 % / @ 22 % 0.5 pt | `#89C4A8` @ 12 % / @ 28 % | hairline 100 % | "Unread Messages" row; label in `accentText` | — |
| `highlightFlash` | `#234B3A` @ 16 % | `#2C5E49` @ 30 % | — | 1.2 s flash on a jumped-to message (overlay above the bubble fill) | — |
| `mediaOverlay` | black @ 55 % | same | black @ 70 % | time/ticks capsule on images | white text ≥ 4.74 over a white photo |
| `reactionChipFill` | `#FFFFFF` + separator stroke | `#242826` + separator stroke | 1 pt stroke | reaction chip | text primary |
| `reactionChipMineFill` / `…MineStroke` | `#234B3A` @ 12 % / `#1F4F3C` 1 pt | `#2C5E49` @ 34 % / `#89C4A8` 1 pt | — | my reaction | — |
| `kindBadgeFill` / `kindBadgeText` | `#ECEAE4` / `#4B504C` | `#262A28` / `#C6CEC8` | text primary | "Bot" capsule | 6.8 / 8.9 |
| `draftLabel` | `#C23B26` (hanko) | `#F06A57` (hanko) | `#9E2A19` / `#FF8875` | "Draft:" prefix in rows | 5.3 / 6.2 |
| `qrCard` | `#FFFFFF` always | `#FFFFFF` always | — | the card under every code to scan. A Baukode brings its own cream field, so the card is only its frame; for the v1 transfer QR code it is the quiet zone | — |
| `mediaViewerBackground` | `#000000` | `#000000` | — | iOS media viewer | — |

**Semantic (dots, never text colour):** `online` = `Color.green`, `connecting` = `Color.orange`, `offline` = `Color.red`, `recording` = `Color.red`, `destructive` = role `.destructive`. When status is shown in words, the words use `.secondary` or `.primary`, never green.

**System colours** are used for the chat list, contacts, settings, sheets and popovers (`systemBackground`, `systemGroupedBackground`, Mac window and sidebar materials, `.primary`/`.secondary`). Only surfaces that hold a conversation use `chatBackground`.

**Contrast statement (corrected).** Every *custom* text token above measures ≥ 4.5:1. System semantic colours follow Apple's defaults; for example `secondaryLabel` is about 3.4:1 on white in light mode and is used for row previews and captions, as in every reference messenger. Increase Contrast raises the system colours automatically, and this spec adds stronger bubble strokes and darker text tokens. Users who need larger text use the system Dynamic Type setting (iOS); there is no in-app text-size preference (§9). Non-text edges that fall below 3:1 (bubble on paper) are always stroked.

### 2.2 Avatars (`TaoUIAvatar`)

- **Photo** → clipped to the avatar shape. **No photo** → a two-colour gradient (top-leading → bottom-trailing) with up to two white initials in `.system(size: max(9, size × 0.38), weight: .semibold, design: .rounded)`.
- **Palette and hash are exactly today's iOS ones** (I-LIST-08 PRESERVE), so existing users keep their colours and macOS gains them (G-32). Hash: `seed.unicodeScalars.reduce(UInt32(0)) { $0 &* 31 &+ $1.value } % 6`, with seed = `accountID`. Palettes in order: `[blue, teal]`, `[indigo, pink]`, `[green, mint]`, `[orange, red]`, `[purple, cyan]`, `[brown, orange]` (system colours).
- **Initials** (ported from `TaoIOSContact.initials`): the first letter of each of the first two whitespace-separated words of `displayName`, uppercased. Fallback: the first two characters of `shortAccount(accountID)`, uppercased.
- **Shape:** people and unknown kind → `Circle`. **Bots** (`kind == .bot`) → continuous rounded square with corner radius `0.28 × size`. This is the one pre-attentive bot cue; a text "Bot" badge accompanies it in rows and headers. The shape is a cue, not a claim, so an occasionally mislabelled kind is harmless.
- **Stroke** 0.5 pt `primary @ 8 %`. **Presence dot** (bots only, when `isContactOnline`, M-LIST-05): `online` fill, diameter `max(7, size × 0.34)` (kept formula), a 2 pt ring in the surrounding background colour, placed bottom-trailing (on the corner arc for squircles), a11y "Online".
- **A11y:** "<name> avatar" (I-LIST-08), `.accessibilityHidden(true)` when it sits next to a visible name inside a combined element. `.accessibilityIgnoresInvertColors()`.
- **Video avatar** ([protocol](protocol.md#video-avatars)): `TaoUIAvatar(videoURL:)` loops the cached MP4 **muted** over the still (`AVQueuePlayer` + `AVPlayerLooper` in an `AVPlayerLayer`, aspect-fill, clipped to the avatar shape; the still shows until the first frame). Only the **large** avatars pass it — the Contact Info hero (§4.15), Settings › General (Mac) and the profile editor of Edit Profile and onboarding ③ (iOS); headers, pickers and notifications keep the still. It pauses when the avatar leaves the window or is scrolled out of view, and shows the still while Reduce Motion or Low Power Mode is on.
- **Tap to play** (chat list and Contacts directory rows, both platforms): for a contact with a video avatar the row's avatar is its own borderless button (`TaoAvatarTapToPlay`, `Tao[IOS]RowContactAvatar`) and **never opens or selects the chat**. A tap plays the video in place in that small avatar — muted, from the start, **once** — then the still returns; a second tap while it plays stops it. One avatar plays at a time app-wide (`TaoAvatarPreviewPlayer`: another tap replaces it); the row leaving the screen stops it. A file not on disk yet is fetched first (a spinner on the avatar) and plays only if the row is still there and nothing else was tapped meanwhile. An explicit tap plays even under Reduce Motion or Low Power Mode. The row carries the accessibility action **"Play Video Avatar"**. Contacts without a video avatar keep the avatar as part of the row, exactly as before. Files are fetched once per digest into `Application Support/TaoS/avatar-videos/<sha256>.mp4` and dropped when nothing refers to them (`TaoAvatarVideoCache`).
- **Sizes (pt):**

| Place | iPhone | iPad | macOS |
|---|---|---|---|
| Chat list row | 52 | 52 | 40 |
| Contacts directory row | 40 | 40 | 32 |
| Chat header | 32 | 32 | 24 (toolbar) |
| Contact Info (hero, §4.15) | full width, edge to edge | inspector width, ≤ 420, radius 22 | inspector width, ≤ 420, radius 18 |
| Sidebar me-bar / Settings profile row | — / 60 | 28 / 60 | 24 / 64 |
| Walkie-Talkie | 88 | 88 | — |
| Share My Contact | 64 | 64 | 64 |
| Reaction "who" list | 24 | 24 | 20 |

### 2.3 Typography

iOS uses Dynamic Type text styles only. macOS uses text styles, except that message content uses a fixed 14 pt (macOS has no Dynamic Type, and 13 pt is too small for a messenger).

| Element | iOS | macOS |
|---|---|---|
| Tab root titles (Chats, Saved, Apps, Settings) | `.largeTitle` (collapses to inline) | sidebar has no visible title |
| Row name | `.body.weight(.semibold)` | 13 semibold |
| Row preview (2 lines) | `.subheadline`, `.secondary` | 12 regular |
| Row time | `.subheadline.monospacedDigit()`; `accentText` when unread | 11 monospaced digits |
| Unread badge | `.caption.weight(.semibold).monospacedDigit()` | 10 semibold monospaced |
| "Bot" badge | `.caption2.weight(.semibold)` | 10 semibold |
| Chat header name / status | `.headline` / `.caption` | window title / `navigationSubtitle` (system) |
| Bubble text | `.body` (17) | `.system(size: 14)` |
| Jumbo emoji (1–3 emoji only) | `.system(size: 48)` via `@ScaledMetric(relativeTo: .largeTitle)` | 40 |
| Bubble footer (time, edited) | `.caption2.monospacedDigit()` | 10 monospaced digits |
| Day capsule / unread band | `.footnote.weight(.semibold)` | 11 semibold |
| "N Replies" link | `.footnote.weight(.semibold)` `accentText` | 11 semibold `accentText` |
| Bot keyboard buttons | `.subheadline.weight(.semibold)` | 12 semibold |
| Voice duration | `.caption.monospacedDigit()` | 11 monospaced |
| Transcript | `.callout` (4 lines + More) | 12 |
| Toast | `.subheadline.weight(.medium)` | 13 medium |
| Welcome / "No Chat Selected" / empty-chat headline | `.largeTitle.bold()` / `.title2` with `.fontDesign(.serif)` (New York) | `.title2` serif |
| Settings, forms, sheets | system defaults | system defaults (`.formStyle(.grouped)`) |

Markdown code (inline and fenced) keeps Textual's monospaced style (SF Mono). There is no in-app message text-size preference (not in the in-scope list; §9).

### 2.4 Metrics

Spacing scale (`TaoUIMetrics.space…`): 2 · 4 · 6 · 8 · 10 · 12 · 16 · 20 · 24 · 32.

| Metric | iPhone | iPad | macOS |
|---|---|---|---|
| Chat list row | avatar 52, vertical padding 10 → min height 72; gap 12; separator inset aligned to the text (`alignmentGuide(.listRowSeparatorLeading)`) | same | avatar 40, padding 6 → min 52; gap 10 |
| Sidebar column | — | `navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)` | `min: 240, ideal: 290, max: 380` |
| Inspector column | sheet (compact) | `inspectorColumnWidth(min: 320, ideal: 360, max: 480)` | `min: 300, ideal: 360, max: 520` (M-THR-01 min 300 / ideal 360 kept) |
| Chat content minimum | — | — | `minWidth: 420` (M-THR-01); main window min 860 × 560 (kept) |
| Timeline horizontal inset | 12 | 16 | 20 |
| Bubble max width | `min(w × 0.78, 520)`; at accessibility sizes `w × 0.90` (w = the timeline width measured once per timeline with `onGeometryChange(for: CGFloat.self) { $0.size.width }` and passed down as a value, never `UIScreen.main`; applied as `.frame(maxWidth:alignment:)` **after** the bubble background, §4.8.1) | same | outgoing `min(w × 0.70, 560)`; incoming `max(that, w − 107)`, the row less a fixed gutter (§4.8.1) |
| Bubble min width | 44 | 44 | 40 |
| Opposite-side free space | ≥ 48 | ≥ 80 | ≥ 80 |
| Bubble padding (text) | 12 h / 7 v | same | 10 h / 6 v |
| Bubble corner radius | 18 continuous | 18 | 16 |
| Tail | 7 × 10 curl, last bubble of a group only | same | 6 × 9 |
| Spacing in group / between groups | 2 / 10 | 2 / 10 | 2 / 10 |
| Media bubble | fit inside 260 × 320 (portrait) / 280 × 210 (landscape); min 120 wide | fit 320 × 360 | fit 320 × 280; min 120 |
| Voice bubble | width 240, play 32 | 260 | width 260, play 28 |
| File chip | 240 × 56, icon tile 40 | same | 260 × 52, tile 36 |
| Bot keyboard button | height 36, radius 10, gap 6 | same | height 28, radius 8, gap 6 |
| Reaction chip | height 26, gap 4 | same | height 22 |
| Composer | padding 12 h / 8 v; `+` 36 circle; capsule min 36 (1→5 lines) radius 18; mic/send 30 inside the capsule | 1→8 lines | padding 14 h / 10 v; `+` 28; capsule min 30 → max 92 (kept clamp) radius 15; mic/send 24 inside |
| Staged tray thumbnail | 64 × 64 r 12 | same | 56 × 56 r 10 |
| Jump-to-latest | 40 circle, trailing 16, 12 above composer | same | 36, trailing 18 |
| Pinned bar | height 44, 8 h margin | same | height 36 |
| Bot banner card | radius 16, padding 12, margin 8 h / 6 v; collapsed 44 | same | radius 12, padding 10; collapsed 36 |
| **Top stack budget** | one compact 44 pt row by default; pins and banner access share the row; explicit expansion reveals the banner below; keyboard hides expanded content | same | one compact 36 pt row by default; explicit banner expansion below |
| Toast | capsule, max width 420, 14 h / 10 v | same | max 480 |
| Minimum hit target | 44 × 44 (`.contentShape` + frame on every icon button) | 44 | 28 × 28 hit, 24 visual |

### 2.5 Bubble shape & grouping

- **`TaoUIBubbleShape(tail:radius:tailSize:)`** is an `InsettableShape`. The body is a continuous rounded rectangle with the same `radius` on all four corners (iMessage anatomy: grouping shows through spacing and the tail only). The tail is drawn only when `tail != .none`, at the bottom corner on the tail side: a cubic curl that extends `tailSize.width` outward and `tailSize.height` upward, with control points at 40 % and 90 % of the tail box, closing back into the body 8 pt inside the corner. `.flipsForRightToLeftLayoutDirection(true)`.
- The same shape is used for `.clipShape` of media bubbles (image edge to edge, tail included) and for the hit shape (`.contentShape(TaoUIBubbleShape(tail:))` on both platforms). **iOS only, inside `#if os(iOS)`** (both kinds are unavailable on macOS): `.contentShape(.contextMenuPreview, shape)` and `.contentShape(.hoverEffect, shape)`, so the context-menu lift and the iPad pointer hover follow the bubble outline.
- **Grouping** (`TaoUIGrouping.positions`, §10): two consecutive root messages share a group when they point the same direction, fall on the same calendar day, are ≤ 300 s apart, have no unread band between them, **and the earlier one shows nothing below its bubble** (no reaction chips, no bot keyboard, no "N Replies" link). The tail sits on `isLast`. Inside a group the spacing is 2 pt; between groups it is 10 pt. Day capsules and the unread band always break a group.
- Typing bubbles and jumbo emoji have `tail: .none`.

### 2.6 Materials & Liquid Glass

Rule: **glass is for controls that float over content; content (bubbles, bot banner, bot buttons, cards) is never glass.** Every glass use goes through the `TaoUI` helpers (§10), which carry the iOS 18 fallback and the Reduce Transparency fallback — and, on **macOS**, §2.1's 0.5 pt `glassEdge` stroke plus a separation shadow, because Mac glass floats over the app's own flat paper and refracts almost nothing (**amended**, A30).

| Element | macOS 26 | iOS 26 (`if #available(iOS 26, *)`) | iOS 18 fallback | Reduce Transparency |
|---|---|---|---|---|
| Nav bars, toolbars, sidebar, tab bar | automatic system glass (the Mac chat toolbar is opaque `chatBackground`) | automatic; the **chat timeline** takes `.scrollEdgeEffectStyle(.hard, for: .top)` so content is cut at the bar instead of blurring through it (**amended**, A31) | automatic `.bar` | automatic |
| Mac chat-header avatar (`ToolbarItem(placement: .navigation)`) | `.sharedBackgroundVisibility(.hidden)` on the `ToolbarItem` (a `ToolbarContent` modifier) | — | — | — |
| iPad me-bar (sidebar `.safeAreaInset(edge: .bottom)`, not a toolbar) | — | plain content on the sidebar's own background; no glass, no `sharedBackgroundVisibility` | same | same |
| Composer bar | `GlassEffectContainer(spacing: 8)`: `+` as a plain icon retaining its 44 pt target; capsule `.glassEffect(.regular, in: .rect(cornerRadius: 15))`; hosted in `.safeAreaBar(edge: .bottom)`; timeline `.scrollEdgeEffectStyle(.soft, for: .bottom)`, with the timeline's bottom anchor carrying `TaoUIMetrics.softScrollEdgeClearance` so the newest bubble rests **above** the falloff (**added**, A32) | same (capsule radius 18); mic ↔ send morph with `.glassEffectID("action", in: ns)` | `.safeAreaInset(edge: .bottom)` + `.background(.bar)` + top hairline; capsule `secondarySystemBackground` + 0.5 pt `separator` stroke | opaque `secondarySystemBackground` |
| Pinned bar | `.safeAreaBar(edge: .top)` + `.glassEffect(.regular.interactive(), in: .capsule)` | same | `.safeAreaInset(edge: .top)` + `.regularMaterial` capsule + 0.5 pt stroke | opaque |
| Jump-to-latest | `.glassEffect(.regular.interactive(), in: .circle)` | same | `.regularMaterial` circle, stroke primary @ 8 %, shadow black @ 15 % r 8 y 3 | opaque |
| Day capsule (inline and floating) | `.glassEffect(.regular, in: .capsule)` | same | `.thinMaterial` capsule | opaque |
| Toast | `.glassEffect(.regular, in: .capsule)` | same | `.regularMaterial` + shadow | opaque |
| Mac hover actions | no surface of their own: plain glyphs on the bubble's fill, which fades in under them (§4.8.7) | iPad pointer hover bar: one glass capsule (26) / material (18) | — | opaque |
| Quick-reaction popover (Mac hover bar, iPad pointer hover bar), who-reacted menu | system popover/menu (glass on 26) | `.popover` + `.presentationCompactAdaptation(.popover)` (iPad only) | system material | system |
| Recording bar | capsule tinted `.regular.tint(.red.opacity(0.12))` | same | capsule fill `Color.red.opacity(0.10)` | opaque red @ 10 % |
| Walkie push-to-talk | — | `.glassEffect(.regular.tint(accentFill).interactive(), in: .circle)`; recording → red tint | solid `accentFill` / red circle + shadow | solid |
| Talk capsule, bordered header buttons | — | `.buttonStyle(.glass)` | `.buttonStyle(.bordered)` + `.buttonBorderShape(.capsule)` | — |
| Prominent buttons | `.glassProminent` tinted `accentFill` | same | `.borderedProminent` tinted `accentFill` | — |
| Media viewer chrome | Quick Look (system) | toolbar items → automatic glass; `.toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)` over black | `.ultraThinMaterial` bars | opaque |

### 2.7 Iconography (SF Symbols)

Glyphs use `.symbolRenderingMode(.hierarchical)` unless noted. Toolbar glyphs are regular weight; glyphs inside bubbles are semibold.

| Meaning | Symbol | Meaning | Symbol |
|---|---|---|---|
| Chats tab | `bubble.left.and.bubble.right` | Saved tab / Apps tab | `bookmark` / `square.grid.2x2` |
| Settings tab / Settings | `gearshape` (Advanced `gearshape.2`) | New chat | `square.and.pencil` |
| Add contact | `person.badge.plus` ("Add People" in onboarding: `person.2.badge.plus`) | My Baukode | `square.on.circle` |
| Scan Baukode | `viewfinder` | Baukode from Photos / file | `photo.on.rectangle` / `folder` |
| Contact info | `info.circle` | Bot (rows in Settings/info) | `cpu` |
| Pin chat / unpin / row pin mark | `pin` / `pin.slash` / `pin.fill` | Mark unread / read | `message.badge` / `checkmark.message` |
| Remove contact | `trash` | Search | `magnifyingglass` |
| **Talk (Walkie-Talkie)** | `person.wave.2.fill` + label "Talk" | Attach menu | `plus` |
| Camera / Photos / Files / Photo or Video (Mac) | `camera` / `photo.on.rectangle` / `folder` / `photo.on.rectangle` | Send / submit edit | `arrow.up.circle.fill` / `checkmark.circle.fill` |
| Record (idle, inside field) / held | `mic` / `mic.fill` in red circle | Recording dot | `circle.fill` red (pulse via opacity animation) |
| Cancel recording (toggled state) | `trash` | Voice play / pause | `play.fill` / `pause.fill` |
| Walkie recording | `stop.fill` | Pending / sent / read | `clock` / `checkmark` / two `checkmark`s overlapped by **−0.35 × the glyph size** (−4.5 pt at iOS's 13 pt, −3.5 pt in the Mac's 10 pt footer; **amended**, A29 — no system double check exists) |
| React | `face.smiling` | Reply in thread / swipe cue | `arrowshape.turn.up.left` |
| Thread summary | `bubble.left.and.bubble.right` | Open thread in new window | `rectangle.on.rectangle` (kept, M-THR-02) |
| Close | `xmark` | Edit | `pencil` |
| Copy / copy image / copy link | `doc.on.doc` / `doc.on.clipboard` / `link` | Select text (iOS) | `text.cursor` |
| Share / save | `square.and.arrow.up` / `square.and.arrow.down` | Save to Photos | `photo.badge.arrow.down` |
| Quick Look / open with | `eye` / `arrow.up.right.square` | Show in chat | `bubble.left` |
| Jump to latest | `chevron.down` | Pinned list | `list.bullet` |
| Offline / reconnecting | `wifi.slash` / `arrow.clockwise` | Error / success / info toast | `exclamationmark.triangle.fill` (orange) / `checkmark.circle.fill` (green) / `info.circle` (accent) |
| Key fingerprint | `key.horizontal` | Torch | `flashlight.off.fill` / `flashlight.on.fill` |
| Video file / other file | `film` / `doc` (rule kept: kind "video", `video/*`, or UTType `.movie`) | Transfer account | `iphone.and.arrow.forward` |
| Activity log | `list.bullet.rectangle` | Connection | `antenna.radiowaves.left.and.right` |
| Storage | `internaldrive` | Notifications | `bell` |

### 2.8 Motion & haptics

| Moment | Animation | Reduce Motion |
|---|---|---|
| New bubble inserted | `.transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))`, `.spring(duration: 0.32, bounce: 0.12)` | opacity only |
| Chat list reorder | `.animation(.default, value: orderedIDs)` (coalesced, §4.3.1) | none; no animation at all while VoiceOver runs |
| Mic ↔ Send swap | glass morph (`glassEffectID`) on 26; `.contentTransition(.symbolEffect(.replace))` on 18 | instant |
| Reaction chip added | chip `.scaleEffect` 0.6 → 1.15 → 1.0 spring 0.35 s | fade |
| Typing dots | `TimelineView(.periodic(from: .now, by: 0.4))` cycling •, ••, ••• | static "•••" |
| Jump button show/hide | scale 0.88 + opacity, `.easeInOut(duration: 0.16)` (kept) | opacity |
| Jump to a message | scroll + `highlightFlash` fading out over 1.2 s | flash only |
| Pinned bar next pin | the preview label carries `.id(currentPin.id)` and `.transition(.push(from: .bottom))`; the index change is wrapped in `withAnimation(.snappy(duration: 0.25))` (`push(from:)` is a transition, not a content transition) | `.transition(.opacity)` |
| Recording | red dot opacity pulse 0.8 s; the held mic scales 1.0 → 1.5 (spring) | no pulse, no scale |
| Swipe-to-thread | bubble follows the finger up to 64 pt left, then springs back (`.spring(duration: 0.25)`) | icon only, bubble does not move |
| Media viewer open (iOS) | `.navigationTransition(.zoom(sourceID:in:))` from the bubble (iOS 18+) | cross-fade |
| Toast | slide in from its anchor edge + fade, 0.25 s | fade |
| Day capsule | a floating copy fades in (0.16 s) over the top edge once the day's inline capsule has scrolled away under it, and out as the next day's capsule arrives | same |

**Haptics (iOS, `.sensoryFeedback`; none on the Mac):** recording start `.impact(weight: .medium)`, voice note sent `.impact(flexibility: .soft)`, recording cancelled `.warning`, swipe-to-thread threshold crossed `.impact(weight: .light)`, reaction chosen `.selection`, pin/unpin/mark unread `.selection`, bot button tapped `.impact(weight: .light)`, error toast `.error`, wrong code `.error`, walkie press `.impact(weight: .heavy)` / release `.impact(weight: .light)`. There is no haptic on ordinary sends or scrolling.

### 2.9 Brand touches (the house theme's complete list; colour themes: §2.10)

1. The app icon (black brush ensō + brush "S" on warm paper) stays unchanged.
2. The **ensō mark** is drawn in code — there is **no image asset** (tracing a vector from the icon is a manual design task and is not required). `TaoUIEnsoShape` (§10.3) is an open circle with a 25° gap at the upper right; `TaoUIEnsoBrush` turns it into **one** filled outline — stroked at `size × 0.09` up to 70 % of the arc, then stepped down to `size × 0.05` across the last 30 % in five round-capped segments, unioned into a single path — which gives the brush taper (**amended**, A28: two layered strokes do nothing in an opaque colour and double the alpha of the last 30 % in a translucent one). It appears on the onboarding Welcome page (120 pt), in empty states (64 pt, `.secondary`), as a 24 pt footer in Settings, and as a 6 % watermark behind the Walkie-Talkie button (320 pt). In `ContentUnavailableView` it is the label's icon: `Label { Text(title) } icon: { Tao[IOS]EnsoMark(size: 64) }`.
3. **New York serif** is used only for the Welcome headline, "No Chat Selected", and the empty-chat headline (name).
4. **Paper tone** (`chatBackground`) appears only behind conversations, onboarding and walkie.
5. **Forest green** is the one accent colour.

There is no wallpaper pattern, no textures, no custom fonts and no themed icons.

### 2.10 Appearance and colour themes (all clients)

Settings → **Appearance** has two choices, kept on the device (not synced, not in the protocol):

- **Mode**: Light / Dark / System (the default: follows the OS). Light and Dark override the OS appearance for the
  whole app (Apple: `preferredColorScheme` on every window/scene; Android: the Compose theme's dark flag).
- **Theme**: one of the themes in [`themes.json`](themes.json) — **TaoS** (the house look of §2.1, the default),
  four Daoist themes (Wuxing, Xuanmo, Qingci, Qinglü), **Bauhaus** (pure red, yellow, blue, black and
  white: my bubbles blue and theirs yellow on white in the light, yellow and blue on black in the dark, red badges), and fourteen popular ones: Catppuccin, Dracula, Nord, Gruvbox,
  Solarized, Tokyo Night, Rosé Pine, One, GitHub, Everforest, Kanagawa, Ayu, Monokai Pro, Night Owl. Each has a light
  variant and one or more dark ones (Catppuccin:
  Latte; Mocha / Macchiato / Frappé). The light variant is used in light mode, the chosen dark variant in dark mode;
  when a theme has several dark variants the picker shows them as chips under it, and the choice is remembered per
  theme. The picker is a grid of cards, each a small preview drawn in the theme's own colours for the current mode
  (page, a bubble pair, a text line, the accent) with the theme's name; the chosen card is marked. Selecting applies
  at once, no restart.

`themes.json` is the one source of the palettes (every client reads the same file). A variant's palette: `bg` (the page, chat background), `card` (lists, sheets, the incoming bubble),
`surface` (inputs, chips, secondary fills), `border`, `text`, `subtext` (secondary text, timestamps), `primary` (the
accent: `accentFill` and `accentText`, the outgoing bubble, links, badges, the send button) and the hues `red`
(destructive, errors), `green` (success, online), `yellow` (warnings), `blue`, `purple`, `pink`, `cyan`. Two more are optional: `incoming` (the incoming message
bubble alone, when it is not `card`) and `badge` (the unread badges, when they are not the accent; their digits by the
rule for text on fills). A theme that names `incoming` picks `text`, `subtext` and `primary` that read on it. Custom
colours drop both.

Derivation, identical everywhere so the themes look the same in every client:

- A theme's colours are kept wherever they already read; otherwise a colour is mixed toward `text` in steps of 10 %
  until it does: `accentText` ≥ 3:1 against `bg`, secondary text ≥ 4.5:1, hues ≥ 3.5:1.
- `text` itself must read at 4.5:1 on `bg` and `card`; when it does not it is mixed in the same steps toward white or
  black, whichever contrasts more with `bg` (and the accent fill mixes toward that text). Every palette in
  `themes.json` already reads, so this changes no theme; it is there for custom colours (below).
- Text and glyphs on an accent fill (outgoing bubble, badges, prominent buttons) use whichever of `bg`, `text`,
  white or black contrasts most with `primary`; the same rule for text on `red` fills.
- The soft accent fill (selection, the iPad sidebar's selected row) is `bg` mixed with `primary` at 14 %.
- Increase Contrast (Apple) on a non-house theme: text and accents go to ≥ 7:1 by the same mixing.
- The house theme **TaoS** sets nothing: every token stays exactly as in §2.1.

**Custom colours** (macOS, iOS and Windows; Android does not have them yet, a stated exception to the parity rule). A palette of one's own instead of a theme, kept
on the device only (not synced), one per device (no named sets):

- **Where:** Mac — a **Custom colours** group of the Appearance tab between Mode and Theme. iOS — in Settings →
  Appearance a row **Custom colours — On/Off ›** above **Theme ›**, leading to a page of its own.
- **What:** a switch **Use custom colours** ("Instead of a ready-made theme. Kept on this Mac/iPhone only."). When on:
  **Based on** — the theme and the variants it started from ("Catppuccin · Latte / Mocha"), with **Use another
  theme…**, which opens the theme grid (cards and dark-variant chips) and starts over from the theme picked; **Editing**
  — Light look / Dark look (it starts at the look on screen and follows a change of Mode); a live preview — a small
  chat (header with avatar, name, status and an unread badge, a day pill, an incoming bubble, my bubble, a link, the
  composer and its send button) drawn through this derivation; then the **seven main colours** — Background (`bg`),
  Cards & incoming (`card`), Fills & input field (`surface`), Lines (`border`), Text (`text`), Secondary text
  (`subtext`), Accent (`primary`) — each with the system colour well (the Mac adds an editable `#rrggbb` field), a
  dot when it differs from the base theme, and for text, secondary text and accent a chip with its contrast against
  `bg` ("4.8"; cut, not rounded, to one decimal). Below the threshold above (4.5 / 4.5 / 3) the chip turns amber
  and shows what the app draws instead: "2.1 → 4.6" with a swatch of that colour. Then **Same accent in the other
  look** and **Reset to <base theme>** (the edited look goes back to the base's colours), and the footnote "The rest —
  text on the accent, the soft accent, Increase Contrast and the signal colours (from the base theme) — follows the
  same rules as the themes." The hues (`red` … `cyan`) are not editable: they are the base theme's variants'.
- **Rules:** turning it on the first time copies the current theme's light variant and chosen dark variant (the
  house theme: §2.1's page, bubble, badge fill, hairline, text, secondary text and accent fill, with Apple's system
  hues); later it brings the saved palette back. While on, the custom palette is the light and dark variant of
  everything — every token, the focus editor (§4.10.1), the iOS settings rows — through this same derivation; Mode
  still decides which look is shown. The theme grid stays below, dimmed, under "Custom colours are on. Choosing a
  theme turns them off; your colours stay saved and come back with the switch." Choosing a theme (or a dark-variant
  chip) turns custom colours off. Everything applies at once.

The app icon, the ensō and the serif headlines (§2.9) stay the same in every theme; §2.9's "forest green is the one
accent" and "paper tone" hold for the house theme only.

**Apple implementation.** Both app targets bundle `docs/themes.json` itself as a resource (a file reference to
`../../docs/themes.json` in the TaoS and TaoSiOS Resources phases), so there is no generated table: edit the JSON and
rebuild. `TaoTheme.swift` (shared) loads it (`TaoThemeCatalog`), derives the tokens (`TaoThemeDerivation`, the same
arithmetic in every client) and holds the choice in `TaoThemeStore` (an `@Observable`; `UserDefaults` keys
`taos.appearance.mode`, `taos.appearance.theme`, `taos.appearance.darkVariants`, and `taos.appearance.custom` — the
custom colours as JSON: `{"on":true,"base":"catppuccin","baseDark":"mocha","light":{"bg":"#eff1f5",…},"dark":{…}}`;
`TaoCustomColours`, the UI in `TaoCustomColoursUI.swift`). `TaoUIColor`'s tokens are computed
properties that read the store, so a view that used one re-renders when the theme changes; the house theme returns
the §2.1 values and system colours unchanged. Tokens §2.10 adds: `onAccent` (text on the accent; white in the house
theme), `accent` (the asset's `AccentColor` in the house theme), `softAccentFill`, `destructive` / `onDestructive` /
`success` / `warning` (system red / white / green / orange in the house theme), and `pageBackground` / `cardBackground`,
which are nil in the house theme (the system surface stays). The mode is `NSApp.appearance` on the Mac and the scenes'
`traitOverrides.userInterfaceStyle` on iOS (`TaoAppearanceApplier`); a `-TaoSDemoAppearance` launch keeps its pinned
look. Settings: the Mac's **Appearance** tab (between General and Audio: Mode, then Custom colours, then the theme
grid, then the focus editor's font, size and scheme, §4.10.1); iOS's
**Appearance** section under the profile (Mode inline, **Custom colours** → its page, `settings:customColours`,
**Theme** → the grid page, `settings:appearance`). Hermetic
launches (tests, demo, self-test) never read or write the stored choice; screenshots pass it as launch arguments
(`-taos.appearance.theme catppuccin -taos.appearance.darkVariants '{catppuccin = macchiato;}'`; custom colours as a
quoted plist string, since bare JSON is not a plist value: `-taos.appearance.custom '"{\"on\":true,…}"'`).
`-TaoSDemoStage customColours` scrolls to their rows (Mac Settings and the iOS page), `customColoursPicker` (Mac)
opens Use another theme….

---

## 3. Information architecture & navigation

### 3.1 The skeleton

```
iPhone (UIDevice idiom .phone) — TabView(selection: model.tab binding)   (automatic style; NEVER .sidebarAdaptable)
├─ Tab "Chats"   bubble.left.and.bubble.right   .badge(totalUnreadCount)
│    TaoIOSChatsSplitView = NavigationSplitView (collapses to a stack)
│      ├─ sidebar: CHATS list = List(selection: model.selectedChatID binding) (.searchable)
│      │           toolbar: [● lamp]  "Chats"  [✎ New Chat]
│      └─ detail:  NavigationStack(path: model.chatPath binding)
│                    CHAT (header · top stack · timeline · composer)   ← tab bar hidden while a chat is pushed
│                      ├─ push  CONTACT INFO → push SHARED ITEMS (See All)
│                      ├─ .inspector → THREAD (presents as a sheet in compact width)
│                      ├─ fullScreenCover  WALKIE-TALKIE · MEDIA VIEWER · CAMERA
│                      └─ quickLookPreview FILE / VIDEO
├─ Tab "Contacts"  person.2     NavigationStack(path: model.contactsPath binding): CONTACTS DIRECTORY (.searchable)
│                                 → push CONTACT INFO → push SHARED ITEMS
└─ Tab "Settings"  gearshape    NavigationStack(path: model.settingsPath binding): SETTINGS → Edit Profile · My Baukode · Account · Advanced …

iPad (idiom .pad) — TaoIOSChatsSplitView without a TabView (.balanced)
├─ sidebar: CHATS list; toolbar [✎ New Chat] [person.badge.plus Add Contact] [square.grid.2x2 Mini Apps]; bottom ME BAR [avatar·name / ● status] [⚙]
└─ detail: CHAT; trailing .inspector = CONTACT INFO (inside its own NavigationStack for See All) | THREAD (one mode at a time)
   sheets/popovers: New Chat (popover from ✎) · Add Contact · My Baukode · Settings (sheet, .presentationSizing(.form))

macOS — WindowGroup(id: "main") → TaoChatsSplitView (same shape as iPad; the inspector's pages drawn in place, no NavigationStack)
        · Window("Thread", id: "tao-thread-window") · Settings scene
```

- **Why the iPhone gets four tabs and iPad/Mac do not.** The phone destinations are **Chats · Saved · Apps · Settings**; Contacts remain one tap away through New Chat / Quick Actions. This gives daily shortcuts their own labelled doors without wrapping the iPad split view in a second sidebar. iPad and Mac keep platform-native sidebar/toolbar navigation; Contacts open from New Chat and profile/quick actions. The same actions remain available on each device, with only the navigation idiom changing.
- The root chooses the iPhone or iPad layout **once per device** from `UIDevice.current.userInterfaceIdiom`, never from size class, so Slide Over and Stage Manager resizes never swap the root view and never lose state. iPhone Plus/Max in landscape shows the split view's two columns inside the Chats tab.
- **Tab bar behaviour (iPhone).** `.toolbar(.hidden, for: .tabBar)` on the chat detail **only when the split view is collapsed** (`horizontalSizeClass == .compact`), so the composer gets the full bottom edge, as in Telegram and WhatsApp. iOS 26 `.tabBarMinimizeBehavior(.never)` (inside `if #available(iOS 26, *)`) keeps the labels readable. On iOS 18 the tab bar never minimizes anyway.
- **Onboarding** replaces the whole root while `model.screen != .roster` (I-APP-02; §4.1).

### 3.2 Where every screen lives

| Screen | iPhone | iPad | macOS | Entry points |
|---|---|---|---|---|
| Onboarding (Welcome → Move Account → Profile → People) | root swap (`screen`) | same, 520 pt column | — (the identity is still created silently, M-APP-03 kept; the empty state offers Edit Profile…, §4.7.7) | first launch / no account |
| Chats list | Chats tab root | sidebar | sidebar | launch |
| Search (contacts and chats — no message search, G-22 scope) | `.searchable` on Chats and New Chat directory | sidebar search | sidebar search (`placement: .sidebar`) | pull down / tap; ⌘K (Mac, kept) |
| Chat | push / Saved tab | detail column | detail column | row tap/click; notification; search result; directory; Contacts via Quick Actions |
| Contact Info | push (from header or directory ⓘ) | inspector | inspector | header tap; ⓘ; row menu "Contact Info"; directory ⓘ; Mac Chat menu "Contact Info" |
| Shared items (See All media / files / voice) | push from Contact Info | push inside the inspector's NavigationStack | drawn in place in the inspector, under its header with Back (§4.15) | Contact Info "See All" |
| Thread | inspector → sheet (large detent) | inspector column | inspector column + pop-out `Window("Thread")` | double-tap bubble (iOS, kept); swipe left on bubble (iOS); double-click (Mac, kept); hover bar; menu "Reply in Thread"; "N Replies" link; pinned reply; the header's Threads list (§4.7.2) |
| Contacts directory (People · Bots + Add Contact, My Baukode, Scan Baukode) | New Chat / Quick Actions sheet | ✎ popover (sheet when compact) | ✎ sheet 440 × 560 | ✎; Quick Actions; ⇧⌘N (Mac); empty states |
| Add Contact | sheet | sheet `.form` | sheet 520 wide (bound to `isAddingContact`) | directory row; Settings; Chats empty state; Mac File menu / sidebar toolbar |
| Baukode scanner (camera) | full-screen cover from the topmost presenter (§3.7) | same | — (no camera on Mac, kept) | Add Contact › Scan; onboarding; Settings › Use an Existing Account |
| My Baukode (Share My Contact) | Quick Actions / Settings; sheet from empty states | sheet `.form` | sheet 520 wide (bound to `isSharingContact`) | directory row; Settings; me-bar `square.on.circle`; File menu |
| Settings | Settings tab | sheet from the me-bar | `Settings` scene (4 tabs) | tab; me-bar ⚙ / avatar; ⌘, (Mac) |
| Edit Profile | push in Settings | same | Settings › General | Settings profile row; onboarding ③; me-bar avatar (iPad and Mac: opens Settings at the profile) |
| Server Info | Settings › Advanced | same | Settings › Advanced | Settings |
| Connection & Activity (current status, sync phase, push status, activity log) | Settings › Advanced | same | Settings › Advanced | lamp tap (iOS); me-bar status tap (iPad); footer click (Mac) |
| Storage (Clear Local History) | Settings › Advanced | same | Settings › Advanced | Settings |
| Account (IDs, fingerprint, transfer, use existing) | Settings › Account | same | Settings › Account | Settings; onboarding ② |
| Walkie-Talkie | full-screen cover | same | — (iOS only, kept) | header **Talk**; Contact Info "Talk"; row menu "Talk" |
| Media viewer | full-screen cover (zoom transition) | same | Quick Look panel | tap image |
| File / video preview | Quick Look | Quick Look | Quick Look | tap file chip |
| Detached thread | — | — | `Window("Thread")` | inspector ⧉; menu "Open Thread in New Window"; Window › Thread |

### 3.3 iPhone flow

```
[Chats tab]──tap row──▶[Chat]──tap header──▶[Contact Info]──Talk──▶(Walkie)
  │  ● lamp ─tap─▶ Settings tab › Advanced › Connection & Activity
  │  ✎ ─────────▶ (New Chat sheet = directory) ─tap contact─▶ [Chat]
  │                  [Chat]──double-tap / swipe ← on bubble / "N Replies" / menu──▶ (Thread sheet)
  │                  [Chat]──Talk──▶ (Walkie-Talkie, full screen)
  │                  [Chat]──tap image──▶ (Media viewer) · tap file ▶ (Quick Look)
[Quick Actions]──Contacts──▶ (directory) ─tap contact─▶ [Chat]   ·   ⓘ ─▶ [Contact Info]
  │  Add Contact ─▶ (sheet) ─Scan─▶ (scanner cover over the sheet) · My Baukode ─▶ (sheet)
[Settings tab]──▶ Edit Profile · My Baukode · Add Contact · Audio · Notifications
                · Account ▶ Transfer / Use an Existing Account · Advanced ▶ Server Info / Connection & Activity / Storage
```

### 3.4 iPad specifics

- `NavigationSplitView` with `.navigationSplitViewStyle(.balanced)`. In portrait the sidebar overlays (automatic); in landscape it is shown side by side. Detail with no selection: `ContentUnavailableView { Label { Text("No Chat Selected") } icon: { TaoIOSEnsoMark(size: 64) } } description: { Text("Choose a conversation, or start a new one.") } actions: { New Chat; Add Contact }`.
- The **me-bar** is the sidebar's `.safeAreaInset(edge: .bottom)`, plain content on the sidebar background: avatar 28 + name (`.subheadline.semibold`) over a status line (`TaoIOSConnectionDot` + "Connected" / "Updating…" / "Offline", the §4.21 words), with a trailing `gearshape` button (help/a11y "Settings"). Tapping the avatar or name opens Settings at the profile (`settingsPath = [.profile]`). Tapping the status line opens Settings › Advanced › Connection & Activity.
- The inspector shows Contact Info (wrapped in its own `NavigationStack` so See All pushes inside the column) or Thread (one mode; §4.11). In compact width (Slide Over, narrow Split View) the split view collapses to a stack and the inspector becomes a sheet automatically. Selection survives because it is model state.
- **Multiple windows (I-APP-05).** Navigation is model-owned, so every iPad window mirrors the same selected chat and paths, exactly as every Mac main window mirrors `selectedContactID` (M-APP-02). **Changed:** today each iPad window keeps its own `NavigationStack` path and can show a different chat; the scope's "model-owned navigation/selected chat on iOS" plus G-30 being out of scope decide this trade-off. Sheets, popovers and covers are per-window view state. Everything else that is global today (thread selection, recording, scanner flags, one polling loop per window) stays as it is: per-window state and one session loop are G-30, out of scope.

### 3.5 macOS scenes & window

- `WindowGroup(id: "main")` → `TaoMainWindow` (split view + inspector). Sheets (New Chat, Add Contact, Share My Contact) hang off the root so they work with no chat selected (M-APP-02 PRESERVE). Minimum 860 × 560 (kept); the default is 1100 × 720. When the window is too narrow for sidebar + chat (≥ 420) + inspector (≥ 300), the sidebar auto-collapses (system behaviour).
- `Window("Thread", id: "tao-thread-window")`: unchanged id (`TaoWindowIdentifiers.thread`), default 460 × 700, min 380 × 520, `restorationBehavior(.disabled)`.
- `Settings { TaoSettingsView(model:) }` with the tabs **General · Appearance · Audio · Account · Advanced** (Appearance: §2.10); each importer lives on its own subview.
- `.commands { TaoCommands(model:) }` adds File › New Chat… (⇧⌘N), Add Contact…, Share My Contact…, and the **Chat** menu (§5.1.1). File › New Window **stays ⌘N** (M-KB-09 / M-APP-07).
- `taos://` links keep today's window behaviour (`.onOpenURL` on the main `WindowGroup`, no `handlesExternalEvents`; a link may open another main window, which is part of G-30 and out of scope).
- Dock badge = total unread (G-09).
- **Sidebar** toolbar: `square.and.pencil` **New Chat** (help "New chat"), `person.badge.plus` **Add Contact** (help "Add bot or contact", kept tooltip) and, whenever the server advertises Mini Apps (`mini-apps`, even with no app yet), `square.grid.2x2` **Mini Apps** (help "Mini Apps"), which opens the launchpad sheet; the ⋯ Quick Actions menu keeps Search Messages and Saved Messages only. There is no menu-bar command for it. The **footer me-bar** has avatar 24 + name over the connection line (M-LIST-06 strings, §4.21). Its trailing buttons are `square.on.circle` **Share My Contact** (help "Share my contact", kept) and a `gearshape` `SettingsLink` (help "Open settings", kept). Clicking the avatar or name opens Settings on the General tab (`@AppStorage("taos.settingsTab") = "general"` + `@Environment(\.openSettings)`), the same room as the iPad me-bar.

### 3.6 Navigation state ownership (G-29, I-APP-05)

**macOS.** `model.selectedContactID` stays the single source of truth; all main windows mirror it, as today (M-APP-02). The new `activeChatContact` (no fallback to `contacts.first`, §7) drives sending, unread suppression, ⌘R, drop and paste. With no selection, the detail shows "No Chat Selected" and no composer exists.

**iOS/iPadOS: navigation state is model-owned (G-29), exactly as the scope requires.**
- The model publishes `tab`, `selectedChatID`, `chatPath`, `contactsPath`, `settingsPath` and `inspector` (§7 G-29). Views bind to them through bindings whose setters call the model's equality-gated setters (`setTab(_:)`, `selectChat(_:)`, `setChatPath(_:)` …), so SwiftUI's own writes (a collapsed split view writing `nil` on back-swipe, a `NavigationStack` popping its path) go through the same code. No `@SceneStorage` and no view-side navigator object exist.
- **One entry point for programmatic navigation:** `model.navigate(to: TaoIOSNavigationTarget)` with `.chats`, `.chat(contactID:messageID:)`, `.thread(contactID:rootID:)`, `.contactInfo(contactID:)` and `.settings(TaoIOSSettingsDestination)`. Per target: `.chats` → Chats tab, `selectChat(nil)`; `.chat` → Chats tab, `selectChat(id)`, `chatPath = []`, scroll target (§3.8); `.thread` → the same plus `openThread(for:)`; `.contactInfo` → iPhone `chatPath = [.contactInfo(id, origin: .chat)]`, iPad `inspector = .info`; `.settings(dest)` → iPhone Settings tab with `settingsPath = [dest]` (root = `[]`), iPad `settingsPath = [dest]` for the Settings sheet. Finally it publishes `navigationEvent = TaoIOSNavigationEvent(id: previous + 1, target:)`. Notification taps, `taos://` bundle imports, search results, Quick Actions, Add Contact success and demo mode all use it.
- **Sheets are view state** (`@State activeSheet: TaoIOSSheet?` at the root: `.newChat`, `.addContact`, `.shareContact`, `.settings` (iPad), `.sendItems`; I-LIST-06 kept and extended). Every window's root observes `navigationEvent` and, on change, dismisses its covers and sets `activeSheet` to `.settings` when the target is `.settings` on iPad (the Settings sheet then shows `settingsPath`), otherwise to `nil` — so a notification tap never lands behind a sheet, and the iPad lamp/me-bar status opens Settings › Connection & Activity through the same call.
- **Chat lifecycle.** `selectedChatID` is the chat shown in the detail. `selectChat(_:)` is where leaving a chat happens: it clears the previous chat's unread band (G-07), discards a main-chat recording in progress for the previous chat (toast "Recording discarded", §4.7.6) and flushes the previous chat's draft to disk (G-05). `enterChat` / `leaveChat` keep today's meaning (the on-screen chat for unread suppression; `onAppear` re-marks read after full-screen covers, I-MSG-01) and do **not** clear bands or recordings, because they also fire around the camera, walkie, media viewer and scanner covers.
- Tapping a contact in the Quick Actions / New Chat directory calls `navigate(to: .chat(contactID:messageID: nil))`.

### 3.7 Presentation host — scanner and pickers from the topmost view (fixes UX-59)

Today the Add Contact and Account sheets dismiss themselves and the root presents the scanner or picker in the same tick. That races, and it drops the user out of the sheet they came from. New rule, **view-local, no model change and no window bookkeeping**:

- A single modifier `.taoQRPresenters(isTopmost:)` attaches the three model-driven presenters, each on its **own** zero-size background subview (stacked presenters on one view break, as noted in M-SET-01):
  - `.fullScreenCover(isPresented: model.isScanningQRCode && isTopmost)` → `TaoIOSQRScannerView` (§4.5.2)
  - `.photosPicker(isPresented: model.isChoosingQRPhoto && isTopmost, selection: $model.selectedQRPhotoItem, matching: .images)`
  - `.fileImporter(isPresented: model.isChoosingQRFile && isTopmost, allowedContentTypes: [.image])`
- It is applied to the root with `isTopmost: activeSheet == nil`, and to the content of every sheet that can start a scan or pick (Add Contact, Settings on iPad, the onboarding pages are the root) with `isTopmost: true` — a sheet's content only exists while it is presented and it opens no further sheet. So **exactly one attachment point per window is active**: the sheet when one is up, otherwise the root. The model flags stay the single source of truth, and each binding's setter writes `false` to its flag. Callers inside sheets **no longer dismiss the sheet first**; they just call `scanContactBundleQR()` and the like. When the scanner closes, the user is back in the sheet.
- With several iPad windows open, every window's topmost host binds to the same flags, so the scanner can appear in each window — today's behaviour for `isScanningQRCode` (I-APP-05), unchanged and out of scope (G-30).
- The toast host (§4.21) uses the same `isTopmost` rule, so feedback always appears on the topmost visible surface of each window.
- The composer's own attach pickers (PhotosPicker, Files `fileImporter`, camera cover) stay on the chat view as today. They are driven by view state, not model flags.

### 3.8 Notification & deep-link routing (N-01…N-03, G-28)

| Event | iOS/iPadOS | macOS |
|---|---|---|
| **Tap a notification** (N-01) | `TaoIOSAppDelegate` adopts `UNUserNotificationCenterDelegate` and sets itself as the delegate at launch. `didReceive` reads `sender_account_id` and `message_id` (a transport id) → `model.handleNotificationResponse(senderAccountID:messageTransportID:)`. For a known contact this resolves the transport id to a local message id (`message(transportID:contactID:)`); a thread reply resolves to `.thread(contactID:rootID:)`, anything else to `.chat(contactID:messageID:)` (`messageID` nil when not loaded), and calls `navigate(to:)`. When the message is not loaded, the model runs the same history-around fetch as `jumpToPin` and then sets `scrollTargetMessageID`. For an unknown sender the model keeps a pending route for 10 s and retries whenever `contacts` changes; otherwise it opens Chats and shows the info toast "Message from a new contact is still syncing." | `TaoAppDelegate` adopts the delegate → `model.openChat(accountID:messageTransportID:)` = select + `commitRosterSelection` + the same resolution and scroll target. It calls `NSApp.activate()`. **Window:** each main window's root registers `openMainWindow = { openWindow(id: "main") }` with the app delegate on appear (from its `@Environment(\.openWindow)`; the Thread window root and the Settings root register too; last one wins) and registers its `NSWindow` through `TaoHostWindowReader` (§5.1.3). If no registered main window is visible, the delegate calls `openMainWindow?()`; the new window reads the already-set selection. If the call is inert (no scene has appeared since launch, or the action no longer opens a window — the on-device acceptance test "close every window, tap a notification" decides), the selection stays set and appears in the next main window the user opens (Dock click); the notification tap then only activates the app. |
| **Scroll handoff** | the chat view scrolls to `scrollTargetMessageID` in two places: in its `.task(id: contactID)` when the target already belongs to this chat at first appearance (a target set before the view existed), and in `.onChange(of: model.scrollTargetMessageID)` for later targets. The view that scrolls clears the target on the next runloop (kept re-jump semantics); with several windows showing the chat, all of them receive the same update before the clear | same |
| **Cold launch from a tap** | the delegate buffers the last response until `appDelegate.model` is assigned (`onAppear`/`onOpenURL`), then replays it | same buffering |
| **Foreground banner** (N-02) | `willPresent` → `model.presentationOptions(forSender:)`: `[]` when the sender == `activeChatContactID` and the app is active; otherwise `[.banner, .list, .sound]` | `[]` when the sender == `activeChatContact?.id`, `NSApp.isActive` and a registered main window is key; else `[.banner, .list, .sound]` |
| **Muted chat** (docs/client.md "Muted chats") | the extension delivers empty content; `willPresent` → `[]` for a `message` of the chat | `willPresent` → `[]` |
| **Reply, Mark as Read** (docs/client.md "Reply and Mark as Read in a notification") | `didReceive` hands `taos.reply` / `taos.read` to `TaoNotificationActionRouter`, which the app sets in its `init`; the app does not come forward. With the app lock due the reply becomes the draft with the notification `unlock_to_reply`, and Mark as Read puts the notification back (`willPresent` → `[.list]`) | the same, without a lock; shown only on a push with `aps.category` |
| **Read → clear delivered** (N-03) | `markChatRead(id)` removes delivered notifications whose `threadIdentifier == "taos-\(id)"` | same |
| **Badge** (N-03, G-09) | `UNUserNotificationCenter.current().setBadgeCount(totalUnreadCount)` whenever the total changes (equality-gated) | `NSApp.dockTile.badgeLabel = total > 0 ? total.formatted() : nil` |
| **`taos://` links** (I-NOTIF-03, M-NOTIF-03) | semantics unchanged (transfer imports immediately, bundle, key-export, unsupported); new: `taos://invite?server=…&code=…` opens onboarding ①a (iOS) or the Join by Invitation sheet (Mac) filled in (§4.1, §4.2). The result is a toast instead of a hidden status. A successful bundle import outside onboarding **no longer resets onboarding** (§7.3) and calls `navigate(to: .chat(first imported))`. A deep link still requires an identity (message kept). | unchanged (including window behaviour); toast; the first imported contact is selected (as today) |

---

## 4. Screen-by-screen specification

Conventions: wireframes are schematic, not to scale. "(26)" means iOS 26 / macOS 26 behaviour and "(18)" means the iOS 18 fallback. Every screen lists **empty / loading / offline / error** states where they apply. All user-visible strings go through String Catalogs (§6.2). Strings quoted from the inventory are kept verbatim unless marked **Changed**. Pseudo-code for `ContentUnavailableView` always passes `description:` as `Text(…)` (the initializer takes `Text?`) or uses the `{ Label } description: { Text } actions: { … }` closure form. `Tao[IOS]X` names one component per target (§10.8).

### 4.1 iOS onboarding (I-ONB-01…03)

Onboarding is driven by the existing model `screen` (`.keys` / `.bundle` / `.roster`) and **adds no model states or persisted onboarding steps**. Pages ①–③ are a view-local `@State var page: TaoIOSOnboardingPage` (`.welcome`, `.moveAccount`, `.invite`, `.profile`) used while `screen == .keys`; page ④ is `screen == .bundle`. Rules: the initial value is `account == nil ? .welcome : .profile`, or `.invite` while the broker refuses the account or a `taos://invite` link waits (①a below); `.onChange(of: model.account?.accountID)` sets `.profile` whenever an account appears or changes (created on ①, imported on ②, or imported from Settings with zero contacts, §4.18); ③'s **Use a different account…** sets `.moveAccount` even though an account exists; ②'s **Back** returns to `.profile` when an account exists, else to `.welcome`. **Create New Account** exists only on ①, which only shows while `account == nil`.

```
 ① Welcome                        ② Move Your Account              ③ Your Profile                   ④ Add Your People
┌──────────────────────────────┐ ┌──────────────────────────────┐ ┌──────────────────────────────┐ ┌──────────────────────────────┐
│            ○ ○ ○             │ │ ‹ Back         ● ○ ○          │ │           ○ ● ○              │ │           ○ ○ ●              │
│                              │ │  (iphone.and.arrow.forward)  │ │        ( avatar 96 )         │ │   (person.2.badge.plus 56)   │
│         ( ensō 120 )         │ │  Move Your Account           │ │    Add Photo · Remove        │ │   Add Your People            │
│        TaoS           │ │  On your other device open   │ │                              │ │   Scan the Baukode a family  │
│  (New York .largeTitle)      │ │  Settings › Account ›        │ │  Name [ Anna              ]  │ │   member shows in TaoS│
│ Quiet, private conversations │ │  Transfer to Another Device  │ │  Your name and photo are     │ │   or paste their link.       │
│ with your family and bots.   │ │  and scan its code.          │ │  shown to people you talk to.│ │ [ viewfinder  Scan  ] │
│                              │ │  status footnote             │ │  status footnote             │ │ [ Photos ]      [ Files ]    │
│ ┌──────────────────────────┐ │ │ ┌──────────────────────────┐ │ │ ┌──────────────────────────┐ │ │ [ link or code    ][Paste]   │
│ │  Create New Account      │ │ │ │  Scan Transfer Code      │ │ │ │        Continue          │ │ │ [↓ Download Contacts]        │
│ └──────────────────────────┘ │ │ └──────────────────────────┘ │ │ └──────────────────────────┘ │ │   ✓ 5 contacts ready         │
│     I Have an Account        │ │ Choose from Photos · Files   │ │  Use a different account…    │ │ ┌──────────────────────────┐ │
└──────────────────────────────┘ └──────────────────────────────┘ └──────────────────────────────┘ │ │  Start Messaging         │ │
                                                                                                    │ └──────────────────────────┘ │
                                                                                                    └──────────────────────────────┘
```

- **Layout (I-ONB-01 changed to Apple-style pages).** `ScrollView` column on `chatBackground`, content max width 520 centred (the iPad caps header 520 / card 560 / hero 380 / actions 420 collapse into one 520 column). The bottom buttons sit in `.safeAreaInset(edge: .bottom)`: primary `.taoProminentButtonStyle()` + `.controlSize(.large)` full width, secondary `.borderless`. Three page dots at the top (Account · Profile · People, `accentFill` / `tertiary`), a11y "Step 2 of 3". The old "Setup / Step N / N of 2" chrome is replaced by the dots. **Changed**, because the two stacked large titles were a UX issue (UX-57).
- **① Welcome** (amended by §4.22.1: the primary is **I Have an Invitation** → ①a, the secondary **Transfer from Another Device** → ②, and Create New Account is gone; what follows is the earlier design). Primary **Create New Account** first asks the broker (`serverRegistersByInvite()`, `GET /v1/server-info`; the button shows a spinner meanwhile): on a broker open to anyone it → `generateNewKeys()` → the view shows ③ (account now exists); on one that registers only by invitation it → ①a. A broker that cannot be asked counts as open. Secondary **I Have an Account** → ②. After a reinstall with a Keychain identity, onboarding is skipped by the model (I-APP-06 kept).
- **①a Invitation** ([docs/client.md](client.md#registration-by-invitation) "Registration by invitation"). Glyph `envelope.open`, headline **Invitation**, body "<host> creates accounts by invitation. Enter the code from your invitation, or paste the invitation link.", a field "Invitation code or link" (no autocap/autocorrect, ASCII keyboard, submit = Continue) with a trailing `PasteButton`, and the line "Server: <host>". A pasted link (`taos://invite?…` or `<server>/invite/<code>`) leaves only its code in the field and makes its server the one shown. **Continue** (disabled while the field is empty, spinner while checking) → `acceptInvite(code:linkServer:)`: `GET /v1/invites/{code}`, then the server and `pendingInviteCode` are set and — without an account — `generateNewKeys()` makes one, which shows ③. The footnote shows why not ("This invitation doesn't work: …", "Too many invitation checks right now. …", "Couldn't check the invitation with <host>: …"), else the standing refusal's message. **Back** → ③ with an account, else ①. A refusal of `POST /v1/accounts` (`invite_required` / `invite_invalid`) at ③'s Continue or in any sync sets the model's `inviteRefusal`, puts the model back to `screen == .keys` and shows ①a; a good code then returns to ③ and runs its Continue again with the name still typed there. A `taos://invite` link opened while no account (or a refused one, or one still in onboarding without a conversation — a message or a group; the inviter the broker made a contact is none, docs/client.md "The inviter is already a contact") is here fills ①a; otherwise it is the error toast "This iPhone already has an account. An invitation is for creating a new one." Its dot is the first (Account).
- **② Move Your Account.** Primary **Scan Transfer Code** → `scanAccountTransferQR()`. The scanner presents from the root presenter (§3.7). Secondary **Choose from Photos** (`chooseAccountTransferQRPhoto()`) and **Files** (`chooseAccountTransferQRFile()`). The status footnote shows the model `status` verbatim (e.g. "This code contains a contact bundle. Continue to the bundle step first.") with an error haptic for wrong types. **Back** per the rule above. When an account already exists (arrived from ③) an extra footnote reads "The imported account is added next to the one created on this iPhone."; a Baukode for another account then asks **Replace this account?** (§4.18). After a transfer import *with* contacts (people: not Saved Messages, not We) the model goes straight to the roster (kept, status "Key imported. Roster ready."), and a transferred account still in onboarding is finished by the first roster pull that brings people. An account made on ①a never is: its first roster holds the inviter (docs/client.md "The inviter is already a contact"), and it still walks ③ and ④. *Without* contacts it stays in `.keys` with an account → ③, with the name pre-filled from `fetchOwnServerDisplayName()` (§7, G-14) and the status "Key imported. Continue to choose a bundle." as the footnote (kept string).
- **③ Your Profile (G-14).** Avatar 96 with **Add Photo or Video** (`PhotosPicker`, images and videos; photo types png/jpeg/gif/webp/heic/heif, ≤ 4 MB, validated as on the Mac; a video becomes a [video avatar](protocol.md#video-avatars) — a silent 480 × 480 loop of up to 10 s plus its first frame as the still — made with a spinner over the avatar and played in it) and **Remove Photo**. **Name** field (`.textContentType(.givenName)`, words autocapitalised, submit = Continue). **Continue** (= the old "Next", I-ONB-02) is disabled while the trimmed name is empty; it calls `updateProfile(name:avatar:)` and then `continueToBundleStep()` — or shows ①a instead when the broker refused the account (an invitation is needed). The footnote shows `status` (e.g. "New identity ready. Continue to choose a bundle.", or the guard message "Scan a transfer code or create a new identity first."). The secondary link **Use a different account…** opens ② (no confirmation — replacing the new account there is today's silent behaviour; UX-61 is deferred with N-05).
- **④ Add Your People (I-ONB-03, Changed: headline and button titles).** **Scan Baukode** (`scanContactBundleQR()`), **Photos** / **Files** (`chooseContactBundleQRPhoto/File()`), a field "Link or code" (`bundleDraft`; `.keyboardType(.URL)`, no autocap/autocorrect, submit = Download) with a trailing `PasteButton(payloadType: String.self)` — the field is always visible instead of inside the collapsed "Manual Bundle Code" `DisclosureGroup` — and **Download Contacts** (`arrow.down.circle.fill`, disabled unless `canAddBundle`, spinner while loading). Result line with the kept strings "No bundle selected yet." / "5 contacts ready." (✓ glyph when > 0) plus the status footnote ("Imported 1 contact. Open Messenger when ready." / "Imported N contacts. Open Messenger when ready.", kept). The primary button reads **Start Messaging** (was "Enter Messenger"), or **Skip for Now** with zero contacts; it stays enabled either way, as Enter Messenger does today, and calls `finishOnboarding()`. There is no Back to ① (kept); identity changes live in Settings.
- **States.** Importing: the primary button shows a `ProgressView` and is disabled. Camera denied: see §4.5.2. Network failure: the footnote shows the kept "Could not add bundle: …" in `draftLabel` red; **Download Contacts** stays enabled to retry.

### 4.2 macOS first launch (no new UI, no model flag)

**Amended (2026-11, §4.22.1):** without an account the Mac shows the first run (I Have an Invitation / Transfer from Another Device) and makes no identity silently; M-APP-03 is retired. The paragraph below is the earlier design. The model still creates an identity silently on first launch (M-APP-03 kept) with its default name. A welcome sheet would need a new "identity created this launch" model flag that is not in the in-scope list, so it is deferred (§9). Instead the first screen the user sees — the No Chat Selected / No chats yet state (§4.7.7) — offers **Add Contact**, **Share My Contact…** and **Edit Profile…** (opens Settings › General, where the name and photo live). That is pure view work and makes the default name visible and fixable on day one.

**Join by Invitation (macOS).** On a broker that registers only by invitation ([docs/client.md](client.md#registration-by-invitation)) the silent identity's first registration is refused (`403 invite_required`, or `invite_invalid` for a code that went bad). The first refusal for the account opens the **Join by Invitation** sheet (`TaoInviteSheet`, 440 pt, on the window root like the other sheets): the headline, "<host> creates accounts by invitation. Enter the code from your invitation, or paste the invitation link.", a field "Invitation code or link" (a pasted link leaves only its code and makes its server the one shown), the line "Server: <host>", the reason in red (the lookup's answer, or the standing `invite_invalid`), and **Cancel** / **Join** (default; a small spinner while checking). Join → `acceptInvite(code:linkServer:)`: `GET /v1/invites/{code}`, then the server and `pendingInviteCode` are set, the sheet closes and the startup sync runs again, registering with the code. A sync that fails again with the same refusal does not reopen a sheet the person closed; while the refusal stands, No Chat Selected shows **Enter Invitation…** (bordered prominent, above its other actions), which reopens it. A `taos://invite` link opens the sheet filled in — on a Mac without an account (§4.18.1) it first creates one — unless an account with conversations (a message in some chat or a group; contacts alone, such as the inviter, are none) lives here, which gets the error toast "This Mac already has an account. An invitation is for creating a new one."

**Android** (docs/client.md) has no separate page: Your Profile, which creates the account and holds the **Server** line, asks that server `GET /v1/server-info` a moment after it stops changing and, for an invitation broker, shows an **Invitation code** field under it (supporting text "<host> creates accounts by invitation. …"; a pasted link fills the server and the code). Continue then checks the code with `GET /v1/invites/{code}` and creates the account with it; a refusal of the registration shows the field and its message. A `taos://invite` link opened before any account fills the server and the code and opens Your Profile; with an account it says "This phone already has an account. An invitation is for creating a new one."


### 4.3 Chats list (G-01, G-02, G-04, G-05, G-08, G-10, G-22, G-34)

#### 4.3.1 iPhone (Chats tab) / iPad (sidebar)

```
┌──────────────────────────────────────────┐
│ ●                                    ✎   │  lamp (8 pt dot, 44 pt hit) · New Chat
│ Chats                                    │  .largeTitle — "Updating…" + spinner / "Offline" when not ready
│ 🔍 Search                                │  .searchable, navigationBarDrawer(.automatic)
├──────────────────────────────────────────┤
│ (▣●) Weather  [Bot]       📌  14:05      │  pinned first (pin.fill 11 pt tertiary); bot = squircle + dot
│      ☀️ 21° · rain after 18:00      (2)  │  unread badge (accentFill capsule)
├──────────────────────────────────────────┤
│ (M)  Mom                  📌 Yesterday   │
│      ✓✓ You: See you at 7 — the tickets  │  2-line preview; "You: " + tick for outgoing
│      are in my bag                       │
├──────────────────────────────────────────┤
│ (▣)  Assistant [Bot]            14:02    │
│      typing •••                          │  accentText + animated dots (G-10)
├──────────────────────────────────────────┤
│ (D)  Dad                        12:40    │
│      Can someone pick up Masha at 5? (3) │
├──────────────────────────────────────────┤
│ (G)  Grandma Lena                 Mon    │
│      Draft: Happy birthday, Grandma! 🎂  │  "Draft:" draftLabel red (G-05)
├──────────────────────────────────────────┤
│ (▣)  Translator [Bot]                    │  no messages → after active chats
│      Bot · tap to start                  │
│ (U)  Uncle Pete                          │
│      Say hello 👋                        │
├──────────────────────────────────────────┤
│  💬 Chats   ▣ Saved   ⊞ Apps   ⚙ Settings │  tab bar (iPhone only)
└──────────────────────────────────────────┘
```

- **Container.** `List(selection: selectedChatBinding)` — a binding over `model.selectedChatID` whose setter calls `model.selectChat(_:)` (§3.6) — with `.listStyle(.plain)` (iPad: the sidebar list style) over `model.chatListContacts` (§7 G-01). This replaces ScrollView+LazyVStack and gains swipe actions, pressed highlight and iPad selection.
- **Order (G-01/G-34).** (1) chat-pinned contacts, **most recently pinned first** (`pinnedChatIDs` is stored newest-first, §7 G-04); (2) contacts with messages, by the causal last message's timestamp, newest first; (3) contacts **without** messages, by `displayName` (`localizedStandardCompare`). Every contact appears. The Contacts directory (§4.4) groups them by kind for browsing and adding.
- **Reorder rules (mis-tap protection), using only signals SwiftUI exposes.** The list renders a view-side `displayedOrder` copied from `model.chatListContacts.map(\.id)`. Updates are coalesced to at most one per second and are applied only while `onScrollPhaseChange` reports `.idle`; a pending order waits until the phase returns to `.idle`. SwiftUI reports neither a revealed swipe action nor an open context menu, so those are **not** detected; instead every row action (swipe buttons, menu items, the context-menu preview) captures the **contact id**, never an index, so a row that moves while its swipe buttons are revealed still acts on the right contact. With VoiceOver running (`accessibilityVoiceOverEnabled`), reorders are applied **without animation**. Selection is by id, so an iPad selection never jumps to another chat.
- **Row anatomy (`TaoIOSChatRow`).** Leading `TaoUIAvatar` 52 (squircle and presence dot for bots). VStack:
  - Line 1: name `.semibold` (1 line, tail truncation) · `TaoIOSKindBadge` (bots) · Spacer · `pin.fill` (pinned chats, 11 pt `tertiary`) · time `TaoUIDate.rowTimestamp` (G-02; `accentText` when unread > 0). On iPhone the system disclosure chevron of collapsed split-view rows stays; no custom chevron is drawn, so I-LIST-02's "badge or chevron" becomes "badge and system chevron".
  - Lines 2–3: preview (2 lines, `.secondary`, **primary** when unread) · Spacer · `TaoIOSUnreadBadge` (`99+` cap).
- **Preview priority** (first match wins):
  1. **typing** (`isTyping(contact)`, G-10) → "typing" + `Tao[IOS]TypingIndicator` in `accentText`.
  2. **draft** (`draft(for:)` non-empty and the chat not currently selected, G-05) → "Draft: " in `draftLabel` + draft text.
  3. **last message** (causal, includes thread replies — kept semantics): outgoing gets the `Tao[IOS]DeliveryGlyph` (clock / ✓ / ✓✓, 13 pt, `.secondary`) plus the "You: " prefix. Text wins when present; otherwise attachments read "Photo", "Voice message 0:07", "File · Tickets.pdf", "Video", with any caption after " · " (e.g. "Photo · Beach day"). An empty streaming reply reads "typing…". A message with no visible text and no attachment (for example a buttons-only bot message, or an empty non-streaming message) reads **"Message"** (the kept I-LIST-02 fallback, now on both platforms). Button markup is stripped (parsed text). **Changed** on the Mac from "Image:/Audio:/File:" and from the account-id fallback for an empty stream to the iOS wording, unified.
  4. **no messages** → people "Say hello 👋", bots "Bot · tap to start" (`.secondary`). **Changed** (M-LIST-04, I-LIST-02): this replaces today's short-account-id fallback; the id is one tap away in Contact Info (copy row) and is the subtitle of every row in the Contacts directory (§4.4).
- **Unread.** `unreadCount(for:) > 0` → bold-weight preview, `accentText` time, badge. Mark as Unread (G-08) shows the badge with `max(1, n)`. Both follow the account's other devices on brokers with `read-state` (docs/client.md "Unread across devices"): a chat read or marked unread elsewhere is read or unread here after the next inbox poll.
- **Muted chats** (docs/client.md "Muted chats"; only when the broker lists `chat-mute`). The crossed bell
  `bell.slash.fill` (Android `NotificationsOff`, Windows Segoe Fluent `E7ED`), 11 pt, secondary, after the name and its badges;
  the unread badge is grey with white digits instead of `accentFill`. VoiceOver says `muted_label` after the name. The same bell
  stands after the title in the chat's header (the iPhone's, a group's too); a Mac window title is plain text, so there it is a
  toolbar item beside the avatar. When the mute ends the bell goes by itself.
- **Interactions.**
  - Tap → open chat (iPhone push; iPad detail).
  - **Swipe leading** (full swipe = first action): *Unread / Read* (`message.badge` / `checkmark.message`, tint `accentFill`) → `markChatUnread` / `markChatRead`; *Pin / Unpin* (`pin` / `pin.slash`, orange) → `setChatPinned`.
  - **Swipe trailing:** *Remove* (`trash`, destructive, no full swipe) → the confirmation (§4.14.6).
  - **Long-press** → `contextMenu(menuItems:preview:)`; the preview is a read-only mini chat of the last 8 root bubbles, 320 × 420, which **does not** mark the chat read. Items in §4.14.3.
  - **Pull to refresh** → `pollInbox(reportNoMessages: true)`; the result appears as an info toast: "Up to date" when the status is "No new messages.", or "N new messages" for "Received N messages." (I-LIST-04 kept; the result is now visible).
- **Toolbar (iPhone).** Leading: the **connection lamp** — `TaoIOSConnectionDot` 8 pt inside a 44 × 44 plain button, green / orange / red per §4.21. A11y label "Connected" / "Updating" / "Offline" with the value = the latest status string, so VoiceOver still reads "Connected, <status>" (I-LIST-07). Tap → Settings tab › Advanced › Connection & Activity, whose first row is the current status text. Title: "Chats"; when not ready the inline title reads "Updating…" with a small `ProgressView` (syncing) or "Offline" (no spinner), the §4.21 words. Trailing: `square.and.pencil` **New Chat** → directory sheet (a11y "New Chat").
- **Toolbar (iPad sidebar).** Trailing `square.and.pencil` New Chat (popover), `person.badge.plus` Add Contact and, whenever the server advertises Mini Apps (`mini-apps`, even with no app yet), `square.grid.2x2` **Mini Apps**, which opens the launchpad as a sheet — the iPad has no tab bar, so this is its door to Mini Apps. Bottom **me-bar** (§3.4) carries the lamp and status text.
- **Mini Apps are never an item of the ⋯ Quick Actions menu** (Saved Messages · Add Contact · My Baukode · Search Messages). On iPhone the **Apps** tab is their door: it is always in the tab bar (so the bar never reflows) and shows the launchpad when the server advertises Mini Apps, else "No Mini Apps".
- **Search (G-22 — contacts and chats; there is no message search).** `.searchable(text:, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")`, explicit placement on both iOS 18 and 26 so the field never moves into the bottom bar next to the tab bar. While searching, the list shows only the matching rows (same row anatomy and order), matched case- and diacritic-insensitively on display name, account id or the row's preview text (the macOS M-LIST-01 semantics, now on iOS). Tapping a row opens its chat. Return (`onSubmit(of: .search)`) opens the first match and clears the search (M-LIST-01 semantics). Empty → `ContentUnavailableView.search(text:)`. The search text is view state (`@State`), cleared when a chat is opened.
- **Contact requests** (docs/client.md "Contact Requests"). While `model.contactRequests` is non-empty and no search is active, the list starts with a section headed **"Requests"**, above the pinned chats. One row per request (`TaoIOSContactRequestRow`): `TaoUIAvatar` 52 · name `.semibold` (the account's profile name, else "Contact <short id>") over **"Wants to add you"** (`.secondary`) · trailing **Decline** (`.bordered`) and **Accept** (`.borderedProminent`, `accentFill`), `.controlSize(.small)`. The row is not selectable and has no swipe actions or context menu; while an answer is in flight both buttons are disabled and a small `ProgressView` replaces Accept. Accept → `acceptContactRequest(_:)`: success toast "<Name> added." and `navigate(to: .chat(contactID:, messageID: nil))`; failure toast "Could not accept the request: …". Decline → `declineContactRequest(_:)`; failure toast "Could not decline the request: …". VoiceOver reads the row as one element, "<Name> wants to add you", with the actions Accept and Decline.
- **States.**

| State | Presentation |
|---|---|
| Startup sync with an empty roster (`syncPhase != .ready`) | 6 skeleton rows (`.redacted(reason: .placeholder)`, no shimmer) — never "No Contacts" during sync (UX-03) |
| No contacts at all (I-LIST-03) | `ContentUnavailableView { Label { Text("No Chats Yet") } icon: { TaoIOSEnsoMark(size: 64) } } description: { Text("Add the people you want to talk to, or show them your Baukode.") } actions: { Button("Add Contact") ; Button("Show My Baukode") }` |
| Search, no results | `ContentUnavailableView.search(text:)` |
| Offline | rows unchanged; lamp red; title "Offline" |
| Error | toast (§4.21), never inline in rows |

#### 4.3.2 macOS sidebar

```
┌──────────────────────────────────┐
│ ◀▶            ⊞    ✎   👤+        │  Mini Apps (with `mini-apps`) · New Chat (⇧⌘N) · Add Contact
│ 🔍 Search                   ⌘K    │  .searchable(placement: .sidebar)
│ ┌──────────────────────────────┐ │
│ │(▣●) Weather [Bot]  📌 14:05  │ │  40-pt rows, 2-line preview (12 pt)
│ │     ☀️ 21° · rain after…   2 │ │
│ └──────────────────────────────┘ │  selected row: system sidebar selection
│  (M) Mom            📌 Yesterday │
│      ✓✓ You: See you at 7        │
│  …                               │
│ ──────────────────────────────── │
│ (A) Anna                  ⌗  ⚙   │  me-bar: name / connection line; square.on.circle; SettingsLink
│     ● Online                     │  ● Online / ● Updating… / ● Reconnecting in 8s / ● Offline
└──────────────────────────────────┘
```

- `List(selection: $model.selectedContactID)` over `model.chatListContacts`, same row content at Mac sizes (avatar 40, preview 2 lines).
- **Click = select + commit** (M-LIST-02 kept): each row keeps today's `simultaneousGesture(TapGesture())` → `commitRosterSelection(contactID:)` on the next runloop, so a single click marks read, clears the search, persists the selection and focuses the composer. ↑/↓ change the selection only (switching chat and marking read, M-KB-09 kept by decision). Return commits through the key monitor (M-KB-08, §5.1.3). `contextMenu(forSelectionType:primaryAction:)` is **not** used.
- Right-click row → §4.14.3.
- **Search field.** `.searchable(text: $model.rosterSearchText, placement: .sidebar, prompt: "Search")` + `.searchFocused($isSearchFocused)` (macOS 15+). `onChange(of: model.rosterSearchFocusRequest)` sets the focus (⌘K kept). `.onSubmit(of: .search)` → `commitRosterSelection(contactID: firstContactMatch)` (M-LIST-01). Esc clears (native; new). Results are the filtered rows themselves (same anatomy; there is no message search, G-22 scope). `rosterSearchText` stays in the model and is cleared by commit (kept).
- **Reorder rules:** coalesced to ≤ 1 per second and animated for 0.25 s. Because selection and Return work by id, focus never commits the wrong row.
- **Footer me-bar** (`safeAreaInset(edge: .bottom)`): avatar 24 + display name over the **connection line**, an 8 pt dot + caption: green "Online" / orange "Updating…" (startup sync, new) / orange "Reconnecting in <n>s" (live countdown, kept) / red "Offline". The dot's a11y label is its text (M-LIST-06 kept). Clicking the line opens Settings › Advanced › Connection & Activity.
- **Contact requests.** The same **"Requests"** section as on iOS (§4.3.1) heads the sidebar list while there are requests and no search: avatar 40, name over "Wants to add you", **Decline** and **Accept** (`.controlSize(.small)`). The rows carry no selection tag, so clicks and ↑/↓ skip them; Accept opens the new chat (selects and commits it).
- **States.** No contacts → sidebar caption "No chats yet" + the detail's No Chat Selected actions (Add Contact, Share My Contact…, Edit Profile…, §4.7.7); "No matches" → `ContentUnavailableView.search` (M-LIST-03: states are untagged and unselectable); startup sync with an empty roster → 6 skeleton rows.

### 4.4 Contacts directory (Quick Actions / New Chat sheet or popover on all platforms, G-34)

```
┌───────────────────────────────────────┐
│ Contacts                        (+)   │  iPhone tab title; sheet title "New Chat" (Cancel leading)
│ 🔍 Search contacts                    │  .searchable(displayMode: .always)
│ ┌───────────────────────────────────┐ │
│ │ (person.badge.plus) Add Contact  › │ │  accent rows
│ │ (square.on.circle)       My Baukode        › │ │
│ │ (viewfinder) Scan Baukode   │ │  iOS only
│ └───────────────────────────────────┘ │
│ PEOPLE                                │
│ (D)  Dad                         ⓘ    │
│      7Hq2Lm…Zk9P                      │  short account id subtitle (every row)
│ (M)  Mom                         ⓘ    │
│      7Hq2Lm…A1bC                      │
│ BOTS                                  │
│ (▣●) Weather [Bot]               ⓘ    │  squircle + presence dot; Bot badge
│      9Kd3Pq…Q4rT                      │
└───────────────────────────────────────┘
```
- One view per target, `Tao[IOS]ContactsDirectory`, used by iPhone Quick Actions / New Chat (`.large` sheet), the iPad ✎ popover (a `.form` sheet when compact) and the Mac sheet (440 × 560, Esc = Cancel).
- Two sections in this order: **People**, then **Bots** (a family messenger: people first). Membership comes from `kind` (iOS uses the new Optional `kind`; unknown kind goes to People). Inside each section rows are sorted by `displayName.localizedStandardCompare`. Each row: avatar 40 (squircle + presence dot for bots), name, `Tao[IOS]KindBadge` for bots, and the short account id (`shortAccount`, `.caption` monospaced, `.secondary`) as the subtitle. The field `.searchable(displayMode: .always)` filters by name or account id. The top action rows are Add Contact (→ §4.5 sheet), My Baukode (→ §4.6: push in the tab, sheet elsewhere) and, on iOS only, Scan Baukode (`scanContactBundleQR()` via the presentation host).
- **Tap a contact** → open its chat. From the tab this switches to Chats; from a sheet it dismisses and opens the chat. Opening works even without messages; a message-less contact already appears in Chats. **ⓘ** → Contact Info (push inside the Contacts stack; inspector on iPad/Mac). Row context menu: §4.14.4.
- **Empty:** "No contacts yet"; the three action rows remain.

#### 4.4.1 Forward picker (G-21)
- One view per target, `Tao[IOS]ForwardPicker`, opened by "Forward…" (§4.14.1 item 1a / §4.14.2 item 2a) and presented from the **window root** off `model.forwardRequest`, so one picker is up at a time and a thread — inline or in its own Mac window — opens the same one.
- The contacts directory's list, minus its action rows: People then Bots, same sort, same rows, same search filter. A header line shows the message being forwarded (`previewText`, one line, `.caption` `.secondary`). Mac: the directory's 440 × 560 sheet with a centred "Forward to" title and Cancel (Esc). iOS: a `NavigationStack` sheet, "Forward to" title, Cancel, `.searchable`.
- **Tap a contact** → the copy is sent to that chat immediately and the sheet closes; there is no second confirmation, because the toast "Forwarded to <name>." names where it went (§4.21 class A). The picker never changes the selected chat: the reader stays where they were.
- **Send to** (iOS and Android): the same picker, titled "Send to", for a share from another app's share sheet ([client.md](client.md) "Sharing into TaoS"). Its header line says what came ("Photo", "3 photos", a file's name, then the text). Unlike Forward, a tap **opens** that chat with the share in its composer — the tray and the field — and sends nothing; Cancel or closing the sheet forgets the share. Android draws it as its forward bottom sheet, over whatever tab is up.

##### 4.4.1.1 The window in the iPhone's share sheet

Drawn by the Share extension (`ShareWindow`), a sheet over the other app; **Cancel** on the left at every step.

- **Suggested chat**: the chat's avatar (44 pt) and name, what is shared as 96 pt tiles (a file as an icon with its name), the field **Add a caption** (up to 8 lines, prefilled with shared text or a link), **Send** on the right. The chat cannot be changed.
- **TaoS's icon**: "Send to" first — Saved Messages, then the chats by last use, with a search and, with several accounts, a picker of the account — then the same window; a tap on the chat goes back to the list.
- **Sending**: the field and Send are disabled, "Sending…" over a progress bar. Then a check mark with "Sent" for half a second, and the sheet closes.
- **Stopped**: one sentence and one button. **Continue in TaoS** when the app can go on (changed keys, too big, anything only the app decides), **Done** when nothing is left to do here (no connection: the share waits in TaoS).
- **Locked**: a lock and **Unlock**, when TaoS's own lock is due.
- Settings, under Privacy & Security: the switch **Show Chats in the Share Sheet** with its footer. The same title and words come once as an alert with **Turn Off** and **OK** at the first start.

### 4.5 Add Contact & scanner

#### 4.5.1 Add Contact sheet (both platforms)

```
┌──────────────────────────────────────────────┐
│ Cancel         Add Contact            (Add)  │  Mac: title + icon-only Close ✕; bottom Cancel (Esc) / Add (Return)
│   [ viewfinder  Scan Baukode      ]   │  iOS only (large, prominent)
│   LINK OR CODE                               │
│   [ taos://contact-bundle/…        ][Paste]  │  PasteButton; Return = Add
│   Paste a link someone shared with you.      │  footer; errors replace it in draftLabel red
│   FROM A PICTURE                             │
│   (photo.on.rectangle) Baukode from Photos   │
│   (folder)             Choose Baukode File…  │
│ ▸ Add a Bot by Account ID            (Mac)   │  DisclosureGroup, collapsed
│     Account ID [                     ]       │
│     Name       [ optional            ]       │
│                         [ Add Bot ]          │
└──────────────────────────────────────────────┘
```
- **Link or code** takes a contact link, its code, or a bare account id (40–64 letters and digits) — the id adds that one person like a one-person link (docs/client.md "Contact Requests"); before, an id failed as an unknown bundle.
- **iOS:** `Form` in a `NavigationStack`, inline title, **Cancel** leading and **Add** trailing (enabled when `canAddBundle`, spinner while loading; kept rule). **Scan Baukode**, **Choose Baukode from Photos** and **Choose Baukode File…** call `scanContactBundleQR()` / `chooseContactBundleQRPhoto()` / `chooseContactBundleQRFile()`, and the pickers present **over this sheet** (§3.7); the sheet no longer dismisses first (fixes UX-59). **Success:** the model reports the success toast "Imported 1 contact." / "Imported N contacts." and calls `navigate(to: .chat(contactID: firstImported, messageID: nil))`; the `navigationEvent` change dismisses the sheet and the chat opens, and onboarding is **not** re-entered (§7.3). **Changed** from "sheet stays open with an invisible status". **Failure:** the red footer under the field shows the message ("Could not add bundle: …"), with an error haptic, plus a toast.
- **macOS:** header "Add Contact" with the kept icon-only **Close** button (`xmark`, a11y and help "Close", M-A11Y-01), then a `Form` `.formStyle(.grouped)`, 520 wide, bound to `model.isAddingContact` (M-CONT-01 kept; `beginAddingContact()` resets the drafts). Fields:
  - Bundle link/code (`contactBundleDraft`) with a `PasteButton` and **Add** (`.defaultAction` while this field has text).
  - **Choose Baukode from Photos** (`PhotosPicker`; item reset to nil after use) and **Choose Baukode File…** (`fileImporter` on the sheet root; kept separate from the Settings importers, M-CONT-04).
  - The disclosure **Add a Bot by Account ID** with Account ID + Name and **Add Bot**. Return in these fields submits this path. The label says "Bot" because `addContactFromDraft()` always creates kind `.bot` (UX-55, honest wording, no model change).

  Progress "Adding…" inline. Failures appear **inline in red** (UX-04) as well as in a toast and the Activity log. Routing messages are kept verbatim, except that the transfer-code message names the new tab: "This code contains account keys. Import it from Settings > Account." (was "> QR").
- On the Mac the kept bottom **Cancel** button gains `.keyboardShortcut(.cancelAction)` (Esc, UX-54); the header's icon-only Close closes the sheet too. The bundle still imports every contact with no review list (deferred, §9).

#### 4.5.2 Baukode scanner (iOS, I-Baukode-01…03)

```
┌───────────────────────────────┐
│ (✕)                     (🔦)  │  glass circles 44 pt (18: material)
│      ┌───────────────┐        │  viewfinder 260 pt square, radius 24, white 4 pt corner brackets;
│      │    camera     │        │  outside dimmed black @ 45 %
│      └───────────────┘        │
│  Point at a TaoS       │  .headline white
│  Baukode                      │
│                               │
└───────────────────────────────┘
```
- A **full-screen cover** (was a chromeless sheet) attached by the presentation host. It reads Baukodes from the camera's frames and QR codes (`.qr`) as well, for good ([protocol.md "Baukode"](protocol.md#baukode)). It keeps the `TaoIOSQRScannerView` session logic: first code wins (`didScan`), session stopped before the callback, `startRunning` on a userInitiated queue, `isScanningQRCode = false` set **before** `handleScannedQRCode` (one-shot flow kept).
- Added: the preview layer is re-laid out in `layoutSubviews` (rotation), the session stops in `onDisappear`, a torch toggle (`AVCaptureDevice.torchMode`), a success haptic and ✕ Close (a11y "Close"). There is **no** Photos shortcut inside the scanner: switching from the cover to a picker would re-create the UX-59 dismiss-then-present race and need the private `scannerPurpose`; every screen that offers Scan also offers Photos and Files right next to it.
- **Denied/restricted:** `ContentUnavailableView("Camera Access Needed", systemImage: "camera", description: Text("Allow camera access in Settings to scan codes. You can also close this and choose the code from Photos."))` + **Open Settings** (`UIApplication.openSettingsURLString`) + ✕ Close (UX-58).
- **Wrong Baukode type (I-Baukode-03 kept one-shot):** the scanner closes as it does today. The full message ("This code contains account keys. Scan it from Key Transfer." / "This code contains a contact bundle. Continue to the bundle step first." / old-export / "Unsupported code: …") then appears as an error toast (on onboarding pages: the footnote) with an error haptic. The scanner does **not** keep scanning, so no validate-before-dismiss model change is needed.

### 4.6 My Baukode — Share My Contact (M-SHARE-01/02, I-SHARE-01)

```
┌──────────────────────────────────────┐
│ Done          My Baukode             │
│             ( avatar 64 )            │
│                Anna                  │  profile name (iOS: no longer the device name)
│           7Hq2Lm…Zk9PqR              │  .caption monospaced
│   ┌──────────────────────────────┐   │  qrCard white, 16 pt padding, radius 20,
│   │       [ Baukode 240 ]        │   │  shadow black @ 8 % r 12
│   └──────────────────────────────┘   │
│   Ask a family member to scan this   │
│   code in TaoS.               │
│  [Share Link] [Share]    [Copy Link] │  iOS: ShareLink(url) · Share Baukode, ShareLink(Image) · Copy
│   [Share Link] [Copy Link] [Save…]   │  Mac: ShareLink · Copy Link · Save Baukode… (NSSavePanel)
└──────────────────────────────────────┘
```
- `.task { await model.prepareContactShare() }`. The **initial state is Loading** (`ProgressView("Creating contact link…")`), which fixes the one-frame error flash (M-SHARE-01 BUG). Error: `ContentUnavailableView("Contact Link Unavailable", systemImage: "wifi.exclamationmark", description: Text(model.contactShareError ?? "Connect to the server and try again."))` + **Try Again** (`prepareContactShare(force: true)`).
- The Baukode is drawn as shapes at the size asked for, 9 × 9 cells with its cream field, never recolored by a theme or dark mode; a11y "My TaoS contact Baukode". ShareLink subject "My TaoS contact", message "Add me on TaoS" (kept). Name: `displayName` (Mac) / `profileDisplayName ?? bundle name` (iOS) with the fallback "TaoS Contact".
- iOS adds **Share Baukode** (`ShareLink(item: Image(uiImage:), preview:)`), which also offers *Save Image* (requires the new `NSPhotoLibraryAddUsageDescription`, §7.0) and closes UX-64. **Copy Link** → `copyContactShareLink()`. The button itself confirms: its label changes to "Copied ✓" for 2 s. The model string "Contact link copied." goes to the Activity log, so copy actions add no toast traffic. Toasts inside this sheet are still visible because the toast host follows the topmost presenter (§3.7).
- Mac: bound to `model.isSharingContact`; the header keeps the title "Share My Contact" and the icon-only **Close** (`xmark`, a11y and help "Close", M-A11Y-01), which gains `.keyboardShortcut(.cancelAction)` (Esc, new; the sheet has no other cancel button). The wireframe's "Done" is the iOS toolbar button (kept). Save Baukode… keeps `saveContactShareQRImage()` (NSSavePanel `taos-contact.png`, read-write entitlement §7.0).

### 4.7 Chat screen

#### 4.7.1 Layout

```
iPhone                                                    macOS detail column (iPad = same with iOS metrics)
┌─────────────────────────────────────────┐   ┌──────────────────────────────────────────────────────────────┐
│ ‹      (M) Mom                (🗣 Talk) │   │ (M)  Mom                                            ⓘ        │ title + navigationSubtitle
│            Bot · online                  │   │      Bot · online                                            │
├─────────────────────────────────────────┤   ├──────────────────────────────────────────────────────────────┤
│ ( 📌 Pinned 2 of 3 · Tickets for Sat… ≡)│   │ ( 📌 Pinned 2 of 3 · Tickets for Saturday…  [img]      ≡ )   │ pinned bar (glass capsule)
│ ┌ **Berlin** 21°C ☀️ · rain after 18  ⌃┐│   │ ┌ **Berlin** 21°C ☀️ · rain after 18:00                   ⌃ ┐ │ bot banner card (content)
│ │ [  Refresh  ][  Tomorrow  ]          ││   │ │ [      Refresh      ][      Tomorrow      ]              │ │
│ └──────────────────────────────────────┘│   │ └──────────────────────────────────────────────────────────┘ │
│                ( Today )                │   │                         ( Today )                            │ sticky day capsule
│ ╭───────────────────╮                   │   │ ╭──────────────────────╮  ← hover actions, on the bubble     │
│ │ Hi darling! 14:02 │                   │   │ │ Hi d ☺ ↩ ⧉ ⋯   14:02 │                                     │
│ ╰┘──────────────────╯                   │   │ ╰┘─────────────────────╯                                     │
│ ░░░░░░░ Unread Messages ░░░░░░░░░░░░░░░ │   │ ░░░░░░░░░░░░░░░░░ Unread Messages ░░░░░░░░░░░░░░░░░░░░░░░░ │
│ ╭────────────────────────────╮          │   │ ╭─────────────────────────────╮                             │
│ │ Are you coming at 7?  14:05│          │   │ │ Are you coming at 7?  14:05 │                             │
│ ╰┘───────────────────────────╯          │   │ ╰┘────────────────────────────╯                             │
│  (❤️ 2)                                 │   │  (❤️ 2)                                                      │ reaction chips
│                  ╭───────────────────╮  │   │                               ╭──────────────────────╮     │
│                  │ Yes! 14:06 ✓✓     │  │   │                               │ Yes!       14:06 ✓✓  │     │
│                  ╰──────────────────└╯  │   │                               ╰─────────────────────└╯     │
│                     💬 3 Replies · 14:10 ›│  │                                    💬 3 Replies · 14:10 ›  │
│                                   (⌄ 2) │   │                                                    (⌄ 2)   │ jump-to-latest + count
├─────────────────────────────────────────┤   ├──────────────────────────────────────────────────────────────┤
│ (+) ( Message                      🎤 ) │   │ (+) ( Message Mom                                   🎤 )     │ composer (bottom bar)
└─────────────────────────────────────────┘   └──────────────────────────────────────────────────────────────┘
```

The wireframe is a composite for illustration: a real person's chat (Mom) has no header status line and no bot banner (§4.7.2, §4.7.5).

Pane structure (M-HDR-03 kept): top bars → timeline (`.id(contact.id)` resets list state per chat) → composer. The composer is now bound per chat (G-05).

#### 4.7.2 Header (M-HDR-01, I-HDR-01/02, G-33)

- **iOS** — `ToolbarItem(placement: .principal)` on **every** iOS version (`navigationSubtitle` is iOS 26-only and not tappable). It is a `Button` containing `HStack(spacing: 8) { TaoUIAvatar(32) ; VStack(alignment: .leading, spacing: 0) { name .headline (1 line; 2 lines at AX sizes with the status hidden) ; status .caption } }`, max width 240. A11y: combined "Weather, Bot, online", trait button, hint "Shows contact details". Tap → push Contact Info (iPhone) / toggle the info inspector (iPad). `navigationTitle(name)` is still set (hidden) for the back-button title. Hidden when the contact is missing. **Changed** (I-HDR-01): the caption no longer shows the short account id; for people the name stands alone, and the id is in Contact Info (copy row) and the Contacts directory.
  - Trailing **Talk** (walkie-talkie, I-HDR-02): `Button { Label("Talk", systemImage: "person.wave.2.fill") }`, capsule, `.taoGlassButtonStyle()` (26 glass / 18 bordered capsule), 36 pt tall inside a 44 pt target. `ViewThatFits` falls back to icon-only when the header is tight or at accessibility sizes, with `accessibilityShowsLargeContentViewer`. A11y label "Walkie-Talkie" (kept), hint "Opens push-to-talk". **Hidden when the contact is missing** (fixes the I-CONT-05 / I-HDR-02 bug). iPad adds a trailing `info.circle` "Contact Info" (no shortcut).
- **macOS** — `.navigationTitle(contact.displayName)` + `.navigationSubtitle(statusText)`, applied to the view that wraps both the chat and the inspector, so the window title stays the contact name while a thread is open (M-HDR-01 PRESERVE). A `ToolbarItem(placement: .navigation)` holds the avatar 24 (`.sharedBackgroundVisibility(.hidden)` on that `ToolbarItem`; click = toggle Contact Info; help "Contact info"). The avatar is the single toolbar entry for Contact Info; Chat › Contact Info remains available, with no key equivalent. There is no search field in the window (the sidebar search filters chats; message search is out of scope).
- **Threads** (added 2026-10): a header button that lists the chat's latest threads, so a reply that came into an old thread can be found without scrolling for its root. Present while the chat has at least one thread (a root in the local history with a reply); otherwise there is no button.
  - **Button:** `bubble.left.and.bubble.right`, label "Threads" (icon only in the bar), Mac help "Recent threads", a11y hint "Lists the threads with the latest replies". Mac `ToolbarItem(placement: .primaryAction)`; iOS `ToolbarItem(placement: .topBarTrailing)` before Talk, a 44 pt target; Android a top-bar action before ⋮. While any thread of the chat has a reply notice (§4.7.6) the icon carries the accent dot of the thread link (§4.8.10) and the a11y value reads "New replies".
  - **List:** a popover "Recent Threads" (Mac, 320 pt wide; iOS the same popover on every idiom, `.presentationCompactAdaptation(.popover)`, scrolling when it does not fit) / a dropdown menu (Android) of at most **8** threads, the thread whose newest reply is latest first. "Latest" is the reply's place in the chat's causal order (`taoOrderedByCausalSequence`, the order the thread view shows), not its sender's clock. A reply whose root is not in the local history lists nothing: there is nothing to open.
  - **Row:** the root's chat-row preview (`rosterPreviewText`, "You: " before my own root, runs of whitespace folded to one space), up to 2 lines; under it, in `accentText` `.footnote.weight(.semibold)`, `bubble.left.and.bubble.right` + "N Replies" + " · " + `rowTimestamp` of the newest reply, and the accent dot when the thread has a reply notice. A11y: "<preview>, N replies, <time>[, new replies]", hint "Opens the thread".
  - **Pick:** the list closes and `jumpToThread(_:)` runs — the thread opens (inspector, iPhone sheet, Android thread screen) and the timeline scrolls to the root with the 1.2 s flash, exactly as the reply banner's jump does (§4.7.6); opening the thread clears its notice (§4.11). Android opens the thread only.
- **Status line** (`Tao[IOS]ChatStatus.resolve(isOnline:isSyncing:reconnectIn:isTyping:isBot:isBotOnline:)`, §10.8; first match wins; the words are the §4.21 connection words): (1) client offline → iOS "Offline"; Mac "Reconnecting in Ns" (live countdown) when `clientReconnectDelaySeconds` is set, else "Offline"; (2) online but syncing → "Updating…"; (3) `isTyping` → "typing…" in `accentText`; (4) bot and online → "Bot · online"; (5) bot → "Bot" — for a server-trusted bot ([protocol.md "Account trust"](protocol.md#account-trust), `isServerTrusted:`) both with 🤖 before them, "🤖 Bot · online" / "🤖 Bot", which VoiceOver reads as "Server bot"; (6) person → **none** (name vertically centred; no presence for people, G-12 out of scope).

#### 4.7.3 Top stack & budget

The default stack is **one quiet row**: pins with a trailing banner toggle when both exist, or the collapsed banner summary alone. Tapping the summary expands it. Explicit expansion adds the banner below the pins; each contact’s expansion choice is saved in `taos.bannerExpanded`, with new contacts collapsed. The pinned row uses the opaque conversation background without its own glass capsule. Hosted in `.taoTopBar` (26 `safeAreaBar(edge: .top)`, 18 `safeAreaInset(edge: .top)`).
- **Software keyboard up (iPhone and iPad):** expanded banner content is hidden; pins and banner access still share one row, or a banner without pins shows its one-line summary. Mechanism: the chat view keeps `@State var isSoftwareKeyboardVisible`, updated from `.onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification))` (visible when the `UIResponder.keyboardFrameEndUserInfoKey` height is > 100 pt, which excludes the hardware-keyboard shortcut bar) and `keyboardWillHideNotification` (hidden). This is view state that restores itself when the keyboard hides, unless the user collapsed the banner manually. Total height ≤ 100 pt including margins.
- **Keyboard down:** only a banner explicitly expanded by the user is shown in full; its text is capped at 30 % of the chat viewport height (read from the timeline's `onScrollGeometryChange` container height, §4.7.6), with an inner `ScrollView`.
- Toasts appear **below** the top stack and never cover the bars or the composer (§4.21).

#### 4.7.4 Pinned-message bar (M-PIN-01, I-PIN-01, UX-16)

- Shown when `pins(for:)` is non-empty (or a pin change is pending). A flat row on the conversation background containing:
  - a leading 3 pt vertical indicator and `pin.fill` 13 pt `accentText`. The indicator has `min(N, 4)` equal segments (current = `accentFill`, others `accentFill` @ 30 %). With N ≤ 4 the current pin's segment is its index; with N > 4 the highlighted segment is `min(3, index × 4 / N)` (integer division), i.e. its proportional position;
  - a VStack of the label "Pinned" or "Pinned 2 of 3" (`.caption2.weight(.semibold)` `accentText`) over `pinPreview` (`.subheadline`, 1 line; fallbacks kept);
  - a 32 pt rounded thumbnail when the pinned message has an image;
  - a trailing `list.bullet` button (only when N > 1).
- **Order:** newest `pinnedAt` first (uses the previously unused `pinnedAt`).
- **Tap the bar** → `jumpToPin(shown)` (scroll + highlight; when the message isn't loaded the model's history-around fetch runs first, kept). The bar then advances to the next older pin (Telegram cycling; wraps) with the push transition of §2.8.
- **`list.bullet`** → a `Menu` listing every pin (preview + `rowTimestamp`) → jump.
- **Long-press / right-click** → Unpin (current) · Show All Pinned Messages (Contact Info › Pinned Messages).
- **Pin/Unpin feedback:** pin operations are not optimistic (kept, M-PIN-02). After the user chooses Pin/Unpin, the bar (or, for the first pin, a placeholder bar) shows a `ProgressView` in place of `list.bullet` until `pins(for:)` changes or 5 s pass. This is view state only.
- A pin on a **thread reply** opens that thread and scrolls there, where today it fails silently (UX-16). iOS expands the render window to include the target (fixes I-MSG-04).
- Errors ("Pinned message is not loaded.", "Pinned message is not available.", "Pinned message failed: …", "Pin failed: …") → error toast (user-initiated).
- **Android, no answer:** a server that cannot be reached is not "no pins": the bar and the bot banner keep what was last known, across launches too (kept sealed with the chat, docs/client.md "Local store encryption"), and the open chat's are asked for again once the server answers.

#### 4.7.5 Bot banner (M-BOT-03, I-PIN-01/03, R-34)

- Fetched for bots (`kind == .bot`); on iOS also for contacts with **unknown** kind until the kind is known. **Changed** on iOS (I-PIN-01): people with a known kind are no longer asked for a banner (G-13). Content-layer card under the pinned bar: `bannerBackground` + `bannerStroke`, radius 16 (Mac 12), padding 12. The body uses the same markdown renderer as messages (inline images open the viewer / Quick Look; on the Mac the kept large-text fallback applies; iOS has no fallback, as today). **Banner buttons** use `Tao[IOS]InlineKeyboardLayout` and the bot button style (§4.8.8).
- **Collapse:** the trailing `chevron.up` collapses the card to one 44 pt line (first line of the banner text + `chevron.down`); a11y "Collapse banner" / "Expand banner". Explicit expansion is remembered per bot in `@AppStorage("taos.bannerExpanded")` (a JSON array of contact ids; view state only); new contacts start collapsed. The keyboard-up auto-collapse is described in §4.7.3.
- **Buttons:** never disabled (kept). The tapped button shows a `ProgressView` in place of its title and ignores taps until `banner(for:)` changes (it is re-fetched after the hidden reply) or 5 s pass. This prevents spam-tapping without changing semantics (UX-60). Errors ("Button failed: …") → error toast. The banner is not a bubble: no reactions, thread or edit (kept).

#### 4.7.6 Timeline (M-MSG-01…06, I-MSG-01…06)

- **Structure:** `ScrollView { VStack(spacing: 0) { ForEach(daySections) { Tao[IOS]DayCapsule; rows } } }` over the render window of `messages(for:)` (below): root messages only, in causal order (`taoOrderedByCausalSequence`, kept; thread replies stay hidden). `TaoUIGrouping.daySections` produces **consecutive runs** and starts a section only when `startOfDay` increases, so clock skew never re-sorts anything. Background `chatBackground`. `.id(contact.id)` per chat (kept); `.id(message.id)` per row (kept); rows are `Equatable` (`.equatable()`), so a timeline pass rebuilds only the bubbles whose inputs changed. **Changed** (2026-10): the stack is eager, not lazy. A lazy stack estimated every row it had not built at a few hundred points, and a long bot answer built thousands of points taller: reading upwards threw the reader into the answer before, a scroll to an edge the estimates had misplaced showed an empty screen, and on iOS a fling could leave the stack re-placing its rows every frame for good (the main thread at 100 %, reproduced 3 out of 3 on a real account, gone with the eager stack). Everything in the window is laid out, so row frames are exact.
- **Day capsule** (G-03): an inline row before each day's messages showing `TaoUIDate.daySeparator` ("Today" / "Yesterday" / "Monday" / "3 March" / "3 March 2024"), a11y trait `.isHeader`. Eager stacks have no pinned section headers, so a floating copy (no a11y element) is overlaid at the top of the timeline while the day being read has its inline capsule scrolled away under the top edge, and hidden as the next day's capsule comes within a capsule's height of it (`TaoUIFloatingDay`, from the capsules' frames in the content).
- **Unread band** (G-07): a full-width row with id `"unread-band"` inserted before `unreadSeparatorMessageID(for:)` (a thread-reply anchor maps to its root, and then the label reads "New Replies in a Thread"). `Tao[IOS]UnreadBand`: `unreadBandFill`, hairlines above and below, label "Unread Messages" (`accentText`, `.footnote.weight(.semibold)`), a11y header. It stays while the chat is the selected chat and disappears when the user sends a message in this chat or selects another chat / goes back to the list (`clearUnreadSeparator`, called from `sendDraftMessage` and from `selectChat(_:)` / the Mac `.task(id:)` of the next chat, §3.6). Full-screen covers (camera, walkie, media viewer, scanner) never clear it.
- **Open position:** a pending `scrollTargetMessageID` for this chat wins (§3.8). Otherwise restore the session’s saved reading position: following the bottom remains following the bottom; reading older messages restores the visible message UUID and its offset from the unobscured viewport. Grow the render window before restoring, then correct the pixel offset with `ScrollPosition`; suppress growth-follow and late unread positioning during restoration. A missing saved message falls back to normal first-visit positioning. Scroll geometry and row frames live in a non-observed cache, without per-tick model publishes or disk writes. With no valid saved position and an unread anchor, scroll to `"unread-band"` with `anchor: UnitPoint(x: 0.5, y: min(0.4, (dayCapsuleHeight + 8) / containerHeight))`, which places the band 8 pt below the pinned day capsule (`dayCapsuleHeight` = `TaoUIMetrics.dayCapsuleHeight`, 28 iOS / 24 Mac; `containerHeight` from the scroll metrics below); otherwise the bottom. **Changed** (M-MSG-02 "opening a chat always jumps to bottom"): with nothing unread it still opens at the latest message. Implementation: the existing `ScrollViewReader.scrollTo(id, anchor:)`, still **issued twice** (next runloop + 50 ms, kept); the scroll view starts at the bottom (`defaultScrollAnchor(.bottom, for: .initialOffset)`). A scroll to the latest goes to the bottom anchor's id, whose place is exact in an eager stack, and **holds** the view at the bottom — following the end at once while the rows there finish (late images) — until the reader moves it: a gesture phase, or the offset moving up with the content unchanged and away from the end (a mouse wheel's notches report no phase). A restored reading position goes straight to the saved message's frame: `ScrollPosition.scrollTo(y:)` puts `y` under the top inset, so the restore asks for the message's top minus its saved offset. A chat **shorter than the viewport** is bottom-anchored — the timeline content takes `.frame(minHeight: containerHeight, alignment: .bottom)`, so the newest message sits just above the composer instead of under the header (**added**, A33; it binds only while there is nothing to scroll).
- **Follow rules** (M-MSG-02, I-MSG-03 kept and extended):
  - A new last message → follow if near the bottom **or** the newest message is outgoing (including self-synced sibling-device messages). The trigger stays the identity of the last root (kept).
  - **Content growth** (streaming deltas, edits, late image decode, transcripts) → follow only while resting at the bottom (or held there, above), shrinking included, never while a gesture or its momentum moves the view (fixes UX-15; on the Mac a follow under a scroll used to pull every scroll away from the latest message straight back, to and fro); a change inside the 10 Hz throttle is followed when it ends instead of being dropped.
  - **Content above the viewport** (a page of older messages, an image decoding, an edit): SwiftUI keeps the offset, not what is on screen. One message on screen is held — iOS: the one under the top edge; Mac: the topmost one wholly in view, else the one under the edge — with where it sits against the top edge. Rows report their frames in the scroll content's own space, which only change when something above them changes height (never while scrolling, so scrolling costs nothing per row); when the held message's place moves, the offset moves by as much. iOS moves the `UIScrollView`'s offset itself (SwiftUI's `scrollTo` is undone by a finger still dragging). The Mac moves the clip view from AppKit's layout pass that follows SwiftUI's update and precedes drawing (`TaoScrollHolder`): set from inside the update the origin was put back, asked of SwiftUI it landed an update late — the page was on screen for a frame. Growth below the held message never moves it. A chat shorter than the viewport holds nothing.
  - Both use `onScrollGeometryChange(for: TaoScrollMetrics.self) { TaoScrollMetrics($0) } action: { old, new in … }` (iOS 18 / macOS 15; the transform result must be `Equatable`). `struct TaoScrollMetrics: Equatable { let contentHeight, offsetY, containerHeight, bottomInset: CGFloat }` is built from `contentSize.height`, `contentOffset.y`, `containerSize.height` and `contentInsets.bottom` (the composer's `safeAreaBar`/`safeAreaInset` and the keyboard appear here). `distanceToBottom = contentHeight + bottomInset − containerHeight − offsetY`; near-bottom = `distanceToBottom ≤ 64` (iOS) / `96` (Mac), the kept thresholds; content that fits gives a negative distance and counts as near. Growth-follow is throttled to 10 Hz. The type is declared per target (`TaoScrollMetrics` / `TaoIOSScrollMetrics`).
  - This replaces `TaoScrollPositionObserver` (NSScrollView introspection, M-MSG-04) and the iOS preference-key bridge. **`defaultScrollAnchor(.bottom, for: .sizeChanges)` is not used**, because it can shift content while the user is scrolled up.
- **Jump to latest** (M-MSG-03, I-MSG-03): `Tao[IOS]JumpButton` (replaces the Mac `TaoJumpToLatestButton` and the iOS jump button) — 40 pt (Mac 36) glass circle with `chevron.down`, bottom-trailing, 12 pt above the composer, visible only when messages exist and the view is not near the bottom (scale 0.88 + opacity, 0.16 s, kept). A count badge (`Tao[IOS]UnreadBadge`, top-trailing) shows the roots appended below the viewport since the user scrolled away. Tap → if an unread band exists below the viewport, scroll to it first; otherwise to the bottom; the render window resets to its newest page. A11y "Jump to latest" / "Jump to latest, 2 new messages"; Mac help "Jump to latest".
- **Thread-reply banner** (new): a reply into a thread of the **open** chat counts no unread (G-09 suppresses the chat on screen) and moves no root the follow rules watch, so it would arrive invisibly. While `threadReplyNoticeCount(for:) > 0`, a floating glass pill — `bubble.left.and.bubble.right` + "New Replies in a Thread" + a `Tao[IOS]UnreadBadge` with the total of outstanding replies — sits stacked above the jump button (the top edge belongs to the top stack and the toast, §4.21), with the same scale 0.88 + opacity transition. Tap → `jumpToThreadNotice(contactID:)`: the freshest thread's notice is consumed, `openThread(for:)` opens that thread (the panel lands on the newest replies on its own) and `scrollTargetMessageID = root.id` sends the timeline to the root with the 1.2 s flash highlight. A11y "New replies in a thread, N new". A notice is recorded only when the thread is not currently being viewed (open panel or detached window) while the app is active — the G-09 `isAppActive` rule; replies into other chats record notices too, but `markChatRead` on entering the chat clears them (the G-07 band covers that arrival instead). Outgoing replies and history replay never create notices; a reply whose root is not in the local history records none.
- **Scroll to a message** (M-MSG-05, I-MSG-04): when `scrollTargetMessageID` is set, the render window first takes the target in (`TaoUIRenderWindow.ensureIncludes`: a target a little above grows it, a far one gets a window of its own, a page either side, so nothing in between is laid out), then scrolls with `anchor: .center` (**Changed** from `.bottom`, so the target is not hidden under the composer) and gives the bubble a 1.2 s `highlightFlash`. The view clears the target on the next runloop (kept re-jump semantics).
- **Render window** (I-MSG-02, **Changed**, both platforms — `TaoUIRenderWindow`): everything rendered is laid out, so the window is sized by an estimate of its height — a page is about 3 200 pt (iPhone: 32 characters × 22 pt a line; Mac: 80 × 19), at least one message and at most 80 — rather than by a count: a fixed 80 of a long-winded bot's answers was tens of thousands of points of markdown. It opens on the newest page; messages arriving at the end never push a row out at its top. Once the reader comes within ~900 pt (Mac 1 400 pt) of the top of what is rendered, a page more is laid out above and the held message keeps the screen still; iOS does it at once, even mid-fling, the Mac once the gesture and its momentum have ended (a trackpad gesture goes on from where it started, and a position moved under it was put back). A jump far up detaches the window around the target; scrolling down grows it back towards the end, and the jump button resets it.
- **Pull to refresh (iOS, I-MSG-05 kept):** `.refreshable { await model.pollInbox(reportNoMessages: true) }` stays attached **unconditionally**, so the view identity never changes. The result appears as the "Up to date" / "N new messages" toast. The gesture shares the top edge with back-paging exactly as today. `.scrollDismissesKeyboard(.interactively)` (I-MSG-06 kept).
- **Lifecycle** (kept):
  - Mac `.task(id: contact.id) { clearUnreadSeparator(previous); captureUnreadAnchor; markChatRead; syncChatMetadata }`.
  - iOS `.task(id: contactID) { enterChat; pollInbox; syncChatMetadata }`, `.onAppear { enterChat }` (re-marks read after full-screen covers), `.onDisappear { leaveChat }`.
  - **Recording discard on leave (iOS, Changed, I-MSG-01 sweep note):** an in-progress main-chat recording is discarded inside `model.selectChat(_:)` when the selected chat changes or the user goes back to the list (§3.6), **not** in `onDisappear`, which also fires for full-screen covers. Toast "Recording discarded" (new string). On the Mac a recording keeps its start chat as target (§4.10) and is not discarded by a chat switch.

#### 4.7.7 Chat states

| State | Presentation |
|---|---|
| Empty chat, history loaded | centred: avatar 72, name (`.title2` serif), people "Say hello 👋" / bots "Send a message to get started." plus, for bots only, a footnote "Weather is a bot. Whoever runs it can read what you send." (no encryption claim for anyone). The composer is focused on Mac, and on iPad when a hardware keyboard is attached (`GCKeyboard.coalesced != nil`, `import GameController`). |
| History still syncing and no messages | `ProgressView` + "Loading messages…" instead of "No messages yet" (UX-03) |
| Offline | timeline normal; header status "Offline" (iOS) / "Reconnecting in Ns" or "Offline" (Mac); sends go pending (clock) and flush automatically (unchanged pipeline) |
| Contact missing (I-CONT-05, copy kept verbatim) | `ContentUnavailableView("Contact Missing", systemImage: "person.crop.circle.badge.xmark", description: Text("This contact is no longer in the roster."))` + **Back to Chats** (iPhone); no composer, no Talk, no info |
| Mac: no chat selected (M-HDR-02, G-29) | `ContentUnavailableView { Label { Text("No Chat Selected") } icon: { TaoEnsoMark(size: 64) } } description: { Text("Choose a conversation, or start a new one.") } actions: { New Chat (hidden with zero contacts) · Add Contact ; then borderless Share My Contact… · Edit Profile… }`, shown whenever `selectedContactID` is nil or dangling. There is no `contacts.first` fallback anywhere in the UI. Edit Profile… opens Settings › General (§4.2). |
| Error in this chat (pin / reaction / edit / attachment / recording / button) | toast under the top stack, scoped to this chat (§4.21) |

### 4.8 Message bubble anatomy

```
        ╭──────────────────────────────╮
        │ ┌──────────────────────────┐ │    image: edge to edge, clipped by the bubble shape
        │ │         image      14:05 │ │    (footer overlaid in a mediaOverlay capsule when no caption)
        │ └──────────────────────────┘ │
        │ ▶  ▂▅▃▇▅▂▃▆▄▂▅▇▃▂▅  0:07      │    voice row
        │ 📄  Tickets.pdf   PDF · 1 MB  │    file chip
        │ Text with **markdown** and    │    text (Textual)
        │ a second line.                │
        │               edited 14:05 ✓✓ │    footer: own trailing row because the text wrapped
        ╰───────────────────────────────╯↘   tail (last bubble of the group only)
         🌐 from the browser                origin caption (outside, below, bubble side; §4.8.12)
         (❤️ 2) (😂)                        reaction chips (outside, below, bubble side)
         [   ⚀  ][  ⚁  ][  ⚂  ][  ⚃  ][  ⚄  ][  ⚅  ]   bot keyboard (incoming; equal-width grid)
         💬 3 Replies · 14:10 ›                thread link
```

#### 4.8.1 Row & width
`HStack(spacing: 0) { if mine { Spacer(minLength: 48/80) } ; VStack(alignment: mine ? .trailing : .leading, spacing: 4) { bubble ; reactionChips ; botKeyboard ; threadLink } ; if !mine { Spacer(minLength: 48/80) } }`. The width limit is `maxBubbleWidth = TaoUIMetrics.bubbleMaxWidth(container: timelineWidth, accessibilitySize:)`, where `timelineWidth` is measured once per timeline with `.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { timelineWidth = $0 }` on the `ScrollView` (iOS 16 / macOS 13) and passed to rows as a plain value. The bubble applies its fill, stroke, clip and content shape **first** and then `.frame(maxWidth: maxBubbleWidth, alignment: mine ? .trailing : .leading)`: the frame caps the width proposed to the text (so it wraps at the limit) while the visible bubble still hugs short content, because the background was applied inside the frame. This replaces the deprecated `UIScreen.main.bounds` (I-BUB-01) and is correct in iPad multitasking. `.id(message.id)` is kept for pin and notification jumps. There are no sender names or avatars inside 1:1 chats.

**Incoming bubbles are wider on the desktop.** An incoming message is usually an answer, often with a table or code, so on the Mac its limit is `TaoBubbleWidth.maxWidth(container:isOutgoing:)`: the whole row less `incomingGutter` (107 pt: a 90 pt strip, once the room the hover bar opened into and kept when the hover actions moved onto the bubble so the reading measure did not change (§4.8.7), and a legacy scroller's 17 pt, because it takes its room from the content while the timeline is measured with it), and never less than the outgoing limit, so a table rarely has to scroll sideways. Outgoing bubbles keep `TaoUIMetrics.bubbleMaxWidth`; the main timeline and the thread column apply the same rule to their own width. On Windows an incoming bubble may take the row's whole width and an outgoing one keeps its 680 px cap. iPhone and iPad keep one limit for both directions.

#### 4.8.2 Content order
**Inside the bubble** (M-BUB-02 order kept): image → audio → file → text (or typing indicator / placeholder) → footer. **Moved outside, below the bubble** (documented change; they are tappable controls and need full targets, as in the Telegram keyboard and WhatsApp reactions): origin caption (§4.8.12) → reaction chips → bot keyboard → thread link.

#### 4.8.3 Colours & pending
Mine = `outgoingBubble` + `outgoingText`; theirs = `incomingBubble` + `incomingStroke` + `incomingText`. **Pending** is no longer an orange tint (M-BUB-01 changed): the bubble stays at 100 % opacity with normal colours, and the footer shows `clock` with help and a11y "Sending..." (the kept Mac footer string, now on both platforms). The Mac footer text "Sending..." becomes that glyph (M-BUB-03 Changed: text → glyph, same word).

#### 4.8.4 Footer — `Tao[IOS]BubbleFooterLayout` (M-BUB-03, I-BUB-02)
- **Visibility:** text-only messages normally show a footer on the last bubble of a group. Pending and streaming messages always show their state; media and jumbo emoji retain their footers. Every bubble retains its accessible timestamp and delivery label. macOS hover shows the full timestamp as a tooltip without changing bubble dimensions; iOS long-press offers Message Details (also an accessibility action).
- Content: `"edited"` (when `isEdited`) · time (`TaoUIDate.bubbleTime`, `.monospacedDigit()`) · for mine only, a `Tao[IOS]DeliveryGlyph`: `clock` pending → `checkmark` **Sent** → double `checkmark` **Read** (any `readBy`). Pending wins over read (kept). Colours `outgoingSecondary` / `incomingSecondary`; there is no accent "read" colour, because an accent glyph would vanish on the ink bubble.
- **Words kept (G-18 is out of scope):** the tooltips and VoiceOver labels stay "Sent" / "Read" (M-BUB-03, I-BUB-02, M-A11Y-01). The glyph changes from `checkmark.circle.fill` to the double tick (Telegram's "read" mark); the meaning is unchanged (a receipt means the message reached a device of the peer).
- **Placement (decided up front).** The custom `Layout` measures the content's ideal size with an unspecified proposal. If `idealHeight ≤ 1.5 × singleLineHeight` (one line) **and** `idealWidth + 6 + footerWidth ≤ maxContentWidth`, the footer sits **inline** at the trailing end, aligned to the last baseline. Otherwise the footer goes on its **own compact trailing row** (caption height, 2 pt top gap). `singleLineHeight` is passed into the layout: iOS `UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))).lineHeight`, recomputed when `\.dynamicTypeSize` changes; macOS `NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 14))`. The layout never injects spacer or figure-space characters into the Textual markdown, because that would pollute selection and Copy. Media-only bubbles overlay the footer bottom-trailing in a `mediaOverlay` capsule with white text, inset 6 pt.
- While streaming with text, the glyph position shows `Tao[IOS]TypingIndicator` (caption size), labelled "typing" (M-BOT-01).
- Mac: a `.help(TaoUIDate.fullTimestamp(date))` tooltip on the time ("Monday, 12 March 2026 at 14:05"). iOS: the full timestamp appears in the bubble's VoiceOver label.

#### 4.8.5 Grouping & tails
See §2.5. `TaoUIGrouping.positions` uses the bubble's own reactions, keyboard, thread link and origin caption to break groups.

#### 4.8.6 Gestures & priority (decided up front; fixes M-BUB-06 / UX-44 delays)
- Interactive children are **siblings** of the text layer, never children of a double-tap recogniser: image, voice play button and waveform, file chip, bot buttons, reaction chips, thread link. So they respond to a single tap or click **immediately**.
- **iOS double-tap → open the thread (I-BUB-04 kept).** `.simultaneousGesture(TapGesture(count: 2))` sits on the **text + padding layer** only and calls `openThread(for:)` (no-op on replies and id-less messages, and in the thread sheet a re-select of the root is a no-op — kept). Being simultaneous, it never delays a link's single tap. Single tap on text does nothing.
- **iOS text selection (I-CONTENT-01 kept).** Bubbles keep `.textual.textSelection(.enabled)` exactly as today; the redesign does not change today's interplay between selection and the long-press context menu. The menu additionally offers **Select Text**, a sheet that shows the whole message selectable with **Copy**, as a second door for long messages.
- **iOS swipe-left → the chat's default reply** (docs/client.md "Replies"): **Reply** (a quote, §4.10 reply bar) in a chat with a person, Saved, We and groups, **Reply in Thread** (roots with `canStartThread` only) in a chat with a bot; in the thread panel it quotes. The gesture: a `UIGestureRecognizerRepresentable` (iOS 18) wrapping a `UIPanGestureRecognizer` whose `shouldBegin` requires `translation.x < 0` **and** `abs(dx) > 1.5 × abs(dy)`. It never recognises simultaneously with the scroll view's pan. The bubble follows the finger up to 64 pt and reveals `arrowshape.turn.up.left` at the trailing edge; crossing 56 pt plays `.impact(weight: .light)`; releasing past it → the default reply (`startReply(to:)` or `openThread(for:)`). Leftward motion never competes with the iOS 18 edge back-swipe or the **iOS 26 content-area back swipe** (`interactiveContentPopGestureRecognizer`, rightward). **Acceptance test on iOS 18 and 26 devices.** A SwiftUI `DragGesture` inside the ScrollView is forbidden.
- **Mac double-click → the chat's default reply (2026-11-12, was: open the thread).** The same action as the hover-bar button and the iOS swipe: **Reply** (a quote, the reply bar) in a chat with a person, Saved, We and groups, **Reply in Thread** in a chat with a bot; in the thread panel and the Thread window it quotes inside the thread. `.simultaneousGesture(TapGesture(count: 2))` on the text + padding layer only, so a single click on a link inside the text opens it at once and images, voice, files, buttons and chips respond to a single click at once. Trade-offs, stated honestly: a double-click on a link opens the link on the first click and starts the reply on the second; a double-click on selectable text also selects the word under the pointer (native) while the reply starts. Inside a thread view (the panel or the detached window) it quotes the bubble in that view's composer. **Decided fallback:** if the acceptance test shows the double-click never reaches the simultaneous gesture through Textual's selectable text, the layer uses `.highPriorityGesture(TapGesture(count: 2))` instead, which is today's behaviour on that layer (single clicks on in-text links then wait for the double-click interval); siblings stay immediate either way.
- **Hit testing:** the whole bubble is the `contentShape` (kept); on iOS it is also the context-menu preview shape (§2.5).

#### 4.8.6a The quote of a reply (docs/client.md "Replies")
A reply's bubble starts, above its text or media, with a **quote block**: a 3 pt bar in the quoted author's name colour (the colour We and groups give that author; `accentText` in a direct chat), the author's name (`.caption.semibold`, "You" for mine; who the author is comes from the held original, §4.22.10 when there is none) over one line of the quote (`.caption`, `.secondary`, one line, tail-truncated), on `codeBackground` with radius 6, the full bubble width up to its max. A quoted photo or video adds a 32 pt square thumbnail at the trailing edge when this device has it. The block is a **sibling** of the text layer (§4.8.6): a single tap/click → `jumpToQuoted(_:)` (scroll to the message, a 1 s highlight of its bubble, opening its thread when it is a reply there; else the toast "The message is not in this chat's history."). VoiceOver reads it as "Reply to <name>: <quote>" with the action "Show original".

**The reply bar (composer).** Like the edit accessory (§4.10): `arrowshape.turn.up.left` · "Reply to <name>" (`.caption.semibold`, accent) over the quote's line (`.caption`, `.secondary`) · ✕. The main composer and each thread composer have their own. Esc (Mac, iPad keyboard) and ✕ cancel it; Edit replaces it; it survives switching chats as part of the draft.

**Menu (§4.14).** Two items, the chat's default first: **Reply** (`arrowshape.turn.up.left`) and **Reply in Thread** (`bubble.left.and.bubble.right`, roots with `canStartThread` only). In the thread panel only Reply.

#### 4.8.7 Mac hover actions (G-36); the iPad pointer hover bar
**Mac (Changed 2026-11).** On `.onHover` (150 ms dwell) the actions are drawn **on the bubble itself**, in the footer's corner (bottom trailing; under an incoming jumbo emoji, bottom leading), with no capsule of their own: `face.smiling` React (→ quick-reaction popover anchored to this icon, §4.13), `arrowshape.turn.up.left` Reply (if `canReply`), `bubble.left.and.bubble.right` Reply in Thread (roots with `canStartThread`, not in the thread panel), `doc.on.doc` Copy (the parsed text; without text, the album, video or image — what the menu's first Copy item takes), and `ellipsis` More (→ a `Menu` with the full context items, §4.14.2). The glyphs are 11 pt semibold in the footer's colour in 24 × 20 cells (smaller than the 28 pt target: they must fit a short bubble, and the menu holds every one of them, principle 6); under the pointer a glyph darkens (on my ink bubble, whitens) on a 5 pt rounded wash. They sit left of the time: a copy of the footer rides on top of the real one, so the time does not move. The ground under them is the bubble's own fill, fading in over 18 pt from the left, so the text under the icons gives way; over a photo or video poster it is the footer's `mediaOverlay` capsule, which grows to hold them, and under a jumbo emoji its thin-material capsule. They may cover at most two thirds of the bubble: a narrower bubble shows the widest arrangement that fits (`TaoBubbleHoverActions.layouts`) — Reply in Thread, then Copy, then Reply are dropped, first keeping the time and then over it; React · More, and More alone, are last. The actions fade in over 0.1 s, hide during scrolling, stay while the quick-reaction popover is open, appear on thread bubbles too and never on a read-only We message or the typing bubble. Being inside the bubble, they need no gap or grace region of their own.

**iPad with a pointer (unchanged).** One glass capsule of three plain 36 pt controls appears beside the bubble's top outer edge (right of theirs, left of mine): React, the chat's default reply (Reply, or Reply in Thread in a bot chat and only if `canStartThread`; Reply in the thread panel), and More (→ the full context items). It fades in over 0.1 s, hides during scrolling, and appears on thread bubbles too (`.onHover` works with a trackpad or mouse on iPadOS). Every hover action also exists in the context menu (principle 6).

#### 4.8.8 Bot keyboard (M-BOT-02, I-BOT-01, R-32)
- `parsedMessage.buttons` (each platform's **existing** parser, unchanged — flat arrays) laid out by `Tao[IOS]InlineKeyboardLayout` under the bubble. Width = `max(bubble width, 240 iOS / 260 Mac)`, capped at the bubble max width. Rows hold **equal-width** buttons: **≤ 3 per row for text titles, ≤ 6 per row when every title in the row is a single grapheme**, so the dice ⚀…⚅ fit on one row. A row whose widest title would truncate at equal width is split until it fits, with a minimum of 1 per row. Row membership is computed in the view (`Tao[IOS]KeyboardRows.rows(for:)`); no `:::`-per-line rows and no parser change.
- **Style** (`Tao[IOS]BotButtonStyle`): fill `incomingBubble`, stroke `incomingStroke`, radius 10 (Mac 8), height 36 (Mac 28), title `.subheadline.weight(.semibold)` in `accentText`, single-line with tail truncation. Emoji titles render as text.
- **States:**
  - *Enabled:* tap → `sendButtonReply` (a visible outgoing reply showing `chatText`; the wire carries `messageText` + the button payload; inherits the thread root — kept) + `.impact(weight: .light)`.
  - *Pending:* the tapped button shows a `ProgressView` and the others are disabled.
  - *Used* (`areButtonsDisabled`, persisted, one-shot, **all** buttons of the message — kept): 45 % opacity, not hit-testable, a11y trait `.notEnabled` + hint "Already answered".
  - **iOS fix:** the local "tapped" lock is set only after `sendButtonReply` returns `true` (§7.3), which fixes "looks used but nothing sent".
- **On my own outgoing messages:** rendered as read-only chips (60 % opacity, no action, a11y "Button preview: Yes", hint "Buttons are for the recipient") on **both** platforms. **Changed** from Mac "pressable on outgoing" and iOS "hidden" (R-33 rendering decision). Parser unification stays deferred (§9).

#### 4.8.9 Streaming (M-BOT-01, I-BUB-03, R-41)
An empty streaming message (no text, attachment or buttons) → a **typing bubble** (incoming style, 48 × 36 minimum, `Tao[IOS]TypingIndicator` 17 pt, `tail: .none`). Growing text → a normal bubble with the typing glyph in the footer. The header status reads "typing…" and the row preview "typing…" (G-10). The indicator runs on `TimelineView` (the leaked `Timer` is gone, UX-74). A non-streaming empty message → a minimal bubble containing a space (placeholder kept). `isStreaming` is not persisted (kept).

#### 4.8.10 Thread link (M-BUB-04/05, I-BUB-05)
`Label("\(n) Replies", systemImage: "bubble.left.and.bubble.right")` + " · " + the last reply's `bubbleTime` + `chevron.forward`, in `accentText` `.footnote.weight(.semibold)`, aligned to the bubble side, with a 44 pt hit height on iOS. Tap → `openThread(for:)`. Hidden inside thread views (`showsThreadSummary == false`, kept). It replaces the Mac 3 pt leading bar and the iOS border/stripe/shadow/capsule (**Changed** to one idiom). The plural comes from the String Catalog ("1 Reply" / "%lld Replies"; Russian one/few/many/other). A11y "Open thread, 3 replies" (kept format). While the thread has an outstanding reply notice (§4.7.6 "Thread-reply banner"), the icon carries a small accent dot (`hasUnread`) and the a11y label gains ", new replies".

#### 4.8.11 Forwarded header (M-FWD-02, I-FWD-02, G-21)
`Label("Forwarded from <name>", systemImage: "arrowshape.turn.up.forward")` in `.caption.weight(.semibold)` `.secondary`, one line, aligned to the bubble side, **above** the bubble — beside the reaction chips and the thread link, never inside the bubble: a media bubble runs its picture edge to edge and is clipped as a whole, so a line inside it would have to break that rule for every media shape. `<name>` is `forwardedName(for:)`: this device's own roster name for `forwarded_from.account_id` when it knows the account, the reader's own "you" when it is their account, otherwise the `display_name` the forwarder sent.

#### 4.8.12 Origin caption (docs/protocol.md `origin`)
A message written somewhere other than this messenger — a bot copying in what the person typed in its browser extension, or an answer they read there — carries `origin: {surface, label?}`. It shows one line **under** the bubble, aligned to the bubble side, outside it for the reason the forwarded header is (§4.8.11): `TaoUIMessageOrigin.caption(for:)` — surface `browser` → `globe` + "from the browser", `web` → `globe` + "from the web", any other surface → the sender's `label` alone, no label → nothing. Mac `.caption`, iOS `.footnote`, `.secondary`, one line (`Tao[IOS]OriginCaption`). For the two known surfaces the `label` ("Chrome · macOS") is the Mac tooltip and the VoiceOver hint. A captioned bubble ends its group (`TaoUIMessageOrigin.hasCaption`, §4.8.5), so the caption sits under the bubble that has the tail. `origin` is persisted on the row (Optional) and applies to incoming and outgoing rows alike — a delegated self-sync copy (docs/client.md) is an outgoing row with a caption.

#### 4.8.13 Quiet bot messages (docs/protocol.md `quiet`)
`quiet: true` marks a message the person already saw elsewhere. It is honoured **only** when the chat's roster kind is `bot` (iOS: an unknown kind is not a bot); a person's flag is ignored. A quiet row (`isQuiet`, transient like `isStreaming`) is shown exactly like any other message, but:
- it counts no unread and sets no first-unread anchor (G-07, G-09 — so no badge and no band), and records no thread-reply notice (§4.7.6);
- it is never announced (§6.1: neither "Mom: …" nor, for a stream, "Weather replied");
- its voice note is never auto-played (Mac M-AUD-05) and the walkie neither plays nor speaks it (`walkieResponse`, §4.12) — it is still transcribed;
- on a streamed message the anchor carries the flag, and its deltas and `done` inherit it through the row they update. A stream whose anchor never arrived is not known to be quiet and behaves as before.

Neither client raises a local notification for an arrival; the sender also suppresses the push (`push_behavior: "suppress"`).

### 4.9 Message content types

| Type | Rendering | Interactions |
|---|---|---|
| **Plain text** | `.body` (Mac 14 pt), wraps | inline selection on both platforms (`.textual.textSelection(.enabled)`, kept); iOS also offers the Select Text sheet. Links open with `openURL`. |
| **Jumbo emoji** (`Tao[IOS]Emoji.jumboCount` 1…3, nothing else) | no bubble background; 48 pt (Mac 40); footer in a small `.thinMaterial` capsule below | same menus and reactions; `tail: .none` |
| **Markdown** | Textual `StructuredText(markdown:)`. The apps build it from `Client/TaoS/Vendor/textual`: upstream overflows the main thread's stack on a paragraph of about 300 lines or on a few hundred nested quotes, so any contact could send a message that crashes the chat it is in; ours joins a paragraph as a balanced tree and nests quotes and lists 24 blocks deep at most (a list level is two). Headings are scaled for bubbles (h1 `.title3.semibold`, h2 `.headline`, h3+ `.subheadline.semibold`). Lists get an 18 pt hanging indent. Block quotes get a 3 pt `accentText` @ 60 % bar. Inline code sits on `codeBackground` with radius 4. Fenced code sits on `codeBackground` with radius 8, `.callout.monospaced()`, and scrolls horizontally inside the bubble. Tables are Textual tables inside a horizontal `ScrollView` with the header row on `codeBackground`. A bubble containing a code block or table uses the full max width. Empty/whitespace parts are skipped (kept); button markup never shows (parsers unchanged). **Windows** draws the same blocks with its own reader (`TaoMarkdown`, `TaoMarkdownView`): inline code is monospaced without a background, a text over the large-text limits is drawn plain, and a streamed answer re-reads only its last block. | inline selection (kept) + Select Text (iOS); code blocks add a menu item "Copy Code" |
| **Copy chips** — ``double backticks`` (phones) | the text between them, trimmed, in the bubble's monospaced code style with `copyChip` red text (`Tao[IOS]…`: `0xB3261E` / dark `0xFF6B61`; on my bubble `0xFFB4AB`); it may span lines and even paragraphs, and keeps its lines; one of several lines stands on lines of its own. One or three backticks stay ordinary code, and fenced code is never touched. Clients without chips (Mac, Windows, web) show CommonMark's inline code | a tap copies exactly that text, line breaks included (iOS: "Copied ✓" capsule + success haptic; Android 12 and earlier: a "Copied ✓" toast, later versions show the system's own confirmation). iOS rewrites a chip before Textual into a `taos-copy:` link that `TaoIOSBubbleMarkdownParser` paints; Android's `TaoCopyChips` swaps it for a one-line marker before the block split. Bots and assistants use it for values people copy: codes, commands, addresses, tokens |
| **Inline markdown images** (M-CONTENT-02/03, I-CONTENT-02) | same parser (all escape/paren/`<…>`/title rules kept; http(s) + `data:;base64` only); **Changed (docs/client.md "Inline images"):** only `data:` loads on render — an http(s) image shows `Label("Show image · <host>", systemImage: "photo")` in the "Image unavailable" style until tapped, the tap fetching it through `TaoLinkPreviewFetcher.image` (or, with link previews off, opening the address in the browser); Textual's own image and emoji loaders are replaced on every launch by one that decodes `data:` only; loading → 200 × 140 radius-12 skeleton (`codeBackground` + `ProgressView`); failed → `Label("Image unavailable", systemImage: "photo")` (kept); loaded → full bubble width (on the Mac at most `imageMaxDrawnEdge`, 560 pt, the edge it is decoded to, however wide an incoming bubble is), radius 12, aspect fit | tap → Mac Quick Look / iOS media viewer (single item; its ⋯ menu has Copy Image and, for http(s), Copy Link for **that** image); long-press/right-click → the **message** menu, whose Copy Image / Copy Link items appear only when the message has exactly one image in total (§4.14); a11y "Open <alt or filename>" (kept) |
| **Large text** (> 24 000 UTF-8 bytes or > 240 line breaks; Mac only, kept `TaoLargeMessageTextLimits`) | **Mac (kept):** a selectable plain preview of the first 4 000 characters **cut at the last whitespace** + "…", with the bottom 40 pt fading into the bubble colour. Small accent buttons **Show Full Text** (`chevron.down`) / **Collapse** (`chevron.up`) / **Copy Text** (`doc.on.doc`, copies the FULL text). Expanded → the in-bubble `LargePlainTextView` (min 180 / ideal 320 / max 520, radius 6, ⌘C/⌘A, kept). **iOS:** no fallback, as today (I-CONTENT-01; an iOS fallback is not in the KEEP or IN list, §9) | as described; `isExpanded` stays per-row state (kept) |
| **Image attachment** (M-ATT-01, I-ATT-01) | media bubble, image edge-to-edge (aspect fit inside the §2.4 limits, never cropped), clipped by the bubble shape including the tail; the caption (message text) sits below inside the bubble; the footer is overlaid when there is no caption; undecodable → 160 × 120 placeholder "Image unavailable" (kept). Decoding stays as today (no image cache; G-37 is out of scope). | tap → viewer (§4.20); Mac **click-and-hold ≥ 0.45 s → `NSSharingServicePicker`** anchored at the image (kept M-ATT-02 gesture: `highPriorityGesture(ExclusiveGesture(LongPressGesture(minimumDuration: 0.45), TapGesture()))` on the image only); long-press (iOS) / right-click (Mac) → **message** menu (Share, Save, Copy Image live there), so image-only messages can be reacted to, pinned and threaded (UX-21); a11y: one label "Open image", value = filename, `.isButton` (the three stacked Mac labels collapse into one, UX-72) |
| **Video message** (`kind: "video"`, [protocol](protocol.md)) | a media bubble like a photo: the inline `poster` fitted into the photo box by its `width`/`height` (no poster → a dark 16:9 tile), a 46 pt play button in the middle and the length ("0:12") bottom-leading on a `mediaOverlay` capsule (`TaoVideoPosterTile`); caption and footer follow the photo rules. The blob starts downloading as soon as the bubble is shown (`TaoVideoPrefetch`, [client](client.md#attachments)): the play button becomes the download's progress ring until the file is in the cache. | tap → iOS media viewer (video page, §4.20) / Mac player sheet (§4.20), which play with sound at once from the cache, or join a download still running and show its ring; menu: Quick Look (Mac), Save… / Save to Photos (iOS), Share…; a11y "Play video", value = filename and length |
| **Album** (several photos or videos, [protocol](protocol.md) "Several attachments") | the message's photos and videos as one grid of square tiles, cropped to fill, 2 pt apart (`TaoAlbumGrid` / `TaoAlbumLayout`, shared by both apps; Android and Windows draw the same grid). Rows hold two or three tiles, the rows of three last, never a row of one: 2 → 2, 3 → 3, 4 → 2 + 2, 5 → 2 + 3, 6 → 3 + 3, 7 → 2 + 2 + 3, 8 → 2 + 3 + 3, 9 → 3 + 3 + 3, 10 → 2 + 2 + 3 + 3. Width: 320 (iPhone 280, capped by the bubble); photos before videos on Apple, wire order on Android and Windows. Each tile downloads on its own (a placeholder with a spinner, a retry glyph after a failure); a video tile shows its poster, the download ring and the play mark. The grid sits where a lone photo would: edge to edge, top corners rounded when a caption or file follows, the footer overlaid when nothing does. Files that are not videos follow as chips, one per file. One photo or one video keeps its own view (rows above) | tap a photo → the viewer (iOS) / Quick Look (Mac), paging through the album's photos (iOS: its photos and videos); tap a video → the player. Windows opens a photo with the default app |
| **Video / file** (M-ATT-05, I-ATT-04) | file chip inside the bubble: a 40 pt rounded tile (`accentFill` @ 12 %) with `film` (a movie sent as a plain file) or `doc`, plus a `play.fill` overlay for a movie; the filename on 1 line with middle truncation; "PDF · 1.2 MB" (UTType description + `ByteCountFormatter`) | tap → **Quick Look** (movies play); menu adds Share… (iOS: the system share sheet, which includes Save to Files) / Quick Look, Open, Save…, Share… (Mac) (G-23). No drag-out (not built, §9) |
| **Voice note** (M-AUD-01/02/03, I-AUD-01) | row: 32 pt play/pause circle (theirs: `accentFill` + white glyph; mine: white + `accentFill` glyph) · `Tao[IOS]WaveformView` of **30** deterministic bars (`Tao[IOS]Waveform.bars(seed:)`; played part `accentText` (theirs) / white (mine), the rest at 35 %; static when paused, a11y hidden) · duration "0:07" (elapsed while playing). Below: transcript (`.callout` / Mac 12 pt, 4 lines + "More"), or the placeholder **"Voice message"** on both platforms (Mac **Changed** from "Audio message", principle 9). On Android a note that did not load or does not play says "Could not load the voice message." with **Try Again** in the row, and no length it does not know. The transcript can arrive later and updates in place without resetting playback (kept). It is made **on the device only** (`requiresOnDeviceRecognition`, Android's on-device recognizer): where the language's recognizer cannot run on the device there is no transcript at all, never one from Apple's or Google's servers. | tap play/pause (one player app-wide, G-25; the waveform is display-only, no seeking); menu: Copy Transcript, Share…; a11y labels kept verbatim — Mac "Play" / "Pause" (help "Play audio" / "Pause audio"), iOS "Play Audio" / "Pause Audio" — with the duration as `accessibilityValue` ("7 seconds") |
| **Contact card** (`contact`, [protocol](protocol.md) "Contact Cards") | a card inside the bubble: the contact's 40 pt avatar (loaded from the account's public avatar, initials until then), the name (`.headline`) and below it "Bot" / "Person" / "Contact" in the caption colour; under that one full-width bordered button — **Message** (the account is in the roster), **Add** (it is not), none for one's own account ("This is you" in the caption colour). A text comment, when there is one, sits below the card like a caption. | **Add** → adds as §4.5.1 does after the key check; a key mismatch → error toast "The keys of <name> don't match the server's. Not added."; success → toast "Added <name>." and the button turns into **Message**. **Message** → opens that chat. Menu as for a text message (Forward… included); a11y "Contact <name>", the button its own element |
| **Location** (`location`, [protocol](protocol.md) "Locations") | a card in the bubble: a map of the point with a pin (MapLibre with the style from `GET /v1/maps/config`, dark style in a dark appearance; the Mac draws it with MapKit), the place's title and address when present, the coordinates small (5 decimals) with ± accuracy. The fallback `text` is not shown. Without a map configuration the card shows the coordinates instead of the map | tap opens the point full screen (an interactive map with the pin) with **Open in Maps** (Apple Maps / a `geo:` intent / OpenStreetMap on Windows) and **Copy Coordinates**. Sending (phones): **Location** in the attach menu → the When-In-Use (Android: fine/coarse) permission → one fix → a sheet showing the point with **Send** / **Cancel**; the message carries the fallback text in the app's language and a push preview without coordinates |
| **Live location** (`location.live`, [protocol](protocol.md) "Live locations"; client.md "Live locations") | the location card with a **Live** capsule (accent, top-leading over the map; grey once the last point is older than 15 min and not stationary), the pin at the latest point, and under the map "Until 18:40 · Updated 2 min ago" in the caption colour; the author's own running share adds a full-width **Stop Sharing** button (destructive tint) under it on every device of the account. Ended (end time passed or `stopped`): no capsule, the last point, "Live location ended" | the card follows each update while on screen (Apple: the snapshot is redrawn for the new point at most every 10 s; Android: the map camera moves; Windows: the card's map pans). Starting (phones): the location sheet's **Share Live Location** → 15 min / 1 h / 8 h / 24 h → the start goes with the current fix; the sharing phone shows a bar over the chat, "Sharing your location · until 18:40" with **Stop**. Android adds its foreground notification with **Stop** |
| **Pending message** | same bubble; footer `clock` | Edit allowed when it has a client id (kept rule); Pin **hidden** when it has no target id (UX-24) |
| **Button reply I sent** | ordinary outgoing bubble showing `chatText` (kept) | — |
| **Secret request** (`tao-silence-secret-request`) | ordinary bubble showing `prompt` plus one button **Enter Secret** styled by `Tao[IOS]BotButtonStyle`; the button is part of the bubble content (not the bot keyboard) and survives history replay like any visible message | tap → a secure-input sheet (`SecureField`, `placeholder` as the field hint, **Send**/**Cancel**); the sheet names who gets the answer (§4.22.10); submitting sends a `tao-silence-secret-response` with a neutral `push_preview` ("Secret received"), appends **no** outgoing bubble and sends **no** self-sync copy; a second Send while one is on its way does nothing; once the broker took it the answered `request_id` is remembered locally (persisted) and the button turns disabled ("Sent", 45 % opacity, a11y "Already answered") |
| **Secret response** (`tao-silence-secret-response`) | **never rendered in the timeline and never persisted locally**; on live receipt — and only when it answers a request this account made in that chat — a one-time alert ("Secret from <name>") shows the secret text with **Copy** and **Close** (dismissal discards it); any other is dropped with an Activity line; history replay skips these envelopes silently | Copy → pasteboard, this device only and for 60 s (`TaoSecretPasteboard`: iOS `localOnly` + `expirationDate`; the Mac marks it `org.nspasteboard.ConcealedType` and clears it after 60 s if nothing else was copied; Android `EXTRA_IS_SENSITIVE` and the same 60 s); no bubble, no menus, no reactions |

| **Link preview** (docs/client.md "Link previews"; direct chats and Saved Messages only) | a card under the text inside the bubble (§4.9.1); a YouTube link gets the video card | tap → the link outside, or the player for YouTube (§4.9.1); menu items in §4.14 |

#### 4.9.1 Link previews and the YouTube player (macOS, iOS, Android)

What is fetched, where and when is docs/client.md "Link previews"; this is how it looks.

- **Card** (`TaoLinkPreviewCard`; Windows has its own of the same name): inside the bubble at its bottom, under the text and its footer, as wide as the text column (a bubble with a card is at least 240 pt wide). A 3 pt leading bar in `accentText` (on my bubble: white at 60 %), 8 pt inset, then: the domain (the link's host without `www.`, `.caption.weight(.semibold)` `accentText`, on my bubble white), the title (`.subheadline.weight(.semibold)`, 2 lines), the description (`.footnote`, 3 lines, `.secondary`). A picture at least 1.5 : 1 runs the card's full width above the domain, radius 8, aspect fill, at most 180 pt high; any other picture is a 56 × 56 radius-8 thumbnail on the trailing side. No reserved space while it loads: the card appears when ready and the timeline keeps its bottom anchor. Nothing loaded → no card. A consent wall → the domain line alone.
- **YouTube card:** the 16:9 thumbnail full width (radius 8) with the 46 pt play button in the middle (the video message's `TaoVideoPosterTile` glyph and `mediaOverlay` capsule), the start time bottom-leading when the link has one ("1:30"), then "YouTube · <author>" as the domain line and the title. Unavailable: the domain line and "Video unavailable" (`youtube_unavailable`), no picture.
- **Taps:** the card (other links) → the link outside (`openURL`; Android Custom Tabs). YouTube: the picture or ▶ → the player while `youtube_in_app` is on, else outside; the title → outside. In a group or We there is no card, but a tap on a YouTube link in the text opens the player the same way. The iOS double-tap-to-thread and Mac double-click rules (§4.8) treat the card like the text layer's siblings: a single tap acts at once.
- **Accessibility:** the card is one element, "Link: <title>, <domain>" (`link_preview_a11y`; the domain alone when there is no title), trait link; YouTube: "YouTube video: <title>" (`youtube_a11y`), trait button, action "Play".
- **Composer** (§4.10 ⑧): above the field a one-line strip — a 36 pt thumbnail (or `link`), the title (or the domain while loading, with a small spinner), and `xmark.circle.fill` "Remove Link Preview" (`link_preview_remove`, 44 pt hit on iOS). ✕ sends this message with `"link_preview": false`; the choice is kept with the draft; a different first link brings the strip back. No strip in groups, We, or with `link_previews` off.
- **Player:** iOS a `fullScreenCover`, Android a full-screen dialog, macOS a sheet sized 16:9 (at least 640 × 360, resizable) like `TaoVideoPlayerSheet`. Black background; the web view 16:9, as wide as the screen allows, never under 200 × 200 pt, with **nothing over it**. The chrome sits outside the video: a top bar with ✕ (`xmark`, "Close") and, below the video, the title (`.headline`, 2 lines), the author (`.subheadline` `.secondary`) and two bordered buttons, **Open in YouTube** (`youtube_open`) and **Copy Link**. Rotation to landscape on phones fills the screen with the video through the player's own full-screen control (iOS: the web view's element full screen; Android `onShowCustomView`). Errors 100/101/150/153 replace the video with `ContentUnavailableView` "This video can't be played in TaoS." (`youtube_cant_play`, symbol `play.slash`) and **Open in YouTube**. Esc / swipe down / Back close it and stop playback; PiP keeps playing after close where the platform does it.

#### 4.9.2 Long messages start folded (all four clients)

A long message first shows its first **five lines**; the rest opens on a tap.

- **Which texts are long:** more than **10** estimated rows (folding a text of six lines would hide one). `rows` = the sum over the text's lines of `ceil(UTF-16 length / columns)`, a blank line counting 0; `columns` = the bubble's maximum text width / half the message font size, so a phone folds sooner than a desktop. Where the renderer joins the lines of a paragraph (Apple; Markdown's soft break), a run of plain lines counts as one line, joined by spaces; a line that starts a block (a list item, heading, quote, table row or fence), every line inside a fence, and a line after a hard break (two spaces or `\` at the end) start a new one. It is an estimate on purpose: the row knows its height before it is drawn, so the timeline never jumps. Shared vectors: `Client/tao-core/tests/vectors/long_text.json`.
- **Never folded:** on Windows the root at the head of a thread, which has a scrolling box of its own; everywhere a message being streamed, and one that finished streaming on this screen (it stays as if opened by hand); a text with an inline image; the bot banner, Walkie-Talkie, Select Text and every other place that is not a bubble in a chat or a thread.
- **Folded:** the text is cut to the height of five lines of body text, the last one fading into the bubble's fill; under it, before the footer, a button in the link colour, **Show More** (`chevron.down`, `long_text_more`). Only the beginning of the text is parsed and laid out. Links in the visible part work; photos, files, bot buttons, reactions and the thread link stay where they are.
- **Open:** the whole text and **Show Less** (`chevron.up`, `long_text_less`). What is open is kept by message id while the app runs, for the chat and its thread alike; nothing is stored. An edit keeps it.
- **The reader's place:** opening leaves the first line where it was, also when the chat stood at its bottom (it stops following it). Folding brings the message's beginning back into view if it was above the screen.
- **Jumps:** a jump to a message (search, a quote, a pin) opens it first: the words looked for may be in the hidden part.
- Copy, Forward, Share, Select Text and AI use the whole text, and a screen reader reads the whole text; Show More / Show Less is also an accessibility action of the bubble.
- **Mac, large text** (the row above): a folded large text looks like any other; opened, it is the in-bubble `LargePlainTextView` with **Copy Text** and **Show Less**. The banner keeps the old preview with Show Full Text / Collapse.

### 4.10 Composer

```
① empty                    (+) ( Message                         🎤 )
② typing                   (+) ( Hello, are you coming tonight|  (↑) )     mic morphs into Send (inside the capsule)
③ attachment staged        ┌──────────────────────────────────────────┐
                           │ [img 64 ✕] [📄 Tickets.pdf 1.2 MB ✕]      │   tray (Mac: image + file; iOS: one of them)
                           └──────────────────────────────────────────┘
                           (+) ( Add a caption…                   (↑) )
④ editing                  ┌ ✎ Edit Message                         ⊗ ┐   accessory: title + original text (1 line)
                           │   Are you coming at 7?                    │
                           └───────────────────────────────────────────┘
                           (+̶) ( Are you coming at 8?              (✓) )     + disabled; staged tray hidden (kept for later)
⑤ recording — held         (  ● 0:07      ‹ Slide to cancel           (🎤) )  mic grows 1.5× red under the finger
⑥ recording — toggled      ( 🗑   ● 0:07                               (↑) )  accessibility / menu toggle only: Cancel · timer · Send
⑦ contact missing          no composer (the chat shows the "Contact Missing" state, §4.7.7)
⑧ link preview             ┌ [▣ 36] Big Buck Bunny 60fps 4K         ⊗ ┐   direct chats and Saved only; ✕ = this message without a preview (§4.9.1)
                           └───────────────────────────────────────────┘
                           (+) ( Look https://youtu.be/aqz-KE-bpKQ  (↑) )
```

**Shared rules**
- **Placement:** `.taoBottomBar` (26 `safeAreaBar(edge: .bottom)`, 18 `safeAreaInset(edge: .bottom)`); on 26 the timeline scrolls under it with the soft edge effect. The composer rides the keyboard.
- **The mic lives inside the capsule** (kept) at the trailing end, laid out **beside** the text view in an `HStack` inside the capsule, never over it (this fixes the Mac "text runs under the mic" bug, UX-31). **Mic ↔ Send** (UX-32): Send (`arrow.up.circle.fill`, `accentFill`) replaces the mic whenever `canSendDraft(for:)` is true (text or a staged attachment); the mic returns when the draft is empty. **Changed** (M-COMP-05, I-COMP-01): the always-visible disabled Send is gone; Return still sends and is still a no-op with nothing to send. In edit mode it shows `checkmark.circle.fill` (a11y "Save Edit"). Help and a11y "Send" (kept).
- **`+` attach menu** (M-COMP-06, I-ATT-05), a11y/help "Attach" (kept):
  - iOS: Camera (`camera`; availability check → full-screen camera, kept, photo **or video**; "Camera is not available on this device." toast), Photo Library (`photo.on.rectangle`, `PhotosPicker`, images **and videos**, single; a movie loads as a file), Files (`folder`, `fileImporter([.item])`).
  - Mac: "Photo or Video…" / "File…" (NSOpenPanel, single selection; routing kept; no size limit on attachments).
  - **Disabled while editing** (fixes attachments leaking into the next message, UX-34; **Changed** on both, where the menu stayed enabled); help "Finish editing first".
- **Staged tray** (M-COMP-07, I-ATT-07, G-27, **Changed**): inside the composer, above the field, a row that scrolls sideways once it is full. It holds up to **10** photos and files (`TaoAttachmentLimit.perMessage`), in the order they were added: image thumbnail 64 (Mac 56), radius 12; file chip (icon, name, size); each has its own `xmark.circle.fill` with the kept labels "Remove attachment" (Mac) / "Remove Attachment" (iOS) (20 pt glyph, 44 pt hit on iOS). Every way in **adds** to the tray — the `+` pickers (which take several at once), the camera, paste and drops — and the eleventh is refused with the toast "A message can carry up to 10 attachments." (movies still converting count). Send makes **one** message of the whole tray, the draft text its caption ([protocol](protocol.md) "Several attachments"); it used to hold one image and one file (Mac) or one of them (iOS), and a second drop replaced the first. State is **per chat** (G-05). **Pasted and dropped media are staged here and never sent immediately** (G-27): the draft text becomes the caption and the placeholder switches to "Add a caption…".
- **Send on its way and kept recordings (Android).** While the tray is prepared and uploaded, Send is a spinner and ✕ is off, also after the chat was left and opened again or the phone was turned; a failure is a dialog over that composer, or a snackbar while another chat is open, and the tray and the caption stay. A voice note that could not be sent comes back into the tray as **"Voice message" · "Not sent"** with the mic icon, and Send tries it again ([client.md](client.md) "Attachments"). A recording goes on, as a toggled one, when the phone is turned; leaving the chat or the thread discards it.
- **Videos** ([protocol](protocol.md)): every movie — picked, recorded, dropped or chosen as a file — is converted before it is staged (`TaoVideoTranscoder`: MP4 with H.264 + AAC, ≤ 1280 px on the longer side, re-encoded only when needed, one export at 1280 × 720 for a bigger source, at the highest quality otherwise; first frame as a ≤ 320 px JPEG `poster`, `duration_ms`, displayed `width`/`height`). Meanwhile the tray shows "Preparing video… 42 %" with ✕ (cancels that movie) and Send waits; several movies convert one after another, each joining the tray when it is ready; there is no size limit — a result over 64 MiB goes [in parts](protocol.md#big-files-in-parts). The staged video shows its poster (56/64 pt high, 16:9). It always travels as an encrypted lazy file on brokers with `encrypted-files`.
- **Editing** (M-REACT-03, I-REACT-03):
  - Accessory bar above the field: `pencil` `accentText` · "Edit Message" (`.caption.weight(.semibold)` `accentText`) · the original text (1 line, `.caption` `.secondary`) · trailing `xmark.circle.fill` "Cancel Edit".
  - `beginEdit` loads the raw text, saves the pre-edit draft, and the field **gets focus** (UX-34/36).
  - Return / ✓ submits; a whitespace-only submit cancels (kept); **Esc** cancels on Mac and on an iPad hardware keyboard (**new** for the main composers; it is part of the edit accessory, not a new shortcut).
  - Cancel restores the pre-edit draft (new).
  - While editing, the staged tray is **hidden but preserved** and returns after the edit. **Changed on iOS**, where `beginEdit` cleared staged attachments (§7 G-05); the Mac already kept them. `submitEdit` never ships attachments (kept).
  - Edit state is per chat: switching chats never submits the previous chat's edit (fixes UX-28).
- **Voice — hold to record (M-AUD-04, I-AUD-02, M-KB-07, G-26).** Holding stays the one way to record with a finger, a mouse or ⌘R, exactly as today; G-26 adds the timer, cancel, the race fix and an accessibility toggle:
  - **Hold** the mic (or ⌘R on the Mac) → recording starts on press-down: `beginHoldRecording()` (Mac) / `beginAudioRecording(to:threadRootMessageID:)` (iOS). While held, the field turns into the recording bar: a pulsing red dot, the elapsed timer `Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)` (monospaced digits), and the hint "‹ Slide to cancel" (iOS) / "Release to send · drag away to cancel" (Mac mic) / "Release R to send · Esc to cancel" (⌘R). **Release** → stop + send (kept).
  - **Too short:** a release less than 0.5 s after recording actually started discards the clip (nothing is sent) and the bar briefly shows the hint "Hold to record" — the part of G-26 "cancel" that stops a stray tap from sending an empty note. **Changed** (M-KB-07, M-AUD-04, I-AUD-02: release always sent).
  - **Cancel:** *sliding left ≥ 100 pt* (iOS), *dragging outside the button and releasing* (Mac mic), or *Esc* (⌘R) → `cancelAudioRecordingIfNeeded(for:threadRootMessageID:)` (iOS) / `cancelHoldRecording()` (Mac), `.warning` haptic, the bar flashes "Cancelled".
  - **Toggled state (accessibility action, G-26).** The mic is a real `Button` whose **accessibility default action** (VoiceOver double-tap, Switch Control, Voice Control "Tap Record Voice", Full Keyboard Access) toggles: start → state ⑥ (recording continues with `trash` Cancel on the left, dot + timer, **Send** on the right; nothing is sent until Send, Return, or a second activation) → stop and send. A custom action "Cancel Recording" is available while recording. **Magic Tap** (`.accessibilityAction(.magicTap)`, **iOS only, inside `#if os(iOS)`** — unavailable on macOS) toggles recording in the open chat. The Mac **Chat › Record Voice Message** menu item uses the same toggle (a menu click cannot be held). A finger tap or a quick ⌘R press is **not** a toggle: it is a too-short hold (above). This is the iOS walkie `toggleWalkieTalkieRecording` pattern, generalised (fixes UX-40).
  - **Labels (kept verbatim, M-A11Y-01 / I-A11Y-01):** "Record Voice" / "Stop Recording"; iOS hint "Hold to record and send a voice message"; Mac help "Hold to record voice message" / "Release to send voice message". New: the custom action "Cancel Recording".
  - **Race fix (G-26):** a release or a cancel that arrives while the recorder is still preparing (for example during the first permission prompt) is remembered and applied as soon as the recorder starts — an immediate discard, since the hold was shorter than 0.5 s of recording. An accessibility toggle during preparation stays in the toggled state once the recorder starts. No recording ever keeps running unseen (UX-39).
  - The voice note goes to the chat that was active when recording **started** (Mac **Changed** from "at release", UX-39).
  - Errors ("Microphone access denied.", "Recording failed: …") → an error toast with the action **Open Settings** (iOS `UIApplication.openSettingsURLString`) / **Open Privacy Settings…** (Mac `NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)`; if `open` returns false, `x-apple.systempreferences:` root).
- **Keys** (M-COMP-03, I-COMP-03, UX-33):
  - **Mac** (NSTextView kept): Return / keypad Enter sends; ⇧Return inserts a newline; ⌘/⌥/⌃+Return also send (kept). **No send during IME composition** (`hasMarkedText()` guard, new). **Esc** cancels an edit (main composer, new) and, in the thread composer, cancels an edit first, else closes the thread (kept). ⌘Z/⇧⌘Z undo/redo (kept). **↑** in an empty composer edits the last sent message (below).
  - **↑ edits the last sent message** (Mac and Windows): in a chat's composer my newest message of that chat, thread replies aside; in a thread's composer (the panel's and the window's) my newest reply of that thread. Only a plain, fresh press in a composer that holds nothing: with text, an attachment, a quote or an edit in it, or with a modifier, the key moves the caret as before. Messages that are never edited (a photo without a caption, a location) are skipped. Windows opens its edit dialog, where Enter saves and Shift+Enter is a new line; there a text that is still being sent, or was not delivered, is not passed over for an older one: ↑ does nothing.
  - **iPhone software keyboard:** **Return inserts a newline** (**Changed**; this is how Messages, WhatsApp, Telegram and Signal behave; the Send button is the send path), with `returnKeyType = .default`.
  - **Hardware keyboard (iPad / Magic Keyboard):** Return sends and ⇧Return inserts a newline, via `keyCommands` on `TaoIOSImagePastingTextView` (`UIKeyCommand(input: "\r", modifierFlags: [])` with `wantsPriorityOverSystemBehavior = true`, and `UIKeyCommand(input: UIKeyCommand.inputEscape, …)` for Esc), guarded by `markedTextRange == nil`. Esc cancels an edit.
- **Growing field:**
  - **iOS keeps the `TaoIOSComposerTextView` / `TaoIOSImagePastingTextView` bridge and all its stability invariants** (kept): text written only when different; height clamped in `sizeThatFits` and the coordinator and applied async with a 0.5 pt threshold; `isScrollEnabled` only past the clamp; `didBegin/EndEditing` FocusState mirror; `updateUIView` never resigns; Dynamic Type font re-applied. **Exactly four behavioural edits** (and nothing else): (1) `returnKeyType = .default` and a replacement text of `"\n"` from the software keyboard inserts a newline instead of sending; (2) hardware `keyCommands` for Return / ⇧Return / Esc with `wantsPriorityOverSystemBehavior = true`, ignored while `markedTextRange != nil`; (3) the `pasteImage` closure becomes an optional `stagePastedImage` closure — it stages instead of sending, and when it is `nil` (thread composers, which take no attachments) `canPerformAction(paste:)` returns the default text-paste behaviour, so images on the pasteboard are ignored there; (4) the line clamp becomes a parameter: 5 lines (iPhone), 8 (iPad), 3 at accessibility Dynamic Type sizes. Its container, styling and the `text` binding change: it binds `Binding(get: { model.composer(for: id).text }, set: { model.setDraftText($0, for: id) })`. The whole capsule is tappable (fixes UX-36).
  - **Mac keeps `GrowingMessageEditor`** (NSTextView, 30→92 pt, undo, plain text), bound the same way, with the placeholder inset aligned to the text inset.
- **Placeholders:** Mac "Message <name>" (kept); iOS "Message" (kept); threads "Reply in thread" (kept); with a staged attachment "Add a caption…".
- **Focus:** the Mac composer focuses on chat commit and on ⌘L (existing counters kept) and does **not** steal focus when the inspector opens or closes. iPad focuses on chat open when a hardware keyboard is attached (`GCKeyboard.coalesced != nil`). iPhone never auto-focuses on open (the keyboard would cover history), but focuses on Edit and after choosing an attachment.
- **Keyboard (iOS):** the keyboard hides on a tap anywhere in the chat's or a thread's timeline (`TaoIOSKeyboardDismissal`: a single-tap `UITapGestureRecognizer` on the timeline's UIKit scroll view that recognises simultaneously and never cancels or delays touches, so bubble taps, double-tap, swipe-to-reply and long-press menus act as before; it resigns only a text input) or on a drag down (`.scrollDismissesKeyboard(.interactively)`; a short chat bounces, so it drags too). The draft, a reply bar and an edit stay. It comes back only when the composer is tapped (or on Edit / a chosen attachment): `didEndEditing` writes the FocusState mirror false and nothing sets it again by itself.
- **Offline:** the composer works normally and sends queue as pending (unchanged background pipeline, M-COMP-08 / I-COMP-04 "keep typing" kept).

#### 4.10.1 Focus editor (macOS only)

A distraction-free window for writing a long message. **⌘E** in a composer — a chat's or a thread's, in the main
window or the Thread window — opens it with that composer's text, the caret and selection where they were; **⌘E**
(or **Esc**, unless an IME composition is running) in it closes it and goes back: the chat it came from is selected
again if the user went to another one meanwhile, its window comes forward and the composer gets the caret and the
selection the editor had. **Chat › Open in Editor ⌘E** is the menu door (the focused composer, else the open
chat's). One editor per composer: ⌘E in a composer whose editor is open brings that window to the front.

- **The text is the draft, live, both ways.** The editor holds no copy: every keystroke goes into the composer's
  draft (`setDraftText` / `setThreadDraftText`), and a change of the draft elsewhere (typing in the composer, a send
  that empties it) shows in the editor. So the draft persistence that keeps a composer's text across a quit or a crash
  keeps the editor's too, and closing the window any way — ⌘E, Esc, ⌘W (File › Close), the app quitting — never
  loses text. ⌘W and quitting only close; they do not navigate.
- **The window:** a titled window with its title bar hidden (full-size content, transparent title bar, no title, the
  three buttons hidden), no toolbar; it moves by the strip at its top, resizes, goes full screen; 600 × 600 by default
  in the middle of the window ⌘E came from, then wherever the last editor was (one frame for all, device-local:
  `taos.focusEditor.frame`; a second open editor cascades). The Window menu lists it as "<chat> — Editor".
- **The page:** one plain-text `NSTextView` (the composer's markdown stays as typed; undo, IME, services, the
  context menu), spelling, grammar and substitutions as the composer had them. Margins of about a tenth of the width
  (≥ 28 pt), a line no longer than ~36 em (the margins grow past it), 13 % of the height above and below (44–120 pt,
  clear of the hidden title bar), extra line spacing of 0.62 em. The caret is the accent.
- **Colours** come from the active colour theme (§2.10; custom colours while they are on): the page is the theme's `bg` (house theme:
  `chatBackground`), the text its text (`incomingText`), the caret `accentText`, the selection the page mixed with
  `accentFill`. **Day** draws in the theme's light variant, **Night** in its chosen dark variant; Increase Contrast
  uses the contrast values. The window gets the matching `NSAppearance` (spelling marks, menus, IME candidates).
- **Settings › Appearance › Focus Editor** (device-local, `UserDefaults`, applied at once to an open editor):
  **Font** — System Font (the default) or any installed family (`NSFontManager.availableFontFamilies`; a family that
  is gone falls back to the system font); **Size** — any number of points above zero, no other limit (a field and a
  stepper; default 17); **Scheme** — Night / Day / Reverse / Auto (default **Auto**): Auto is the app's effective
  appearance (Settings › Appearance › Mode, or the system's), Reverse its opposite, both following live changes;
  Night and Day are always dark / light. A preview line in the chosen font (capped at 30 pt) and colours. Keys
  `taos.focusEditor.fontFamily`, `.fontSize`, `.scheme`; hermetic launches read them from the launch arguments only.
- **Code:** `TaoFocusEditor.swift` (`TaoFocusEditorController` with its ⌘E / Esc key monitor, the window and view,
  `TaoFocusEditorStore`, `TaoFocusEditorSettingsSection`). Demo: `-TaoSDemoStage focusEditor` opens it on the open
  chat; `-TaoSDemoStage focusEditorSettings` scrolls Settings › Appearance to the section.
- Before the editor ⌘E was bound to nothing in TaoS (no Find menu, no text-view binding). iOS and Android have no
  focus editor.

### 4.11 Threads (M-THR-01…06, M-WIN-01, I-THR-01…04)

```
iPhone: inspector presented as a sheet            Mac: inspector column (iPad: same, see below)  Mac: Window("Thread")
┌─────────────────────────────────┐   ┌──────────────────────────────────────┐   ┌──────────────────────────────┐
│             ───                  │   │ Thread                    ⧉   ✕      │   │ ● ● ●  Thread — Mom           │
│ ✕          Thread                │   │ with Mom                             │   ├──────────────────────────────┤
│           with Mom               │   ├──────────────────────────────────────┤   │ (same content, no ⧉)          │
├─────────────────────────────────┤   │ ╭──────────────────────╮             │   │                              │
│ ╭──────────────────────╮        │   │ │ Dinner on Sunday? 🍲 │  root       │   │                              │
│ │ Dinner on Sunday? 🍲 │ root   │   │ ╰──────────────────────╯             │   │                              │
│ ╰──────────────────────╯        │   │ ─────────── 3 Replies ───────────    │   │                              │
│ ────────── 3 Replies ────────── │   │                ╭──────────────╮      │   │                              │
│              ╭──────────────╮   │   │                │ Bring the pie│      │   │                              │
│              │ Bring the pie│   │   │                ╰──────────────╯      │   │                              │
│              ╰──────────────╯   │   ├──────────────────────────────────────┤   ├──────────────────────────────┤
├─────────────────────────────────┤   │ (+) ( Reply in thread          (↑) ) │   │ (+) ( Reply in thread   (↑) )│
│ ( Reply in thread           🎤 )│   └──────────────────────────────────────┘   └──────────────────────────────┘
└─────────────────────────────────┘
iPad inspector column: the iPhone content in a column — no `+` (iOS threads take no attachments), mic inside the capsule.
```

- **Container:** `.inspector(isPresented:)` on the chat detail. Mode = **thread** when `model.selectedThreadRootMessage(for: contactID) != nil`, else **info** when the user asked for Contact Info (iPad/Mac). One mode at a time: opening a thread while info is visible swaps it, and closing the thread closes the inspector. On iPhone the compact-width inspector presents as a sheet (`.presentationDetents([.large])`, `.presentationDragIndicator(.visible)`). Swipe-down or ✕ → `closeThread()` (I-THR-01 setter semantics kept: only nil → close). Width per §2.4; the chat keeps ≥ 420 pt (M-THR-01).
- **Header:** title "Thread", subtitle "with <name>" (fixes UX-49 "no chat name"). Mac/iPad toolbar: `rectangle.on.rectangle` "Open Thread in New Window" (Mac, inline only; help "Open thread in new window", kept) and `xmark` "Close Thread" (help "Close thread", kept).
- **Content:** the root bubble (no thread link; reactions and keyboard visible), a centred divider "N Replies" (or `ContentUnavailableView("No Replies Yet", systemImage: "bubble.left.and.bubble.right", description: Text("Replies to this message will appear here."))` — the iOS wording on both platforms; Mac **Changed** from "No replies yet"), then the replies with the full bubble anatomy (grouping, tails, reaction chips) **and the full context menu and hover bar on the Mac too** (new, UX-22). Replies offer no "Reply in Thread" and swipe-left does nothing on them. Scroll-follow and the jump button work as in the main timeline (anchors, 64/96 pt thresholds, double `scrollTo` kept; growth-follow added). **Changed** (2026-10): the replies are laid out eagerly, like the timeline (§4.7.6) — a lazy stack placed a scroll to an end among long bot answers where its estimates put it, and the jump button left an empty panel; the panel opens at the newest reply (`defaultScrollAnchor(.bottom, for: .initialOffset)`), and a scroll to the latest reply holds the bottom while the rows there finish, until the reader moves the view (`TaoUIBottomFollow`). Double-click (Mac) on the root focuses the thread composer (kept); double-tap (iOS) on the root is a no-op there (kept).
- **Thread composer:** the §4.10 component in thread mode, bound to the model's **thread composer state** for that root (`threadComposer(for:)`, memory only, §7 G-05). The draft survives closing, reopening, switching chats and detaching while the app runs (improves the UX-49 "draft lost" behaviour). iOS: text + voice (mic records into the thread, kept; no attachments, as today). The thread composer uses the same UIKit bridge with `stagePastedImage == nil`, so pasting there pastes text only and ignores images (§4.10 edit 3). Mac: text + `+` attachments with staged previews (as today; staging now in the thread composer state), no mic (⌘R always records into the main chat, kept). Mac staging into **this** composer (fixes "drops on the thread pane go to the main chat", UX-30): **⌘V** — the key monitor calls `stageClipboardImageIfAvailable(forThreadRoot:)` when the thread composer's text view is first responder (main window) or always in the Thread window; **Edit › Paste** — `.onPasteCommand(of: [.image])` attached to the thread view itself (inspector content and Thread window root) calls `stagePastedImage(from:forThreadRoot:)` (SwiftUI routes the command to the modifier closest to the focused view, so the chat detail's own `onPasteCommand` is not reached); **drops** → `stageDroppedFiles(_:into: .thread(root))`, every file into this composer's tray, sent as one reply (§5.1.6). All of it is refused while that thread composer is editing ("Finish editing before sending attachments.").
- **Editing my reply (fixes UX-22):** Edit on a reply (context menu in the thread) puts **this** thread composer into edit mode. The edit accessory shows the original text, and submitting calls `submitEdit(messageID:text:)`. The main chat's draft and edit state are never touched, which matters because on Mac and iPad both composers are visible together.
- **Keys:** ⌘; focuses the thread composer when a thread inspector is open (M-KB-06). Esc in the thread composer closes the inspector or the detached window (M-THR-04); with an edit active, Esc cancels the edit first.
- **Threads list:** the header's Threads button (§4.7.2) opens any of the chat's 8 most recently answered threads, newest first; the pick also scrolls the timeline to its root.
- **Semantics kept (M-THR-06):** `openThread(for:)` only when `canStartThread`; same root → refocus only; a different root → nil, then the new root on the next runloop (forces teardown); `selectedThreadRootMessageID` is global — the inspector hides in other chats and reappears on return; flat threads; opening a thread resigns the main composer (iOS, kept) and the thread composer auto-focuses on appear (kept); dismissing the thread discards an in-progress thread recording (kept). Opening a thread — inline or detached — also clears its reply notice (§4.7.6 "Thread-reply banner"), and a reply arriving while the thread is on screen in an active app records none.
- **Detached window (M-WIN-01):** single-instance `Window("Thread")`, the same `TaoThreadView` without ⧉, title "Thread — <name>", and the empty state `ContentUnavailableView("No Thread Selected", systemImage: "bubble.left.and.bubble.right", description: Text("Open a thread from a chat to show it here."))` (kept; still reachable from Window › Thread). Opening another replaces the content (kept); the inline panel closes on detach (kept); `openWindow(id:)` is dispatched async after the model update (kept). **Fix:** the window view's `.onDisappear` calls `closeDetachedThreadWindow()`, so the red close button no longer leaves a stale root (M-WIN-01 BUG). The window accepts drops, ⌘V and Edit › Paste into its composer (new; see Thread composer above), through its own key-monitor instance scoped to the Thread window (§5.1.3).

### 4.12 Audio playback — one player at a time (G-25, M-AUD-05, I-AUD-04)

- **One model-owned player:** `model.playback`, a separate `Tao[IOS]AudioPlaybackController` `ObservableObject`, so 10 Hz progress never re-renders the app or the keyboard. Starting any playback stops the current one (a bubble, Mac incoming auto-play, iOS walkie auto-play). **Changed** on iOS from "several players at once".
- **When bubble playback stops:** the controller records the source of each playback (`.bubble(messageID)` or `.autoPlay`). A voice row's `.onDisappear` calls `playback.stopIfPlaying(messageID:)`, which stops only bubble-started playback of that message. So playback stops when its bubble scrolls out of view or the chat changes — the kept Mac behaviour (M-AUD-01 "scrolling away / switching chats stops playback"), now also on iOS (**Changed** from "keeps playing after leaving the chat", which left no way to stop it). There is no Now Playing capsule (it would extend G-25 beyond "one at a time"; §9).
- Mac incoming auto-play in every chat (M-AUD-05) is **kept**, routed through the controller so that a manual play stops it and it never overlaps another player. A bot's quiet note is not auto-played (§4.8.13). The output device is the Settings speaker (`selectedAudioOutputDeviceID`, kept).
- **Stop (both platforms; a later fix).** The redesign kept auto-play "with no indicator and no stop control", and the launch poll showed why that cannot stand: the app opened and read out yesterday's voice message with nothing to click. An arrival that is sounding now has controls, and `playAutomatically` takes the note's `messageID` so its own bubble takes part:
  - **Mac:** while `playback.isAutoPlaying` (`source == .autoPlay && isPlaying`) a glass capsule sits above the timeline — first in the top stack, above the pinned bar (§4.7.3) — or at the top of the empty detail when no chat is chosen: `waveform` (variable-colour, static under Reduce Motion), "Voice message · Playing a voice message from <name>", elapsed / duration, and **Stop** (`TaoIncomingAudioBar`, `stopIncomingAudio()` → `stopAutoPlay()`). **Esc** does the same in either window, before the composer sees it (§5.1.2). The note's bubble shows the pause button and the progress like a note the row started, and its button **pauses** the arrival instead of restarting it (`toggle` asks *which note* is playing, not who started it; ownership stays `.autoPlay`, so the row scrolling away still does not stop it). `stopAutoPlay()` leaves a note a bubble started alone — that one has its own pause button.
  - **iOS (Talk cover):** while `model.isSpeaking` (the synthesizer's delegate, `TaoIOSSpeechObserver`, one boolean on the main actor) or the cover's auto-play plays, the status line shows "Reading <name>'s reply…" / "Playing <name>'s voice message… 0:04" with a glass **Stop** button (`TaoIOSWalkieOutputLine`, `stopWalkieTalkieOutput()`), and **Close** also silences the sentence in progress (`leaveWalkieTalkie` calls it). Bubble playback is not the cover's and is left alone (§4.19).
- iOS walkie auto-play (I-AUD-04) is routed through the controller with source `.autoPlay`. Walkie **TTS stays on the model's existing `AVSpeechSynthesizer`**; the controller calls `speechSynthesizer.stopSpeaking(at: .immediate)` before it starts a playback, and the model calls `playback.stop()` before it speaks.
- What the cover does with one incoming message is the pure `TaoIOSModel.walkieResponse(for:isWalkieActive:)`: its voice note is played, its text is spoken (parsed, so the `:::` keyboard markup is never read aloud), and **a streaming row says nothing** — nor does a quiet row (§4.8.13). A streamed answer anchors an empty bubble and grows by deltas, so `.streamDone` is what speaks it — once, complete. History replay never speaks (BUG: before this, a bot that streamed its reply — the LLM bot's text answers — was silent in Talk).
- Only a **genuine arrival** is played or spoken. Two inbox polls can be in flight at once — the loop and the one a send kicks off — and the broker hands the same pending row to both until one acks it, so an arrival used to be processed twice: two read receipts, two transcription passes, and a voice note restarted from the top, which sounded like a message cut off half-way (BUG, both clients). `appendMessage` now reports whether it appended, and `pollInboxOnceSingleFlight` keeps a second caller waiting for the poll already running.
- A voice note that is **already playing** keeps the floor: text that arrives while the cover plays one is not spoken, because speaking stops playback first (§4.12) and a bot that sends the same answer twice — a note and the same words as text — cut its own note off mid-sentence (BUG). A newer note still replaces the one playing.
- The **voice** is chosen from the language of the text (`NLLanguageRecognizer.dominantLanguage`), not from the phone's: with `Locale.current` a Russian answer on an English phone began in the English voice and iOS switched part-way through the sentence. The phone's own voice stays the fallback, for text too short to recognise or a language with no voice installed.
- **iOS `AVAudioSession` (decided):** while the walkie cover is open or a recorder exists, the session stays in today's recording configuration (`.playAndRecord`, mode `.voiceChat`, `.defaultToSpeaker`, Bluetooth HFP), and the controller plays through it — walkie auto-play therefore never switches categories. Otherwise the controller sets `.playback` (mode `.spokenAudio`) before it plays and leaves it; `beginAudioRecording` sets `.playAndRecord` as today.
- `clearLocalHistory` calls `playback.stop()` (kept semantics for auto-play players).

### 4.13 Reactions (M-REACT-01/02, I-REACT-01/02, G-36)

- **Quick set = the existing 8** 👍 ❤️ 😂 🎉 🔥 😮 😢 🙏 (the kept `TaoReactionEmoji.choices` / `TaoIOSReactionEmoji.choices`, same order). Toggle semantics are kept: choosing one I already used removes it, and several emoji per account are allowed (the model stores `[emoji: Set<accountID>]`). A message needs a `targetMessageID`; otherwise the reaction controls are hidden.
- **Where the quick set appears (the G-36 quick reaction bar):**
  1. **Long-press (iOS) / right-click (Mac): the first row of every bubble context menu** — `ControlGroup { ForEach(choices) { Toggle(isOn: reacted(emoji)) { Text(emoji) } } }.controlGroupStyle(.palette)` (iOS 17 / macOS 14). **The Mac builds a palette's cells from images only** — a `Text` label is dropped and the row came out as one empty cell — so there each emoji is drawn into a coloured, non-template `NSImage` once (`TaoEmojiMenuImage`, 16 pt) and the toggle's label is `Image(nsImage:)` with the emoji as its accessibility label. This is the default on all platforms and it **replaces** the "React" submenu (M-REACT-02 / I-REACT-01 **Changed**: same 8 emoji, same toggle, one level up). **Decided fallback:** the acceptance screenshots `ios-18-context-menu` (iOS 18 and 26) and `mac-07-context-menu` must show all 8 emoji as tappable cells; on a platform where they do not, that platform ships today's **"React" submenu** (`face.smiling`, the 8 emoji with a checkmark on mine) instead. The choice is one compile-time constant per platform, `Tao[IOS]ReactionMenuStyle.current`, set by that check — not left to taste.
  2. **Hover (Mac; iPad with a pointer): the quick-reaction popover** from the hover bar's `face.smiling` button (§4.8.7), ≥ 44 pt targets (Mac 28). Content: a capsule of the 8 emoji, 40 pt glyph cells, with mine on an `accentFill` @ 14 % circle. Selecting one toggles it, plays `.selection` (iPad) and dismisses. State: a list-level `@State var reactingMessageID: UUID?`; each hover button attaches `.popover(isPresented: Binding(get: { reactingMessageID == message.id }, set: { if !$0 { reactingMessageID = nil } }))` (a per-bubble derived binding — `UUID` is not `Identifiable`, so `popover(item:)` is not used), so only one popover is ever presented. iPad adds `.presentationCompactAdaptation(.popover)`. iPhone has no popover: the long-press palette is its quick bar, and double-tap keeps opening the thread (I-BUB-04 kept).
- **Chips** under the bubble (§4.8): capsules 26 pt (Mac 22) holding the emoji (`.callout`) and the count when ≥ 2, laid out by the kept `FlowLayout` (Mac) / `TaoIOSFlowLayout` (iOS) with spacing 4. Mine = `reactionChipMineFill` + `reactionChipMineStroke`; others = `reactionChipFill`. **Order (Changed, UX-25):** count desc → quick-set order → emoji string (arbitrary bot emoji render as text). **Tap toggles my reaction** (M-REACT-01 / I-REACT-02 kept; works inside threads and the detached window).
- **Who reacted (G-36):** iOS long-press on a chip → a context menu headed "❤️ Reactions" with rows *You* / *Mom* (avatar + name, disabled items) and **Remove My Reaction** / **Add ❤️**. Mac: hover `.help("You and Mom reacted with ❤️")` and a right-click menu listing the same rows. Data from `reactionSummary(for:)` (§7).
- A11y: each chip is a button labelled "Heart, you and Mom" with the hint "Double-tap to remove your reaction" / "…to add your reaction". Failures → toast "Reaction failed: …" (kept string; optimistic, no rollback — unchanged model).

### 4.14 Context menus (exact items)

Item order is identical on every platform (principle 9). Hidden items leave no gaps. Destructive items come last with `role: .destructive`.

**Image items rule (both platforms).** A bubble-level menu cannot know which inline image was pressed, so: **Copy Image** copies the message's image attachment, or — when there is no attachment — its **only** inline markdown image; **Copy Link** appears when the message's only image is an inline http(s) image. When a message shows two or more images, both items are hidden from the bubble menu; each image's own viewer (iOS ⋯ menu, §4.20) or Quick Look (Mac) offers copy and share for that image.

**Link items (all platforms).** A message whose text has a link adds, after Copy Link's place (#5), **Copy Link** for the text's first link when #5 is not already shown, **Open in Browser** (`safari`, `link_open_browser`) and, for a YouTube link, **Watch in TaoS** (`play.rectangle`, `youtube_watch`) while `youtube_in_app` is on. They are shown in every chat, groups and We included.

**Share and temp files (both platforms).** Share… and the file actions are plain `Button`s, not `ShareLink`s: the action awaits `model.temporaryFileURL(for:)`, which writes the file once per content hash in a detached task (off the main actor) and returns the cached URL on later calls (§7 G-23), and then presents the share UI. Nothing is written while a menu or a bubble is merely built.

#### 4.14.1 Message bubble — iOS/iPadOS (`contextMenu(menuItems:preview:)`; preview = the bubble alone, with `.contentShape(.contextMenuPreview, TaoUIBubbleShape(tail:))` inside `#if os(iOS)`)

| # | Item | Symbol | Shown when |
|---|---|---|---|
| 0 | Palette 👍 ❤️ 😂 🎉 🔥 😮 😢 🙏 (or the "React" submenu where the §4.13 check selects it) | — / `face.smiling` | `targetMessageID != nil` |
| 1 | Reply in Thread | `arrowshape.turn.up.left` | `canStartThread` and the message is a root |
| 1a | Forward… | `arrowshape.turn.up.forward` | `canForward`: not streaming, and text or an attachment to copy (G-21) |
| 2 | Copy | `doc.on.doc` | parsed visible text non-empty (copies `parsedMessage.text` with `:::` lines stripped — kept I-REACT-04) |
| 3 | Select Text | `text.cursor` | parsed text non-empty |
| 4 | Copy Album / Copy Video / Copy Image | `doc.on.clipboard` | several photos and videos / one video / per the image items rule ([client.md](client.md) "Copy and paste of photos and videos") |
| 5 | Copy Link | `link` | per the image items rule |
| 6 | Copy Transcript | `doc.on.doc` | voice note with a transcript |
| 7 | Copy Code | `doc.on.doc` | message contains a fenced code block |
| 8 | Edit | `pencil` | mine, `targetMessageID` present, not streaming, **text non-empty** (hidden for voice/file-only, UX-24) |
| — | divider | | |
| 9 | Pin / Unpin | `pin` / `pin.slash` | has a target id (**Changed**: hidden for id-less pending messages, UX-24) — also offered on thread replies (kept I-PIN-02) |
| — | divider | | |
| 10 | Share… | `square.and.arrow.up` | any attachment. Presents the kept `TaoIOSActivityView` (`UIActivityViewController`) as a sheet — **not** a `ShareLink`, which cannot host a custom activity. Items: files/videos/voice → `[temp-file URL]`; images → `[http(s) source URL?, UIImage]` with the kept custom **`TaoIOSCopyImageActivity`** "Copy Image" (`TaoS.copyImage`) in `applicationActivities` (I-ATT-03 kept); the system sheet also offers Save Image and Save to Files |
| 11 | Save to Photos | `photo.badge.arrow.down` | image (`saveImageToPhotos`, add-only access) |
| — | divider | | |
| 12 | Delete… | `trash` (destructive) | the broker lists `message-delete` and the message has a target id; in a direct chat or Saved Messages any message, in We only mine → §4.14.8 |

**A long message's preview is its beginning.** iOS puts the menu under the preview, so a bubble taller than 240 pt (360 pt with a photo or video) is previewed at its own width, cut to that height and fading into the bubble's fill; otherwise the preview fills the screen and Copy lies below its edge. A bubble that is only photos or videos is never cut.

Long-pressing an **image** shows this message menu (with Share / Save / Copy Image) instead of jumping straight to the share sheet (I-ATT-03 **Changed** for the gesture, UX-21; the share sheet with its "Copy Image" activity is one tap further, under Share…). The same menu appears on bubbles inside the thread sheet, where Edit targets the thread composer.

#### 4.14.2 Message bubble — macOS (`.contextMenu`, right-click / ⌃-click; the hover actions' `ellipsis` opens the same list)

Six groups, in this order, with a divider only between two groups that both have items (**Changed** 2026-11: Pin joined the copy group, Report… and Delete… share the last one, Translate and Extract Tasks went into an AI submenu, the link items into a Link submenu).

| # | Item | Symbol | Shown when |
|---|---|---|---|
| 0 | Palette (8 emoji, drawn as images on the Mac, §4.13) (or the "React" submenu where the §4.13 check selects it) | — | target id |
| — | divider | | |
| 1 | Reply / Reply in Thread, the chat's default first | `arrowshape.turn.up.left` / `bubble.left.and.bubble.right` | `canReply` / `canStartThread`, root |
| 2 | Open Thread in New Window | `rectangle.on.rectangle` | `canStartThread`, root, **and the thread has replies** (**Changed**: an empty thread in a window of its own is nothing to look at) |
| 2a | Forward… | `arrowshape.turn.up.forward` | `canForward`: not streaming, and text or an attachment to copy (G-21) |
| — | divider | | |
| 3 | Copy | `doc.on.doc` | parsed text non-empty (**Changed** from raw text incl. `:::` markup, UX-23 / M-REACT-04; menu title "Copy" instead of "Copy Text") |
| 4 | Copy Album / Copy Video / Copy Image | `doc.on.clipboard` | several photos and videos / one video / per the image items rule ([client.md](client.md) "Copy and paste of photos and videos") |
| 5 | Link › — Copy Link · Open in Browser · Watch in TaoS | `link` | Copy Link per the image items rule, else for the text's first link; Open in Browser for that link; Watch in TaoS for a YouTube link with the in-app player on. A single item is shown as itself, not as a submenu |
| 6 | Copy Transcript | `doc.on.doc` | voice with transcript |
| 7 | Copy Code | `doc.on.doc` | fenced code block |
| 8 | Edit | `pencil` | mine, target id, not streaming, text non-empty |
| 9 | Pin / Unpin | `pin` / `pin.slash` | target id, not We |
| — | divider | | |
| 10 | Quick Look | `eye` | image / file / video |
| 11 | Open | `arrow.up.right.square` | file / video / image (temp file → `NSWorkspace.shared.open`; **Changed** from "Open With Default App", Finder's word) |
| 12 | Save… | `square.and.arrow.down` | attachment (NSSavePanel; read-write entitlement §7.0) |
| 13 | Share… | `square.and.arrow.up` | attachment / image → `NSSharingServicePicker` anchored at the **bubble** (not the window centre): each bubble has a zero-size `TaoSharingAnchor` (`NSViewRepresentable` in its `.background`, filling the bubble) that hands its `NSView` to the kept `TaoImageSharePresenter`, which gains the overload `present(items:relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)`. Items: `[source NSURL?, NSImage]` for images (kept), `[temp-file URL]` for files. It stays a button rather than a `ShareLink` submenu: the file is fetched and decrypted only once the user asks |
| — | divider | | |
| 14 | AI › — Translate · Extract Tasks | `sparkles` (`character.bubble`, `checklist`) | text non-empty, main chat only (below) |
| — | divider | | |
| 15 | Report… | `exclamationmark.bubble` | others' messages only (§4.22.4) |
| 16 | Delete… | `trash` (destructive, last) | as iOS item 12 → §4.14.8 |

**Windows** has Copy (parsed visible text) and Copy Code (every fenced block, an empty line between) after the reply items, and Retry on a message that was not sent (docs/client.md "Inbox And Outgoing Messages"). A right click on text with a selection keeps the text's own Copy.

The image area's menu no longer replaces the message menu (merged; M-ATT-02 **Changed**). The kept **click-and-hold ≥ 0.45 s** on an image still opens `NSSharingServicePicker`, now anchored at that image through the same `TaoSharingAnchor`. Thread bubbles (inspector and detached window) get this menu too, minus items 1–2 for replies (new; UX-22).

**AI actions (main chat only).** Text-message menus also offer **Translate** and **Extract Tasks** (on the Mac in the **AI** submenu, item 14); the same actions are available to accessibility users. Each opens a confirmation/result sheet showing the selected plaintext and a clear disclosure before any request is sent. **Send to AI** sends only that message plus the operation-specific prompt to the signed `/v1/ai/complete` endpoint; it is not stored as chat history. The result is selectable and can be copied. Translate targets the device language; task extraction returns a concise checklist and must not invent dates. Threads and attachment-only messages do not offer these actions. Both actions require an internet connection and the server's `ai-gateway` capability. The text is sent in plaintext to the server and OpenRouter, outside end-to-end encryption.

#### 4.14.3 Chat row (iOS long-press with the mini-chat preview; Mac right-click)
Pin Chat / Unpin Chat (`pin` / `pin.slash`) · Mark as Unread / Mark as Read (`message.badge` / `checkmark.message`) · **Mute** (`bell.slash`, a submenu: For an hour, Until morning, Forever) or, in a muted chat, **Unmute** (`bell`, at once) · Contact Info (`info.circle`) · Talk (`person.wave.2.fill`, iOS) · divider · **Remove Contact…** (`trash`, destructive).

Mute shows only when the broker lists `chat-mute`, and never on Saved Messages, the Server feed or a technical account. We and groups have it. The iPhone's swipe actions have no Mute.

#### 4.14.4 Contact row (Contacts directory)
Message (`bubble.left`) · Contact Info (`info.circle`) · Pin Chat / Unpin Chat (`pin`) · Talk (`person.wave.2.fill`, iOS) · divider · **Remove Contact…** (`trash`).

#### 4.14.5 Pinned bar
Unpin (`pin.slash`) · Show All Pinned Messages (`list.bullet`).

#### 4.14.6 Remove-contact confirmation (M-CONT-05, I-CONT-01 — copy kept verbatim)
`confirmationDialog("Remove \(name)?", isPresented:, titleVisibility: .visible)`, message "The contact and this chat are removed from every device signed into your account. Messages already stored on the server are kept, so re-adding the contact restores the chat.", buttons **Remove** (destructive) / **Cancel**. The pending contact is held in `@State contactPendingRemoval` with a derived `isPresented` (kept). Reachable from: the chat row menu, the iOS trailing swipe, the contact row menu, Contact Info and the Mac Chat menu. Failure → error toast "Removing <name> failed: …" (restore semantics unchanged); success → success toast "Removed <name>." — both models already write that string (`status = "Removed \(contact.displayName)."`, CV:3916 / IV:3957); the call sites switch to `report(…)` (§7 G-17). If the removed chat was open: iPhone pops to Chats; iPad and Mac show No Chat Selected and clear the inline and detached thread (kept). The Mac no longer selects the first contact after removal (**Changed**, G-29): `purgeContactLocally` sets `selectedContactID = nil` instead of `contacts.first?.id` (CV:3945) and its failure-restore re-selects the removed contact (§7 G-29).

#### 4.14.7 Reaction chip
iOS long-press / Mac right-click: header "<emoji> Reactions", reactor rows (disabled), **Remove My Reaction** / **Add <emoji>**.

#### 4.14.8 Delete-message confirmation
`confirmationDialog("Delete message?", titleVisibility: .visible)` with the message "It will be deleted for you and <name> on every device." (<name> = the contact's name; Saved Messages: "It will be deleted on all your devices."; We: "It will be deleted for everyone in We."), buttons **Delete** (destructive) / **Cancel**. A thread root with replies asks `"Delete thread?"` instead, with "This message and its N replies will be deleted for you and <name> on every device." (Saved Messages: "…on all your devices."; We: "…for everyone in We."): the whole thread goes. There is no "delete for me". The bubble goes at once (no spinner); a failure to reach the broker leaves the deletion in the outbox and is retried, never undone. The Mac also deletes the selected message with ⌫ through the same dialog. Windows, Android and the web client use their platform's confirmation with the same text.

### 4.15 Contact Info (G-16)

```
iPhone (pushed)                                   iPad / Mac (inspector column)
┌──────────────────────────────────────┐   ┌─────────────────────────────────┐
│ ‹ Mom                                │   │ Contact Info                 ✕  │
│██████████████████████████████████████│   │ ┌─────────────────────────────┐ │
│███ hero: square, edge to edge ███████│   │ │ hero: square, panel width,  │ │
│██████████████████████████████████████│   │ │ ≤ 420, continuous corners   │ │
│                                      │   │ └─────────────────────────────┘ │
│                 Mom                  │   │              Mom                │
│                Person                │   │         Bot · online            │
│  ┌──────────┐ ┌──────────┐ ┌───────┐ │   │ [🗣 Talk] [📌 Pin] [✉︎ Unread]   │  (Talk iPad only)
│  │ 🗣 Talk   │ │ 📌 Pin   │ │ ✉︎ Mark│ │   ├─────────────────────────────────┤
│  │          │ │   Chat   │ │ Unread│ │   │ ACCOUNT ID                      │
│  └──────────┘ └──────────┘ └───────┘ │   │ 7Hq2Lm…A1bCdE              ⧉    │
│ ACCOUNT ID                           │   │ SECURITY                        │
│ 7Hq2Lm…A1bCdE                  ⧉     │   │ 🔑 3F2A 9C01 7B44 E0D2          │
│ SECURITY                             │   │    11AF 0C9E 44D0 A7B3          │
│ 🔑 Key fingerprint                   │   │ Compare with Mom's device …     │
│ 3F2A 9C01 7B44 E0D2                  │   │ ABOUT BOTS (bots only)          │
│ 11AF 0C9E 44D0 A7B3                  │   │ OTHER APPS (bots only)     [◯]  │
│ Compare this with the fingerprint on │   │ PINNED MESSAGES (3)             │
│ Mom's device (Settings › Account).   │   │ • Tickets for Saturday…       › │
│ PINNED MESSAGES                      │   │ [ Media | Files | Voice ]       │
│ Tickets for Saturday…             ›  │   │ [▢][▢][▢]                       │
│ [ Media | Files | Voice ]            │   │ [▢][▢][▢]         See All ›     │
│ [▢][▢][▢][▢][▢][▢]      See All ›    │   ├─────────────────────────────────┤
│ Remove Contact…                      │   │ Remove Contact…                 │
└──────────────────────────────────────┘   └─────────────────────────────────┘
```
- **Header:** the **hero avatar** (`TaoUIHeroAvatar`): a square the width of the page — edge to edge on iPhone, the inspector's (or an iPad page's) width capped at 420 pt with continuous corners (`heroAvatarRadius`) on iPad and Mac — the photo aspect-filled, or the gradient with the initials scaled to it; the video avatar loops muted in it over the still (§2.2). The shape is the same for people and bots (the subtitle says which). Under it the name (`.title2.weight(.semibold)`) and the subtitle "Bot · online" / "Bot" / "Person" (unknown kind → "Contact"); a server-trusted bot's subtitle has 🤖 before it ("🤖 Bot · online", spoken "Server bot"). There is no rename (G-15 out of scope). Own-profile avatars (Settings, the profile editor) keep their sizes.
- **Actions.** iOS: always **three** 72 × 56 rounded buttons (`.taoGlassButtonStyle()`), each with an icon and a label: **Talk** (walkie, iOS only), **Pin Chat / Unpin Chat** (`setChatPinned`), and a third that depends on where Contact Info was opened — **Mark Unread / Mark Read** when it was opened from the chat (header tap, iPad ⓘ, chat-row menu), **Message** (`bubble.left`, `navigate(to: .chat(contactID:messageID: nil))`) when it was opened from the Contacts directory (the view receives `origin: .chat | .directory`). Mac: bordered buttons Pin Chat and Mark Unread (no Talk); Contact Info on the Mac always sits next to its chat, because the directory sheet's ⓘ first dismisses the sheet, selects the chat and then opens the inspector in info mode.
- **Account ID:** a copy row (the whole row is the button, middle truncation, `doc.on.doc`) that copies the contact's id. The row itself confirms by swapping its trailing glyph and label to "Copied ✓" for 2 s. The short id is shown in `.caption` monospaced.
- **Security (every contact):** `key.horizontal` "Key fingerprint" = `keyFingerprint(for:)`, 8 groups of 4 uppercase hex characters in two lines, monospaced and selectable. Footer: "Compare this with the fingerprint shown on <name>'s device in Settings › Account. If they match, you're talking to the right account." **No "end-to-end encrypted" claim is made anywhere** (R-02: contact kind is unreliable and server-trusted bots exist).
- **Safety code (every contact but Saved Messages; docs/client.md "Key pinning and the safety code"):** section "Safety code" above Security: the 60 digits of `safetyCode(for:)` as three monospaced lines of four groups of five, selectable; under them the Baukode of `safetyCodeLink(for:)` (`taos://safety-code/{own}/{contact}/{digits}`, up to 280 pt); the footer "Compare these digits with the ones <name> sees for you in their Contact Info — read them to each other or hold the devices side by side. If they match, nobody is between you."; then **Mark as Verified**, or, once marked, `checkmark.seal.fill` "Verified <date>" with **Unmark**. The mark is local to the device and goes with a new key. While a different key is held aside (`pendingKeys`), the section opens with `exclamationmark.shield.fill` "A different key for <name> arrived <date>. It is held aside and sending is paused; compare the code below, then accept it or keep the old key." and **Accept New Key**.
- **About Bots (contacts whose kind is `.bot`):** `cpu` + "This is an automated account. Whoever runs it can read and keep what you send it." This is a caution, not a trust claim. A server-trusted bot adds a second row, 🤖 + "This bot runs on the server, so the server's operator can read what you send it." Answering its secret request first asks **Send the secret?** — "This bot runs on the server, and the server's operator can read the secret. Send it anyway?" (Send / Cancel).
- **Other Apps (bots only; docs/protocol.md "Delegated Self-Sync"):** a switch "Show my messages from other apps here" (Mac `.toggleStyle(.switch)`, small) and the footnote "<name> can post what you write to it in the browser into this chat as your own messages." On appear (`.task(id: contact.id)`) the model asks `GET /v1/delegations` (`refreshSelfSyncDelegations()`); a failure keeps the last known state and writes `status` only (class I, "Delegations sync failed: …"). Turning it on sends `PUT /v1/delegations/{bot_account_id}` with `{"scope":"self-sync"}`, off sends `DELETE` (`setSelfSyncDelegation(_:enabled:)`). The switch flips at once and is disabled until the server answers; a failure flips it back and toasts "Other apps setting failed: …" (class A, scoped to the chat) with the server's error. A hermetic launch (demo, tests) flips it in memory and never reaches a server.
- **Pinned Messages:** a list of `pinPreview`s (newest `pinnedAt` first) → jump; iPhone pops back to the chat first.
- **Notifications** (`chat_notifications`, `bell` / `bell.slash`; under the three buttons, where the chat can be muted):
  a row with the state on the right — `notifications_on`, `mute_until` or `muted_forever` — which opens a menu of the three
  choices and, in a muted chat, Unmute. Under it the footer: `muted_by_admin` first when the server admin set the mute, then
  `mute_footer`, which is where the person learns that the server knows. `mute_until` shows the time when it is today or tomorrow
  before noon, else the date and the time, in the system's format. Group Info has the same row and footer as a section of its own.
  We has no page on the Apple clients (§4.17.1): its row menu is where it is muted.
- **Media / Files / Voice** (`sharedMedia(for:)`, `sharedFiles(for:)`, `voiceNotes(for:)`): a segmented `Picker`. Media is a 3-column square grid (first 6) of photos **and video messages** (a video tile is its poster with the play button and length), files are file chips, voice is voice rows that play in place. **See All** pushes `.sharedItems(contactID:kind:)` (iOS: onto `chatPath` or `contactsPath`; iPad: inside the inspector's own `NavigationStack`, §3.1) with the full grid or list. The Mac draws that page **in place**: the inspector's header turns into Back, the segment's title and Close, the page sits under it, and Back returns to the segments where See All was. A `NavigationStack` inside the Mac inspector hands its pushes to the window's split view — See All replaced the whole chat with the grid and the window's title with the app's (M1, as Group Info's member cards before H1, §4.17.2) — so no page of the Mac inspector is pushed, and `TaoInspectorPagesTests` presses See All and the member rows in a hosted window to keep it so. Tap media → viewer; tap a file → Quick Look. Empty sections read "No photos yet" and so on.
- **Share Contact…** (`person.crop.circle.badge.plus`, a plain row above Remove Contact…) opens the forward picker (§4.4.1) with We and Saved Messages among the targets; choosing a chat sends that chat a contact card (§4.9) at once and toasts "Sent <name>'s contact to <chat>.".
- **Remove Contact…** is a destructive row → §4.14.6.
- **States:** contact missing → the inspector closes / the pushed page pops.

### 4.16 Settings & profile (every current setting keeps a home)

#### 4.16.1 iOS/iPadOS — Settings (iPhone tab root; iPad sheet `.presentationSizing(.form)` with Done)

```
┌────────────────────────────────────────┐
│ Settings                               │
│ ┌────────────────────────────────────┐ │
│ │ (A 60)  Anna                     › │ │  → Edit Profile (push)
│ │         Edit name and photo        │ │
│ └────────────────────────────────────┘ │
│ (square.on.circle)        My Baukode          ›  │  → Share My Contact (push)
│ (person.badge.plus) Add Contact        │  → Add Contact sheet
│ APPEARANCE                             │
│ [ Light | Dark | System ]              │  §2.10 mode, segmented
│ (eyedropper) Custom colours       On › │  → the custom colours page (push, §2.10)
│ (paintpalette) Theme   Catppuccin · Mocha › │  → the theme grid (push)
│ CHATS                                  │
│ Link Previews                    [on]  │  account-wide (docs/client.md "Account settings")
│ Play YouTube in TaoS             [on]  │  footers: settings_link_previews_footer, …_youtube_…
│ AUDIO                                  │
│ Speech language         English (US)›  │  Picker(.navigationLink) (kept label)
│ Language used to transcribe voice …    │  footnote (verbatim)
│ NOTIFICATIONS                          │
│ Notifications            Allowed    ›  │  opens system settings
│ ACCOUNT                                │
│ Account ID          7Hq2…A1bC      ⧉   │
│ Device ID           9F3A…              │  read-only (kept)
│ Your Key Fingerprint               ›   │
│ Transfer to Another Device         ›   │
│ Use an Existing Account…           ›   │
│ ADVANCED                               │
│ Server Info                        ›   │
│ Connection & Activity              ›   │
│ Storage                            ›   │
│        ( ensō 24 )  TaoS 1.4    │
└────────────────────────────────────────┘
```
- `NavigationStack(path: model.settingsPath binding) { Form { … } }` with `navigationDestination(for: TaoIOSSettingsDestination.self)` (§7 G-29: `.profile`, `.myQRCode`, `.account`, `.keyFingerprint`, `.transfer`, `.useExistingAccount`, `.serverInfo`, `.connection`, `.storage`). On iPad there is a **Done** button (`.confirmationAction`); on iPhone, being a tab, there is no Done.
- **Edit Profile (G-14, R-04):** avatar 96 with `PhotosPicker` "Choose Photo" / "Remove Photo" (png/jpeg/gif/webp/heic/heif, ≤ 4 MB, validated as on the Mac: size, decodability, MIME) and a Name `TextField`. **Save** (`.confirmationAction`) → `updateProfile(name:avatar:)` → one PUT + IAM to people. Toast "Profile saved." / "Profile shared." / "Profile update failed: …". This replaces the hard-wired `UIDevice.current.name`, so iOS stops renaming accounts shared with a Mac (UX-65).
- **Appearance (§2.10):** the mode segmented inline; **Custom colours** (value On / Off) pushes `.customColours` (§2.10 "Custom colours"); **Theme** (value: the theme, with its dark variant when it has several) pushes `.appearance`: the mode again and the grid of theme cards with their dark-variant chips. Kept on the device.
- **Audio › Speech language (I-SET-02):** the same Picker with its kept label "Speech language" and footnote "Language used to transcribe voice notes on this device before sending." The section is named **Audio**, like the Mac tab that holds the same picker (principle 9; was "Voice Transcription"). The "never write the bound value inside its own `onChange`" rule and equality gating are kept.
- **Notifications:** read-only authorization state ("Allowed" / "Off" / "Not Requested Yet") from `UNUserNotificationCenter.getNotificationSettings`; tap → `UIApplication.openNotificationSettingsURLString`.
- **Account:** Account ID copy row (`TaoIOSCopyableAccountIDRow` kept: whole-row hit area, a11y "Copy Account ID", disabled without an account; `copyAccountID()`, whose "Account ID copied." is confirmed on the row as "Copied ✓" for 2 s and logged in Activity), Device ID (read-only, kept), **Your Key Fingerprint** (push `.keyFingerprint`: own fingerprint large and selectable, with "Show this to the person you are talking to; it should match what their Contact Info shows for you."), **Transfer to Another Device** (§4.18), **Use an Existing Account…** (§4.18).
- **Advanced › Storage (I-SET-03, Moved):** push page with **Clear Local History…** (disabled when `!hasLocalHistory`) + the footnote "\(localHistoryMessageCount.formatted()) messages cached on this \(UIDevice.current.localizedModel)." Dialog "Clear local history?" / "This removes cached messages on this \(UIDevice.current.localizedModel). Server history is not deleted." → **Clear Local History** (destructive) / **Cancel**. **Changed**: "iPhone" becomes the real device model (fixes "iPhone" on iPad, UX-78). The model call is unchanged. Same place as the Mac (Settings › Advanced › Storage, principle 9).
- **Advanced:** Server Info (§4.17); **Connection & Activity** (§4.21): first row the current `status` text, then connection, sync phase, push status (`pushNotificationStatus`, newly visible), server URL (read-only, as today), device id, app version/build, and the Activity log with Copy All; Storage (above).

#### 4.16.2 macOS `Settings` scene (tabs General · Appearance · Audio · Account · Advanced; `.formStyle(.grouped)`)

**Window size (decided):** every tab's content has a fixed width of 600 pt and its natural height; the Settings window takes the selected tab's height (SwiftUI's default for the `Settings` scene) and is **not** user-resizable. A tab taller than 720 pt caps at 720 and its grouped `Form` scrolls. (Today: fixed 620 × 520.)

```
[ General ]  [ Audio ]  [ Account ]  [ Advanced ]
General:  CHATS        [✓] Link Previews   [✓] Play YouTube in TaoS   (footers as on iOS; "Applies to all your devices.")
          PROFILE      (avatar 64) Choose Photo or Video… · Remove Photo  (drop an image or a movie on the avatar;
                       a movie becomes a looping video avatar, published as still + video)
                       Display name [ Anna        ]  (commits on Return / focus loss)   [Share Profile Now]
          NOTIFICATIONS Status: Allowed   [Open Notification Settings…]
          UPDATES      Version 1.0 (20261111120000)   [✓] Automatically check for updates
                       [✓] Automatically download and install updates   [Check for Updates…]
                       (a build without an update feed: only the version and "This build does not update itself.")
Appearance: MODE [ Light | Dark | System ]   CUSTOM COLOURS  [switch] Use custom colours, and when on: Based on ·
                       Use another theme…, Editing [ Light look | Dark look ], the preview, the seven colours (§2.10)
            THEME  the grid of theme cards (§2.10), dark-variant chips under a theme
                       that has several; "Kept on this device only."
Audio:    Microphone [System Default ▾]  Speaker [System Default ▾]  Speech language [English (US) ▾]
          [Reload Audio Devices]   ● Recording (red, while recording)
Account:  IDENTITY     Account ID 7Hq2Lm…A1bCdE ⧉ (whole row copies)  Device ID  Signing key  Encryption key  Your key fingerprint
                       [New Device ID]      (kept, no confirmation; Create New Account is gone, §4.22.1)
          TRANSFER TO ANOTHER DEVICE  ⚠ Export this account as a QR code without a password. Anyone who scans it can copy this TaoS account.
                       [Export Account Code] → the owner check (§4.22.11) → QR 220 on a white card (a11y "Account transfer code")
          USE AN EXISTING ACCOUNT  [Import Account Code from Photos…]  [Import Account Code File…]
Advanced: SERVER       Server: chat.example.org ⧉  (read-only since 2026-11, §4.22.1)   Device label [ Anna's MacBook Pro ]
                       [Register Account]  [Register Device]
          SERVER INFO  (TaoServerInfoSettingsView rows, [Refresh])
          STORAGE      1,234 messages cached   [Clear Local History…]
          CONNECTION & ACTIVITY  Status: Ready.   Push: APNs token received.   Activity (last 100) [Copy All]
```
- Every `fileImporter` (avatar, Baukode import) stays on **its own subview**, because stacked importers break (M-SET-01). Bindings stay live to the model (kept).
- **Display name (M-SET-02 changed):** a local field that persists and broadcasts **once** via `commitProfile(name:)` on Return or focus loss, not on every keystroke with an 800 ms debounce (UX-63; the G-14 gap entry's `commitProfile`). Choose Photo / Remove Photo keep `attachProfileAvatar(from:)` / `clearProfileAvatar()` with the kept statuses, now shown as toasts. **Share Profile Now** → `broadcastProfileToRoster()`.
- **Notifications:** the authorization state from `UNUserNotificationCenter.getNotificationSettings`; **Open Notification Settings…** → `NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier!)")!)`, falling back to `x-apple.systempreferences:` when `open` returns false.
- **Updates (Developer ID builds, readme "Updates (macOS)"):** Sparkle's own settings — both switches on by default, the second one disabled while the first is off; **Check for Updates…** (also in the app menu under About TaoS) checks at once and shows Sparkle's standard windows. A build without a feed and token shows neither switch nor menu item.
- **Server and Device label:** the server is read-only (§4.22.1; it comes from an invitation or a transfer and follows the broker's `public_url`); `deviceLabel` keeps its live binding (saved on change).
- **New Device ID** keeps today's behaviour and title, without confirmation; **Create New Account** is gone (§4.22.1) (UX-61 confirmations are deferred with N-05, §9). **Import** asks first when it would replace another account, bring other keys or move the account to another server (§4.18).
- **Transfer code:** **Export Account Code** creates and shows it on a white card (a Baukode, §4.22.15; the QR code of §4.18 on an older broker) with the a11y label "Account transfer code"; it is hidden ten minutes after it was made (§4.18).
- A contact-bundle Baukode chosen under "Use an Existing Account" keeps today's behaviour exactly (fills `contactBundleDraft`, status "Contact bundle loaded. Add the bundle from Contacts."), now also shown as an info toast in the Settings window (M-SET-10).
- The Clear-history dialog copy stays "This removes cached messages on this Mac. Server history is not deleted." (kept).
- **Connection & Activity** is the same room as on iOS (principle 9; today the status is plain text at the bottom of General, M-SET-05): current `status`, sync phase, `pushNotificationStatus`, and the Activity log with Copy All.

#### 4.16.3 Where every existing setting lives

| Setting / action (today) | macOS (new home) | iOS (new home) |
|---|---|---|
| Light / Dark / System, colour theme (new, §2.10) | Settings › Appearance | Settings › Appearance (mode) › Theme (grid) |
| Custom colours (§2.10, Apple only for now) | Settings › Appearance › Custom colours (group) | Settings › Appearance › Custom colours (page) |
| Link Previews, Play YouTube in TaoS (new, account-wide, §4.9.1) | Settings › General › Chats | Settings › Chats (Android: Settings › Chats) |
| Display name | Settings › General (me-bar avatar opens it; No Chat Selected "Edit Profile…") | Settings › Edit Profile; onboarding ③ (new on iOS) |
| Avatar choose / remove | Settings › General | Settings › Edit Profile; onboarding ③ (new) |
| Share Profile | Settings › General "Share Profile Now" | automatic on Save |
| Server URL | Settings › Advanced › Server, read-only (§4.22.1) | read-only in Server Info / Connection & Activity (no editing, as today) |
| Device label | Settings › Advanced › Server | — (as today) |
| Register Account / Register Device | Settings › Advanced › Server | — (automatic, as today) |
| Clear Local History | Settings › Advanced › Storage | Settings › Advanced › Storage |
| Global status / push status | Settings › Advanced › Connection & Activity + Activity log + toasts | Settings › Advanced › Connection & Activity + toasts (push status newly visible) |
| Server info (all rows, Refresh) | Settings › Advanced › Server Info | Settings › Advanced › Server Info |
| Microphone / Speaker / Reload / Recording indicator | Settings › Audio (unchanged) | — (AVAudioSession, as today) |
| Speech language | Settings › Audio | Settings › Audio |
| Account ID copy | Settings › Account | Settings › Account |
| Device ID / signing key / encryption key | Settings › Account (keys only on the Mac, as today) | Device ID in Settings › Account (keys not shown, as today) |
| Own key fingerprint (new, for G-16 comparison) | Settings › Account | Settings › Account › Your Key Fingerprint |
| Create New Account | gone (§4.22.1): an invitation creates the account | gone (§4.22.1): ①a creates it from an invitation |
| New Device ID | Settings › Account › Identity (no confirmation, kept) | — (as today) |
| Export the transfer code | Settings › Account › Transfer | Settings › Account › Transfer to Another Device (the code on a white card; no share/save, as today) |
| Import transfer code (Photos / File / camera) | Settings › Account › Use an Existing Account | Settings › Account › Use an Existing Account (camera/Photos/Files); onboarding ② |
| Share My Contact | me-bar `square.on.circle`; directory row; File menu | Quick Actions; Settings; directory; empty states |
| Add Contact | sidebar toolbar; directory; File menu; empty states | Quick Actions; directory; Settings; empty states |

### 4.17 Server Info (M-SET-06, I-SET-05)

Content and behaviour are unchanged, only re-homed. A `Form` with the sections **Connection** (Server URL; Loading row, or a 2-line error), **Version** (Server, Version, Protocol, Server Time), **Accounts and Devices** (Accounts, Devices, Active Devices, Online Accounts, Online Devices, Push Tokens) and **Broker** (Subscriptions, Requested, Accepted, Revoked, Stored Messages, Pending Deliveries, Contact Bundles). Counts use `Int.formatted()`; on a broker that lists `signed-stats` they come from the signed `GET /v1/server-info/stats` (the public `server-info` has only zeros there, docs/protocol.md "Server stats"), and while that read fails the two count sections show "—" rather than zeros. **Refresh** (`arrow.clockwise`, disabled while loading; iOS toolbar, Mac section-header button). `.task(id: serverURL)` auto-loads; the view calls `TaoServerClient(serverURL:).serverInfo()` directly (unchanged, local `@State`, re-entrancy guard, failure clears info). iOS adds a **Push Notifications** row (`pushNotificationStatus`).

### 4.18 Account transfer (M-SET-09/10, I-SET-04, R-07; N-05 (a), UX-62)

[protocol.md "Account Transfer QR"](protocol.md#account-transfer-qr): a transfer payload moves the account for **ten minutes**, and a transfer that would change anything here **asks first**. Every transfer link and code — Settings, onboarding, the `taos://transfer-account` deep link — goes through one check (`TaoAccountTransfer.confirmation`; Android `taoTransferConfirmation`): a broken or expired payload, or a reissued account's without a key chain that holds, fails at once ("This transfer code has expired. Show a new one on the other device." / "This transfer code is from an older TaoS. Update TaoS on the other device and show a new code."); then an alert asks when the transfer would replace **another account** — **Replace this account?** "This transfer moves account <short id> on <host> to this device and replaces “<name>” here: its keys leave this device. Messages you sent from the old account stay on the server." —, bring **other keys for this account** — **Replace this account's keys?** "This transfer brings other keys for “<name>” on <host>. Replace the keys here only if you reissued them yourself on your other device." —, move it to **another server** — **Move this account to another server?** "This transfer moves “<name>” to <host>; it is on <current host> now. Continue only if you moved the account yourself." —, or when a **link** (opened, or pasted into onboarding) would set up an account on a device with **none** — **Use this account?** "This link sets up account <short id> on <host> on this device. Continue only if you made it yourself on your own device: whoever made it holds the account's keys." The first two have **Replace** (destructive), the last two **Continue**; all have **Cancel**. <name> is the account's name here, or its short id. Only a code read in the app (scanner, or a picture of one picked on the import page) on a device with no account, or the same account with the same keys on the same server, imports without a question. The Mac asks in the window it came from (the main window for a link, Settings for a scanned code); iOS asks from the topmost host once the scanner has gone; Android asks from the app's root, onboarding included.

- **Transfer to Another Device (export):** the explanation plus the warning "Export this account as a QR code without a password. Anyone who scans it can copy this TaoS account." (verbatim). **Export Account Code** (disabled without an account) → the owner check (§4.22.11) → `createTransferQR()` → on a broker without `transfer-v2` the v1 link's QR code (it is too long for a Baukode; with `transfer-v2` see §4.22.15) on a **white card** (220 pt, quiet zone, a11y "Account transfer code", new). No share or save on any client: the Mac's **Save QR…** was removed. Under the code: "This code works for ten minutes, then it is hidden. Export again for a new one." Ten minutes after it was made the code is hidden (`clearTransferQR()`, by a timer on the continuous clock and again when the page appears, so a sleeping Mac or a suspended iPhone does not show a dead one).
- **Use an Existing Account (import):** the explanation "The account is added to this device, next to the one you have here." (macOS, iOS; client.md "Several accounts") → Scan Baukode (iOS) / Photos / File (`scanAccountTransferQR()`, `chooseAccountTransferQRPhoto()`, `chooseAccountTransferQRFile()` on iOS; `readQRImportPhoto(_:)` / `readQRImportImage(from:)` on the Mac). On iOS the presentation host shows the scanner and pickers over the Settings sheet (iPad) or the Settings tab (iPhone) (§3.7). Replacing another account asks first (above).
- **Results, per platform (strings verbatim):**
  - **macOS:** "Account transferred." / "Account transferred. Roster ready." → success toast; "Account transferred. Roster sync failed: …" and "Transfer failed: …" → error toast; the retired-format message ("This is an old passphrase-protected key export. Use a transfer code instead.") → error toast.
  - **iOS:** "Key imported. Roster ready." → success toast (the roster stays on screen because contacts exist); "Transfer failed: …" → error toast; the retired-format message → error toast. **With zero local contacts** the model — unchanged — sets `didFinishOnboarding = false` and `onboardingStep = .keyImport` and writes "Key imported. Continue to choose a bundle." The root therefore swaps to onboarding: page ③ **Your Profile** (§4.1 rule: an account appeared), with the name pre-filled from `fetchOwnServerDisplayName()` and that status as its footnote, then ④ Add Your People. The Settings sheet or tab disappears with the root swap; this is the specified landing, not an error.
- **Deep link `taos://transfer-account`** goes through the same check: it always asks on a device with no account (**Use this account?**), and with one it imports at once only for the same account, keys and server; the result shows as the toast above (iOS: or the onboarding landing).
- **Export of a reissued account:** the payload carries the account's key chain; the client takes the one it holds, else fetches it from the broker first. Without one it shows no code and says "This account's key chain has not come from the server yet. Connect to the server and try again."

### 4.17.0 The Server feed (docs/client.md "System messages")

Behaviour is docs/client.md "System messages"; this is how it looks.

- **Icon** drawn in code, no asset: a circle in the secondary label colour with the SF Symbol
  `server.rack` (Android: Material `dns`) in white, about 50 % of the diameter. The same in
  the chat list, the header and notifications that show an icon.
- **Chat list:** one row titled with the server's `name` (from `GET /v1/server-info`; "TaoS"
  until it is read), its subtitle line "Server" before the preview; the preview is the last
  line's words. Placed by its last line's time; unread count like a chat's (local lines never
  count). In no People or Bots filter, never in Contacts. Its context menu has only **Mark as
  Read**.
- **Header:** the icon and the server's name, subtitle "Server"; no call, presence or Contact
  Info; a tap does nothing.
- **Timeline:** no bubbles. Each line is full-width text in the body style with its time in the
  caption colour on the right, grouped under date separators like a chat. A `security` line has
  `exclamationmark.shield.fill` (Android `gpp_maybe`) in the warning colour before its text and a
  faint warning-tinted background; `info` lines have none. A local line (the clock) uses
  `clock.badge.exclamationmark` (Android `schedule`). Long-press / right-click offers **Copy**
  only. A tap on a line about a chat (`chat.muted`, `chat.unmuted`) opens it when this device has it.
- **No composer:** the bottom of the screen is empty (safe-area padding only).

### 4.17.1 We, the server's shared chat

Behaviour is docs/client.md "We"; this is how it looks on every platform.

- **The We avatar** is drawn in code, no asset: a circle in the accent colour with the
  lowercase word "we" in white, semibold, at about 40 % of the diameter. It is the
  same in the chat list, the chat header and notifications that show an icon.
- **Chat list:** one row titled **We** with that avatar, placed by its last message
  like any chat and pinnable like any chat. Its preview names the author: "Anna:
  hello" (or "You: hello"). It appears in no People or Bots filter and never in the
  Contacts directory.
- **Chat header:** the We avatar and the name **We**, nothing else: no member count,
  presence, call or Contact Info. Tapping it does nothing.
- **Timeline:** incoming bubbles show the author's name in the caption colour above
  the first bubble of each run of that author's messages; runs break where the author
  changes. Outgoing bubbles look as in any chat. A tap on a name opens nothing.
- **Composer:** as in a direct chat — text, attachments, camera, voice — but no
  walkie. The message menu offers react, Reply in Thread, Copy, Forward…, Edit and
  Delete… (Edit and Delete… only on one's own messages); no Pin. Threads open as in a
  direct chat, their replies showing authors like the timeline. We is a target of
  the forward picker and of Share Contact….
- **Key changed (docs/client.md "Key pinning and the safety code"):** while a contact's offered key
  is held aside, the composer gives way to a footnote with `exclamationmark.shield.fill`: "<name>'s
  security key has changed. Sending is paused until you compare the safety code or accept the new
  key." and two small buttons, **Compare Safety Code** (opens Contact Info) and **Accept New Key**.
  Every send path refuses meanwhile (`isSendingPausedByKeyChange`), including forwards, voice,
  button replies and IAMs; receiving goes on under the pinned signing key.
- **Not in We:** the composer gives way to the footnote "You are not in We." when the
  account was removed but has We history.
- **Signing who is in We (the server admin only, docs/client.md "We's signed member
  list"):** when Server Admin's list adds people the signed list does not have, the
  admin's device asks with a system alert — macOS on the window root, iOS from the
  topmost host (over a Server Admin sheet), Android an `AlertDialog` over the app,
  Windows a `ContentDialog` — titled "Sign who is in We?", its text naming each added
  person as "Name (a1b2c3...d4e5f6)" and, on a second line, who was taken off; the
  buttons are **Sign** and **Not Now** (the cancel button). Removals alone are
  signed without a question. A failure is a toast. Server Admin's page marks a person on
  the list but not yet signed "waits for your signature in TaoS".
- **Who came and went (docs/client.md "We's signed member list"):** the changes of the signed
  list are centred caption lines where the broker accepted them, the same component as a
  group's: "Now in We: Anna, Boris", "No longer in We: Vera", "Nadia now manages We". While We
  is frozen (its list signed by an earlier server admin), the last line of the chat reads
  "Frozen: the server's admin is now {new}. Who is in We stays as it is until {previous} hands
  it over."
- **Handing over (an earlier server admin only, docs/client.md "Handing over to a new
  admin"):** the device of the admin who signed We's list or groups before the operator named
  another one asks with the same kind of system alert as signing — Mac window root, iOS topmost
  host, Android `AlertDialog` — titled "Hand over to the new admin?", its text naming the new
  admin as "Name (a1b2c3...d4e5f6)" and listing We and the groups' titles; the buttons are
  **Hand Over** and **Not Now** (the cancel button). It waits while the signing question is up.
  Server Admin's page (the new admin's) lists what waits under **Waiting for hand-over**, each
  row "signed by {name} #a1b2c3, revision N", or "its previous admin's account is gone: it
  stays as it is".

### 4.17.2 Groups

Behaviour is docs/client.md "Groups"; strings are docs/group-chats.md §6.5. Apple: the shared
views of `TaoGroupUI.swift` on both platforms. Windows (`MainPage.Groups.cs`): Group Info is a
dialog with the member card inside it (Back returns to the list); the `@` list is a flyout over the
field; New Group is the admin's button beside Add contact and Settings › Groups… a Settings button;
the pickers list groups after the other chats as "Groups · {title}".

- **The group avatar** is drawn in code: a circle of the avatar palette's gradient picked by the
  group's id, with `person.2.fill` in white at about 38 % of the diameter.
- **Chat list:** an ordinary row — the group avatar, the title, the time, the preview "Anna: text"
  / "You: …", unread, pin. Its menu: Pin Chat, Mark as Unread/Read, **Group Info**, **Leave
  Group…** (not to the group's admin); no Talk, no Remove. Groups are in no People or Bots filter
  and never in the contacts directory; the forward picker and Share Contact… list them under
  **Groups**.
- **Chat header:** the avatar and the title; a tap opens Group Info (the Mac's inspector, the
  iPhone's pushed page, the iPad's inspector column).
- **Timeline:** authors over the first bubble of each run, as in We; a bot's name carries a small
  **Bot** capsule. The changes of the group are centred caption lines where the broker accepted
  them ("Nadia now manages the group" for a hand-over); a group with no messages shows its avatar,
  title and those lines. A frozen group (docs/client.md "Handing over to a new admin") ends with
  "Frozen: the server's admin is now {new}. Who is in this group stays as it is until {previous}
  hands it over."
- **Composer:** as in We. While a `@` token is typed, a list above the field offers the members —
  the bot first, then people by name — and a pick inserts `@Name `. While the draft is addressed to
  the bot (an `@` of it, or a reply in its thread) the line "{bot} will read this and the group's
  conversation" with `eye` stands above the field.
- **Banners:** a member's changed key — over the timeline, orange-tinted, with **Compare Safety
  Code** and **Accept New Key** — never instead of the composer. Another admin's group — instead of
  the composer, "Managed by a different admin: …" with **Compare Safety Code** and **Accept Admin**.
  Read-only: "You are no longer in this group." / "This group is archived." instead of the composer.
- **Group Info** (a grouped `Form`): the avatar, the title (serif), "Group · N members"; the
  **Notifications** row (§4.15); Pin Chat
  and Mark as Unread; "Managed by {admin}"; **Members** — the bot first, then the people by name:
  avatar, name, short id (for the bot its caption "Reads and answers only what is addressed to
  it…"), a shield for a held key — each row opening the **member card** in Group Info's own
  navigation: name and account id, the safety code (60 digits, three lines) with its **Baukode**
  (`taos://safety-code/{own}/{member}/{digits}`, up to 280 pt) and how to compare it, **Mark as Verified**,
  the held key with **Accept New Key**, **Message** for a contact; **Media / Files / Voice** of the
  chat as Contact Info shows them (§4.15: the segments, the first six, **See All** pushed in Group
  Info's navigation), when the group has a chat here; **Leave Group…** at the bottom (not for the admin). On the Mac
  Group Info draws its pages in place — a 36 pt header with Back, the page's title and Close over
  the page — because a `NavigationStack` inside the inspector hands its pushes to the window's split
  view (the card replaced the whole chat); it sets no `navigationTitle`, so the window keeps the
  group's title. iOS keeps a stack: its own on iPad and in a sheet, the chat path on iPhone (See
  All there is `.sharedItems(contactID:kind:)`). In a frozen group the "Managed by" row carries
  the frozen line under it (Apple: the section footer with `snowflake`; Android: an info note).
- **The admin** sees besides: **Rename…** under the title (a sheet with the title field),
  **Add Members…** under the members (the member picker, those already in checked and disabled),
  **Remove from Group** in a member row's menu (and its swipe on iPhone) with the confirmation of
  §6.5, **Archive Group…** / **Unarchive Group**. **New Group** is the last action row of the
  contacts directory: the member picker (Mac 440 × 560, iPhone a sheet) with **Group Name**,
  **People** ("You" first and checked), **Guests**, **Bot** (a toggle with the bot's caption), a
  search, "N selected" and **Create**, enabled with a valid title and at least one person.
  **Settings › Groups** (a Mac Settings tab, an iPhone Settings row) lists every group with its
  member count and "Archived" — or "Waiting for hand-over" (`snowflake` on Apple) for a group an
  earlier admin has not handed over, which the new admin cannot change; a click opens its Group
  Info.

### 4.18.1 Delete Account (Settings › Account)

The last section of Settings › Account, on both platforms (docs/client.md "Deleting
the account" is the behaviour; strings verbatim):

- **Section** "Delete Account", footnote "Deletes this account from the server for
  good: your profile, your contacts, and the messages and files the server keeps.
  Every device using it is signed out." **Delete Account…** (`role: .destructive`;
  disabled without an account).
- **Confirmation** (`.confirmationDialog` on iOS, an alert on the Mac): title "Delete
  your account?", message "Your account, your contacts and the messages and files the
  server keeps for it will be deleted, and every device using it will be signed out.
  This cannot be undone.", buttons **Delete Account** (destructive) and **Cancel**.
- **While it runs** the button reads "Deleting…" with a spinner and is disabled.
- **Success:** iOS swaps the root to onboarding ① Welcome (§4.1), whose footnote
  reads "Your account was deleted."; the Settings sheet or tab disappears with the
  root swap. The Mac closes its Settings window and the main window shows the
  no-account state: the first run of §4.22.1 (**I Have an Invitation**, **Transfer
  from Another Device**) with "Your account was deleted." above its buttons, and
  nothing in the sidebar. Activity logs "Account deleted." (class C).
- **Failure:** error toast "Account deletion failed: <server error>" (class A);
  nothing changes.
- **Deleted elsewhere** (a `410` on any request): the same landing as success, with
  "This account was deleted." instead.

### 4.19 Walkie-Talkie (iOS and Android, I-AUD-03/04)

```
┌─────────────────────────────────┐
│                           (✕)   │  glass 44 pt, a11y "Close"
│          ( avatar 88 )          │
│              Mom                │  .title2
│    Hold the button and speak.   │  status line: hint → "Recording… 0:07" → "Sending…"
│          Let go to send.        │  → errors (mic denied…) with [Open Settings]
│         ╭─────────────╮         │  198 pt push-to-talk: (26) glass tinted accentFill, interactive;
│         │     🎤      │         │  (18) solid accentFill circle + shadow; recording → red, stop.fill,
│         ╰─────────────╯         │  two pulsing rings (Reduce Motion: static rings)
│      ‹ Slide away to cancel     │  while held
└─────────────────────────────────┘
```
- A `fullScreenCover` on `chatBackground`, with the ensō as a 6 % watermark (320 pt) behind the button, the one decorative brand moment inside the app.
- **Behaviour kept:** hold to record, release to send. The VoiceOver default action toggles (`toggleWalkieTalkieRecording(to:)`). Labels "Record Audio" / "Stop Recording", hint "Hold to send an audio message to <name>", `.isButton`. **Close** discards any recording (`cancelWalkieTalkieRecordingIfNeeded`) and dismisses. `enterWalkieTalkie` / `leaveWalkieTalkie` run on appear/disappear, so auto-play and TTS are active only while the cover is open, as today (I-AUD-04); auto-play goes through the single playback controller (§4.12).
- **Stop (a later fix, §4.12 "Stop"):** while a reply is read aloud or a voice note auto-plays, the status line becomes "Reading <name>'s reply…" / "Playing <name>'s voice message… 0:04" with a glass **Stop** button (`stopWalkieTalkieOutput()`), and Close silences the sentence in progress too — `leaveWalkieTalkie` stops the synthesizer and the cover's auto-play, which it never did before. Recording still wins the line while it runs.
- **G-26 applied to the walkie (the same recorder and the same race):**
  - an elapsed timer in the status line ("Recording… 0:07");
  - sliding ≥ 100 pt away from the button before release cancels (`cancelWalkieTalkieRecordingIfNeeded`), `.warning` haptic;
  - a release < 0.5 s after recording started discards (as in the composer);
  - the race fix;
  - errors ("Microphone access denied.", "Recording failed: …", "Audio playback failed: …") shown in the status line with **Open Settings** where it helps (G-17 in-context errors; today they are invisible);
  - haptics: press `.impact(weight: .heavy)`, release `.impact(weight: .light)`.
  There is no tap-for-hands-free mode, no idle-timer override, no last-incoming card and no "is talking" status (outside the KEEP item; §9).
- **Tiles (Nov 2026, docs/client.md "What the Walkie-Talkie shows").** While the cover is open, a message from its chat with something to look at or press — a photo, a file that is not its voice note, an inline picture, a link or bare URL, or buttons — shows as the call screen's tiles (§4.19.1 "A call with an agent", the same `TaoIOSCallTileView` and `TaoCallTiles.derive`), in addition to the chat. Plain text and a voice note alone stay as they are: read aloud and played (`walkieResponse`, §4.12), not shown. A streamed answer shows once it is whole (`.streamDone`).
  ```
  ┌─────────────────────────────────┐
  │ (av 44) Wika               (✕)  │  44 pt avatar + name .headline, level with Close
  │ ┌─────────────────────────────┐ │
  │ │ Tomorrow in Berlin          │ │  the newest message on top
  │ │ Sunny, 14°…   [Hourly]      │ │
  │ │ (🔗) Deutsche Bahn          │ │  file / link: 56 pt rows
  │ │ (📄) Timetable.pdf  240 KB  │ │
  │ │ [ photo 16:10, ≤ 200 pt ]   │ │  older ones scroll away below
  │ └─────────────────────────────┘ │
  │    Hold the button and speak.   │  the status line, unchanged
  │          ( 🎤 150 )             │  150 pt button over a 240 pt ensō
  └─────────────────────────────────┘
  ```
  - **Layout:** with the first tile the cover switches to this layout and keeps it while it is open — never while the button is held or recording, so the button does not shrink under the finger (the tiles wait for the release). The header becomes a 44 pt avatar beside the name (`.headline`), a11y header; the tiles take the space between it and the status line (at most 520 pt wide); the button is 150 pt over a 240 pt ensō, its symbol and rings scaled with it. Both layouts are one stack, so the switch never resets the button's gesture.
  - **Order:** the newest message on top, each message's tiles in their own order (photos, files with the voice note first, inline pictures, links, the card; six at most, then "+N more"); a new message scrolls the list back to the top. The last **8** messages are kept (`TaoWalkieTiles.messageLimit`); an older one leaves the cover, never the chat. A second copy of a message updates its tiles in place. Closing the cover empties the list; opening it starts empty.
  - **Taps and menus** as on the call screen: a photo or an inline picture opens the media viewer, a file Quick Look, a link the browser, a card a sheet with its whole text and buttons; the context menus are the call screen's. The viewer, Quick Look and the share sheet open over the cover (`.taoIOSMediaHost` on it). A Mini App's button is not on a tile (also on the call screen): it opens in the chat.
  - **Accessibility:** the list is a container labelled "Shared in Walkie-Talkie: N" (N tiles, the hidden ones counted); each tile reads as on the call screen.
  - **Demo:** `-TaoSDemoRoute walkie:<name> -TaoSDemoStage walkieTiles` (§11).
  - **Strings** (en / ru / uk): Shared in Walkie-Talkie: %lld / Показано в рации: %lld / Показано в рації: %lld; "+%lld more" is the call screen's.
- **Android** (`TaoWalkie.kt`, `TaoWalkieTiles.kt`) follows this section: the same cover over its open chat, the same tiles drawn to the iPhone's spec in Compose (a photo 16:10 at most 200 dp, 56 dp rows with a 40 dp symbol tile, the card with outlined buttons, "+N more"), the same layout switch (44 dp avatar, 150 dp button over a 240 dp ensō) and the same rules, ported from `TaoCallTiles` and `TaoCallMarkdown`. A tap opens a photo or a video in the media viewer, a file with the system, a link in the browser and a card in a dialog with its whole text, its buttons and **Done**; a remote inline picture is a link row (image symbol, its label and host) that is never fetched and opens in the browser (docs/client.md "Inline images"); a long press has Copy and Share… (a photo), Share… (a file), Copy Link and Share… (a link or an inline picture) and Copy (a card). Strings `walkie_shared` ("Shared in Walkie-Talkie: %1$d") and `walkie_tiles_more` ("+%1$d more") in `values`, `values-ru` and `values-uk`.
- **Entry points:** the header **Talk** capsule (hidden when the contact is missing), Contact Info "Talk", and the chat/contact row menu "Talk".
- `NSMicrophoneUsageDescription` → "TaoS uses the microphone to record voice messages and for Walkie-Talkie." (UX-78, §7.0).

### 4.19.1 Voice calls (docs/protocol.md "Calls", docs/client.md "Calls")

- **Entry point:** a phone button in the chat header, only when the broker lists `calls`
  and the chat is a person or a bot that takes calls (`accepts_calls`; not Saved Messages,
  not We); disabled while a call is on. Mac: `ToolbarItem(placement: .primaryAction)`, `Label("Call", systemImage: "phone")`,
  help "Voice call". iOS: `ToolbarItem(placement: .topBarTrailing)` after **Talk**, `phone.fill`
  in a 36 pt `.taoGlassButtonStyle()` button inside a 44 pt target, a11y "Voice call".
- **Mac call card:** a card overlaid at the top of the main window (`.regularMaterial`,
  16 pt corners, `glassEdge` hairline, max 460 pt): avatar 40, the name `.headline`, the
  status `.subheadline` secondary — "Calling…", "Incoming call", "Connecting…", "Encrypted
  call · 0:42" (monospaced digits, ticking), or how it ended ("Call ended", "Call
  declined", "Busy", "No answer", "Call failed — <error>", "Answered on another
  device"). Buttons are 34 pt circles: ringing → red **Decline** (`phone.down.fill`) and
  green **Answer** (`phone.fill`, the default action); calling or talking → the devices menu
  (`speaker.wave.2`, help "Microphone and speaker": two inline pickers, Microphone and
  Speaker, each with "System Default" first — Settings › Audio's two choices), **Mute** /
  **Unmute** (`mic.fill` / `mic.slash.fill`, orange when muted) and red **Hang Up**; ended →
  a borderless ✕ that closes the card (it also goes by itself after two seconds).
- **Microphone notice** (both platforms, docs/client.md "Calls"): under the status (Mac: a row
  under the card's top line) an orange `mic.slash.fill` and one of "Microphone access is off:
  <name> can't hear you." (with **Open Settings**: Mac → System Settings › Privacy & Security ›
  Microphone, iOS → the app's settings), "<name>'s microphone is off: you can't hear them.",
  "<name> muted their microphone.". A call placed without access shows an alert instead
  ("Microphone access is off", "TaoS needs the microphone for calls. …", **Open Settings** /
  Cancel) and is not placed.
- **Mac ringer:** the "Submarine" system sound every 2.6 s and a critical dock bounce while
  a call rings, plus an "Incoming call" notification titled with the caller's name when
  the app is not active; answering or ending stops all three.
- **iPhone call screen:** an overlay over the whole app on `chatBackground`: avatar 120,
  the name `.title` semibold, the status `.headline` secondary (the timer alone while
  talking), the error under it once the call has ended. Controls are 72 pt circles 48 pt
  above the bottom: ringing (Simulator only; on a device CallKit shows the ringing call)
  → **Decline** / **Answer**; calling or talking → the microphone notice when there is one, then
  **Mute**, **Speaker**
  (`speaker.fill` / `speaker.wave.3.fill`; every call starts on the earpiece) and red
  **Hang Up**; ended → a bordered **Close**.
- **A call with an agent** (docs/client.md "A
  call with a bot that talks"). Nothing changes until the peer's first `hello` or `state`,
  or a message it shows.
  - **Mac:** the card keeps its 460 pt and grows downwards. The status reads "Encrypted call
    · 0:42 · Listening" (`Thinking…`, `Speaking`); while it thinks or speaks the state is a
    borderless button, help "Interrupt". Under a divider, two `.callout` lines: "You: …"
    secondary, then the agent's sentence, truncated at the tail, with "Interrupted"
    secondary after a cut. Under another divider, the strip: "Shared during the call" in
    `.caption2` secondary on the left (a11y "Shared during the call: N"), then a horizontal
    scroll of 56 pt tiles, newest on the right and scrolled to: photos as thumbnails, the
    rest 120 × 56 with the symbol (`doc`, `film`, `waveform`, `link`, `text.alignleft`),
    the name and a second line (size, host, the card's first line); the full name is the
    help. A message with more than six tiles ends with a borderless "+N more" (Show in Chat).
  - **iPhone:** the avatar shrinks to 72 with a 2 pt accent ring — still while listening, a
    slow pulse (1.2 s) while thinking, a quicker one (0.5 s) while speaking, none with
    Reduce Motion; a tap while it thinks or speaks interrupts (a11y action "Interrupt").
    The name `.title2` semibold, then `.headline` secondary "0:42 · Listening". The
    microphone notice stays above the captions: "You: …" `.callout` secondary on one line,
    the agent's sentence `.body` on up to two, "Interrupted" `.footnote` secondary after a
    cut. Then a vertical scroll of tiles, newest at the bottom and scrolled to: a photo full
    width at 16:10, at most 200 pt; a file or a link as a 56 pt row (a 40 pt symbol tile,
    the name, the size or host); a card with its bold title, three lines, "…" and its
    buttons (`.bordered`, small). The controls stay as they are.
  - **Summary card** (both): the bubble of a `call_summary` message has "📞 Call summary ·
    3:24" (`.subheadline` semibold) over its text, and under it "Shared during the call"
    (`.caption` secondary) with a row of capsule chips (symbol and label, at most 180 pt,
    the bubble's text colour at 14 %); a chip opens the message in the chat, highlighted.
  - **Strings** (en / ru / uk): Listening / Слушает / Слухає; Thinking… / Думает… / Думає…;
    Speaking / Говорит / Говорить; Interrupted / Прервано / Перервано; Interrupt / Перебить /
    Перебити; You: %@ / Вы: %@ / Ви: %@; Call summary / Итоги звонка / Підсумки дзвінка;
    Call summary · %@ / Итоги звонка · %@ / Підсумки дзвінка · %@; Shared during the call /
    Показано во время звонка / Показано під час дзвінка; Shared during the call: %lld /
    Показано во время звонка: %lld / Показано під час дзвінка: %lld; +%lld more / ещё %lld /
    ще %lld; Show in Chat / Показать в чате / Показати в чаті; Copy Link / Скопировать
    ссылку / Скопіювати посилання; Copy / Копировать / Копіювати; Share… / Поделиться… /
    Поділитися…; Save Image… (Mac) and Save Image (iPhone) / Сохранить изображение(…) /
    Зберегти зображення(…).
- **Call line in the chat:** an ordinary text bubble from each side's point of view: "📞
  Outgoing call · 3:24", "📞 Incoming call · 3:24", "📞 No answer", "📞 Cancelled call",
  "📞 Missed call", "📞 Call declined" / "📞 Declined call", "📞 Busy", "📞 Call failed".
- `NSMicrophoneUsageDescription` → iOS "TaoS uses the microphone for calls, voice
  messages and Walkie-Talkie."; Mac "TaoS uses the microphone for calls, and records voice
  messages when you hold the microphone button."

### 4.19.2 Video calls (docs/client.md "Video calls")

- **Entry point.** With `calls-video`, for a person. Mac: a second header button after the phone,
  `Label("Video call", systemImage: "video")`. iOS: the phone button opens a menu, **Voice call** /
  **Video call**; without video it stays a plain button.
- **Ringing.** "Incoming video call"; a third green button `video.fill`, **Answer with video** (Mac card;
  on iOS the Simulator only — CallKit has one Answer, which leaves the camera off). The Mac's
  notification has the same words. No preview before the answer.
- **When.** The pictures replace the card or the voice screen while the own camera is on or the peer
  has a camera track, muted ones included; else §4.19.1, with a camera button (`video.slash.fill`,
  **Turn camera on**) first in its controls when both sides can do video.
- **The stage** (`TaoCallVideoStage`, both platforms). The peer's picture over black fills the place when
  that crops at most a third of it, else has bars; a double tap turns that over. The own preview, 96 × 128 pt
  (Mac 160 × 90), 12 pt corners, stands 16 pt from a corner (top trailing first), clear of the bars; it
  is dragged to any corner, and a tap swaps the two pictures. It is mirrored for the front camera; what is sent is not.
  While the call rings out the own picture is the big one. A peer whose camera is off: its avatar
  and "Camera is off: <name>".
- **Lines over it.** `video_paused` in the middle of the blurred picture; under the name for five seconds
  `peer_started_video`, `video_peer_unsupported`, `video_failed`; the microphone notice above the
  controls.
- **Controls** fade four seconds after they came, while the call talks and a picture moves; a tap (Mac:
  the pointer moving) brings them back. Never with VoiceOver on, nor under the pointer.
- **iPhone.** Always dark. A capsule with the name and the timer at the top; at the bottom a capsule of 56 pt
  circles (46 on the narrowest): camera, **Switch camera** (while it is on), Mute, Speaker, Hang Up.
- **Mac window** (`TaoMacCallWindow`). 960 × 540, 16:9, at least 480 × 270, black under a transparent title bar.
  Controls: camera, Mute, the devices menu (a third picker, **Camera**, with "System Default" first), a pin
  (**Keep on Top**), Hang Up. Its close button hangs up; it closes itself with the last
  picture or the call, and the card comes back with how it ended.
- **No camera access.** Alert "Camera access is off": **Voice call** (only when a call was being placed), **Open
  Settings**, Cancel.
- **Call line:** "📹 Video call · 3:24", "📹 Missed video call", "📹 Declined video call", "📹 Video call failed"; the
  outcomes without words of their own read as a voice call's, with 📹 ("📹 No answer").
- `NSCameraUsageDescription`, both apps: "TaoS uses the camera for video calls, for photos and videos in
  messages, and to scan codes." The Mac app has the sandbox's `com.apple.security.device.camera`.

### 4.19.3 Calls on Android (docs/client.md "Calls on Android")

- **Entry point.** A phone button in the chat's header before **Talk**, only when the broker lists `calls` and the chat
  is a person or a bot that takes calls. With `calls-video`, for a person, it opens a menu: **Voice call**, **Video call**.
  While a call is on, a green strip with the name and the time stands over the app; a tap opens the call.
- **Ringing.** A call notification with **Decline** and **Answer**, and **Answer with video** for a video call; on a
  locked phone, or with the screen off, the call screen opens over the lock screen and turns the screen on. Channel
  **Calls**, with the phone's ringtone; a running call is in a quiet channel of its own, with its time and **Hang Up**.
- **The voice screen** (`TaoCallScreen`). A down arrow back to the app; avatar 120 dp, the name, the state or "Encrypted
  call · 0:42"; the notices of §4.19.1; round buttons with words under them: the camera (where both sides can do video),
  Mute, Speaker, Hang Up. Ringing: Decline, Answer, Answer with video.
- **With pictures** (`TaoCallVideoScreen`), always dark. The other side fills the screen while at most a third of
  its picture is cut, else it stands whole on black; a double tap turns that over. The own preview has 12 dp corners, snaps
  to the corner it is dragged to, is mirrored for the front camera only, and a tap swaps the two. While the call rings out the own picture
  is the big one. The controls fade after four seconds and come back with a tap; never with TalkBack on.
- **A call with an agent** (`TaoCallShown.kt`), to the iPhone's spec in §4.19.1: the avatar at 72 dp with its 2 dp ring (still
  with the phone's animations off), the captions, then the tiles of the Walkie-Talkie (`TaoTileView`), the newest at the
  bottom, over the buttons. A photo opens the media viewer over the call; its Show in Chat and Reply leave the call's
  screen for the chat. Behind the app lock or the phone's: no captions and no tiles. The summary's card and chips as in §4.19.1.
- **Leaving it.** Home or the down arrow makes a call with a picture small (picture in picture, with Mute and Hang Up);
  one without goes to its notification and the strip.
- **On a locked phone.** Where the phone hides what notifications say: the app's icon and "TaoS" for the face and the
  name. Behind the app lock: the voice screen with **Unlock** over its buttons, also in a video call; after the unlock the
  call comes back by itself.
- **Alerts.** Without the microphone, a call being placed says so with **Open Settings**; without the camera, **Voice call** too.
- **Settings › Notifications.** Without push, a line says that calls ring only while TaoS is open. From Android 14 the person can take the
  full screen away from calls; then a row opens the system's switch.
- **Call line:** as in §4.19.1, and "📹" with the words for video of docs/client.md "Video calls".

### 4.20 Media viewer & file preview (G-23, G-24)

The YouTube player is not part of the media viewer: it has its own screen (§4.9.1).

**iOS media viewer** (attachment images and inline markdown images):
```
┌─────────────────────────────────┐
│ (✕)   Mom · Today 14:05    (⋯)  │  top bar (26 glass / 18 ultraThin); ⋯: Copy Image, Copy Link (http(s) inline only),
│                                 │      Show in Chat, Info (filename · size · type)
│        [ zoomable image ]       │  black; pinch 1–5×, double-tap 1× ↔ 2.5×, pan when zoomed
│                                 │  swipe ←/→ between images of this chat (mediaMessages(for:)); swipe ↓ to dismiss
│  (⇪ Share)  (↓ Save)  (💬 Reply) │  bottom bar: Share… · Save to Photos · Reply in Thread
└─────────────────────────────────┘
```
- A `fullScreenCover` with `.navigationTransition(.zoom(sourceID: message.id, in: ns))` from `.matchedTransitionSource(id:in:)` on the bubble image (iOS 18); Reduce Motion → cross-fade. Paging uses `TabView(.page(indexDisplayMode: .never))` over the already-decoded images of the chat; zoom uses a `UIScrollView` representable for robust pinch and pan. A tap toggles the chrome. `.toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)` over black.
- **Share…** presents the kept `TaoIOSActivityView` with `[http(s) source URL?, UIImage]` and the kept `TaoIOSCopyImageActivity` (same as the bubble menu, §4.14.1).
- **Save to Photos** uses `PHPhotoLibrary` add-only access (+ `NSPhotoLibraryAddUsageDescription`, fixes the likely UX-46 crash) → success toast "Saved to Photos" (new string).
- The filename and size (I-ATT-02) appear in ⋯ › Info and as the VoiceOver value. Undecodable → `ContentUnavailableView("Image Unavailable", systemImage: "photo")` (kept).
- **Video pages (iOS):** a video message is a page of the same viewer, between the photos of the chat (`mediaMessages(for:)` holds both). The page shows the poster with a progress ring while the blob downloads, then AVKit's `VideoPlayer` with sound (`AVAudioSession` `.playback`) and the system controls; it plays only while it is the current page. Share… hands over the file; Save is Save to Photos as a `.video` resource; ⋯ › Info reads "video.mp4 · 7 MB · MP4 · 0:12".
- **Files (iOS):** tapping a file chip awaits `model.temporaryFileURL(for:)` (written off the main actor, cached by content hash, §7 G-23) and then sets `@State quickLookURL`, bound to `.quickLookPreview($quickLookURL)` — a single item, no paging. Quick Look provides zoom, video playback, share, markup and Save to Files.
- **Video messages (macOS):** a click opens the player sheet of the Quick Look host (`TaoVideoPlayerSheet`, sized to the video's shape): the poster and a progress ring while the blob downloads, then AVKit's player with sound; **Quick Look** in the sheet and in the message menu still opens the file in the panel. Played files go to `tmp/TaoSVideoPlayback/<file id>.mp4` and are purged at launch.
- **macOS:** images, files and videos all open in **Quick Look** via `.quickLookPreview($quickLookURL, in: quickLookURLs)` on the detail view, which gives zoom, arrow keys between items, Share and "Open with Preview". On click, one detached task materialises the clicked item plus up to 10 earlier and 9 later media/file messages of this chat (roots and replies, causal order) into temp files, then sets `quickLookURLs` and `quickLookURL` together on the main actor; nothing is written when bubbles are merely built. Esc/Space close it (M-ATT-03 Done/Esc preserved by the panel). The filename is the panel title; the size is in the bubble's `.help("photo.jpg · 1.2 MB")`. Temp files live in the sandbox container at `FileManager.default.temporaryDirectory/TaoSAttachments/<sha256-prefix>/<sanitized filename>` and are purged at launch (G-23).

### 4.21 Toasts, connection status, Activity log & the status catalogue (G-17, I-APP-07, M-SET-05, R-11, R-12)

**Toast (`Tao[IOS]Toast`, per target).** Capsule (26 glass / 18 `.regularMaterial` + shadow) with an icon (`exclamationmark.triangle.fill` orange for errors, `checkmark.circle.fill` green for success, `info.circle` accent for info), a message (≤ 2 lines) and an optional action from the fixed set `Tao[IOS]Feedback.Action`: **Open Settings** (iOS: `UIApplication.openSettingsURLString`), **Open Privacy Settings…** (Mac: the microphone privacy URL of §4.10) and **Open Notification Settings…** (iOS `openNotificationSettingsURLString`; Mac the URL of §4.16.2). There is no "Try Again" toast action; retries live in the screens that own them (My Baukode, onboarding Download). **Position:** at the top of the current surface, directly **below** the nav bar / search field (lists), **below the top stack** (chat), or below the sheet's nav bar (sheets). A toast never covers the pinned bar, the banner or the composer. **Host:** in each window, the topmost surface by the §3.7 `isTopmost` rule — the root when no sheet is up, else the sheet; on the Mac also the Thread window and the Settings window, each hosting the feedback that arrives while it is key. Auto-dismiss: success/info 2.5 s, errors 6 s; while VoiceOver runs, errors stay until dismissed. Tap or swipe dismisses. Identical messages within 60 s are coalesced, and a new toast replaces the current one. VoiceOver: `AccessibilityNotification.Announcement(message).post()` (`import Accessibility`); errors also play the `.error` haptic (iOS). **Scoping:** `feedback.contactID` → a chat surface shows feedback for its own contact or unscoped feedback; lists and Settings show unscoped feedback.

**Connection state mapping (R-11) — the only connection words in the app**

| Model state | iOS lamp (Chats toolbar) and iPad me-bar | iOS Chats title | Chat header status | macOS footer (me-bar) |
|---|---|---|---|---|
| online & `syncPhase == .ready` | ● green; lamp a11y "Connected", me-bar text "Connected" (kept I-LIST-07 word) | "Chats" | none (normal status rules) | ● "Online" (green, kept M-LIST-06 word) |
| online & syncing (`.starting` / `.syncingContacts` / `.syncingHistory` / `.preparingNotifications`) | ● orange; a11y "Updating", text "Updating…" | "Updating…" + small spinner | "Updating…" | ● "Updating…" (orange, new) |
| `!isClientOnline` with `clientReconnectDelaySeconds != nil` (Mac only) | — | — | "Reconnecting in 4s" (live) | ● "Reconnecting in 4s" (orange, live countdown, kept) |
| `!isClientOnline` (iOS, fixed 3 s retry; Mac without a countdown) | ● red; a11y "Offline", text "Offline" (kept word) | "Offline" (no spinner) | "Offline" | ● "Offline" (red, kept) |

The lamp and the footer are always visible. The iOS lamp is new and replaces the old bottom status bar with its developer strings (UX-02); the latest status text moved one tap away, to the first row of Connection & Activity (I-LIST-07 **Changed**), and stays in the lamp's VoiceOver value.

**Activity log.** `model.activity` (`Tao[IOS]ActivityLog`, a separate `ObservableObject` per model, ring buffer of the last 100 entries with timestamps) is fed from `status`'s `didSet` — so **repeated identical strings are recorded too** — and from `pushNotificationStatus`'s `didSet` with the prefix "Push: ". It is shown in Settings › Advanced › Connection & Activity on both platforms, newest first, selectable, with **Copy All**. Every string in the catalogue below reaches it.

**Who calls `report(…)` (decided rule, G-17).** `report` — which writes `status` *and* publishes a toast — is called **only on paths the user started**: a button, menu item, swipe, gesture, paste, drop, picker or scanner result, a Settings control, a `taos://` link the user opened, or a pull-to-refresh. **Background loops never call it** — polling, startup sync, roster sync, retry of pending sends, transcription, auto-play, cache load/save, APNs — they write `status` only and are visible through the connection state and the Activity log. So "Inbox failed: …" can never toast on every poll cycle. The one exception is class L below: a device that no longer saves loses what is not sent yet, so it is said once per streak of failures.

**Language.** A status line and a toast are in the reader's language: `String(localized:)` with English, Russian and Ukrainian, the reason a failure ends with included as far as the client words it itself. Two kinds of line stay English, because they are for diagnosis: what the client dropped or refused about keys, signed lists and calls ("Dropped a copy in …"), and what a demo or test launch does not do. They are listed in `scripts/apple-strings-allowlist.txt`. Since the words differ from reader to reader, **no code reads a status line back**: `statusKind` (`TaoStatusKind`: `.startup`, `.sending`, `.microphoneDenied`, `.voiceError`, `.other`) says what it is about — the Walkie-Talkie's status line and the "Ready." that ends the startup sync go by it — and an import returns its outcome (`TaoIOSBundleImport`), which is what the Add Contact sheet shows under its field.

**Status catalogue — every string in both sources (`status = "…"`, 92 macOS / 67 iOS literals) and its surface:**

| Class | Strings (verbatim; "(M)" macOS only, "(i)" iOS only) | Surface |
|---|---|---|
| **A. Errors of a user action** | "Button failed: …", "Reaction failed: …", "Edit failed: …", "Pin failed: …", "Pinned message failed: …", "Pinned message is not loaded.", "Pinned message is not available.", "Microphone access denied.", "Recording failed: …", "Finish editing before sending attachments.", "Image paste failed: …" (incl. "… unsupported clipboard payload.", "… unsupported image." (i)), "File attach failed: …", "Attachment failed: …" (M), "Image attach failed: …" (M), "Audio attach failed: …" (M), "Photo attach failed: …" (i), "Camera photo attach failed: …" (incl. "… unsupported image.") (i), "Camera is not available on this device." (i), "File picker failed: …" (i), "Drop failed: …" (incl. "… unsupported file payload.") (M), "Code photo read failed: …", "Code file read failed: …", "Code file picker failed: …", "Code image picker failed: …" (M), "Code image read failed: …" (M), "Unsupported code: …" (i), "This code contains account keys. Scan it from Key Transfer." (i), "This code contains a contact bundle. Continue to the bundle step first." (i), "This code contains account keys. Import it from Settings > Account." (M, **Changed** from "> QR", the renamed tab), "This is an old passphrase-protected key export. Use a transfer code instead.", "Unsupported link: …", "Could not import TaoS link: …", "Set up your TaoS identity before adding contacts." (i), "Could not add contact: …" (M), "Could not add bundle: …", "Removing X failed: …", "Avatar failed: …" (M), "Avatar picker failed: …" (M), "Profile share failed: …" (M), "Registration failed: …" (M), "Device registration failed: …" (M), "Account export code failed: …", "Baukode image save failed: …" (M), "Baukode image export failed." (M), "Transfer failed: …", "Account transferred. Roster sync failed: …" (M); new: "Profile update failed: …" (i), "Couldn't open the file.", "Other apps setting failed: …" | error toast in the surface where it happened (+ an inline red footer in the sheet or onboarding page that caused it; on onboarding pages the footnote **replaces** the toast) + Activity. Errors of the walkie ("Microphone access denied.", "Recording failed: …") show in the walkie status line. |
| **B. Errors shown by their own screen** | "Could not create contact link: …" | the My Baukode error state (`contactShareError`, with Try Again) + Activity; no toast |
| **C. Confirmations of a user action** | "Pinned.", "Unpinned.", "Edited.", "Removed X.", "Imported 1 contact." / "Imported N contacts." (M; iOS after onboarding, §7.3), "<name> added." (M), "Local history cleared. Server history remains.", "Baukode image saved." (M), "Profile shared.", "Profile saved.", "Account transferred." (M), "Account transferred. Roster ready." (M), "Key imported. Roster ready." (i), "Avatar selected." (M), "Avatar removed." (M), "Account registered." (M), "Account already registered." (M), "Device registered." (M), "Device already registered." (M), "Device ID rotated." (M), "Local account ready." (M), "Account export code ready."; new: "Saved to Photos" (i) | success toast + Activity |
| **D. Info** | "Contact bundle loaded. Add the bundle from Contacts." (M); new: "Message from a new contact is still syncing.", "Recording discarded" (i) | info toast + Activity |
| **E. Copy confirmations** | "Contact link copied.", "Account ID copied." | confirmed **on the control** ("Copied ✓" for 2 s) + Activity; no toast |
| **F. Pull-to-refresh results** | "No new messages." → shown as "Up to date"; "Received N messages." → shown as "N new messages" | info toast (only after a manual pull; `displayText`) + Activity (verbatim) |
| **G. Staging confirmations** | "Photo attached." (i), "Camera photo attached." (i), "File attached.", "Image attached." (M), "Video attached." (M), "Audio attached." (M), "Voice attached." (M) | the staged tray itself shows the result; Activity; no toast |
| **H. Send pipeline** | "Sending...", "Sent.", "Send failed, will retry: …", "Sent. Device sync failed: …", "Audio transcription failed: …" | the bubble's clock / ticks (the message still sends; a transcript is optional); Activity; no toast |
| **I. Background loops** | "Starting...", "Syncing contacts...", "Syncing history...", "Preparing notifications...", "Ready.", "Startup sync failed: …", "Inbox failed: …", "Roster sync failed: …", "Loaded local cache.", "Local cache load failed: …", "Settings restored." (M), "Settings restore failed: …" (M), "Incoming audio playback failed: …" (M, auto-play), "Audio playback failed: …" (i, walkie auto-play — also in the walkie status line), "Contact link ready.", "Opening contact bundle...", "Recording...", "Delegations sync failed: …" | `syncPhase` + `isClientOnline` drive the lamp, title, footer and chat status (a failed startup sync or inbox poll shows as Offline / Reconnecting); the recording bar shows "Recording..."; the Baukode appearing shows "Contact link ready."; the import result toast follows "Opening contact bundle..."; everything verbatim in Activity and as the first row of Connection & Activity |
| **J. Onboarding** | "Key imported. Continue to choose a bundle." (i), "New identity ready. Continue to choose a bundle." (i), "Scan a transfer code or create a new identity first." (i), "Imported 1 contact. Open Messenger when ready." / "Imported N contacts. Open Messenger when ready." (i); view string "Key ready for <id>."; invitations (docs/client.md "Registration by invitation"): "This server creates accounts by invitation only. Enter the code from your invitation.", "This invitation doesn't work: it may have expired, been used up or been revoked. Ask for a new one.", "Enter the invitation code, or paste the invitation link.", "Too many invitation checks right now. Try again in a minute.", "Couldn't check the invitation with <host>: …", "This invitation is for <host>, but the account here already uses <host>." | onboarding page footnote (kept) + Activity; on the Mac the Join by Invitation sheet's red line (§4.2) |
| **K. Push status** (`pushNotificationStatus`) | "Registering with APNs...", "APNs token received.", "APNs registration failed: …", "Push alerts disabled; APNs token registration requested.", "Push alerts not authorized; APNs token registration requested.", "Push alert request failed; APNs token registration requested.", "Push notifications ready.", "Push token upload failed: …" | the Push row in Connection & Activity (and Server Info on iOS) + Activity ("Push: …") |
| **L. Local storage** | "Settings save failed: …" → shown as "TaoS can't save to this device. Check that it has free space; TaoS keeps trying." | error toast when a streak of failed saves begins, silence until a save has succeeded (docs/client.md "Local Snapshots") + Activity |

---

### 4.22 Security screens and the first run without a server (2026-11)

Behaviour is in [docs/client.md](client.md): "The server's address", "Local store encryption",
"App lock (iOS and Android)", "Remote wipe", "Blocking and reporting"; every string below is an id of
its "Strings" table, which gives it in English, Russian and Ukrainian. Android (Material 3) and Windows
(WinUI) build the same screens in their own idiom with the same content and order; differences are
named.

#### 4.22.1 First run — no server until an invitation or a transfer brings one (all four)

```
 iPhone ① Welcome                   Mac, first run (main window, no account)
┌──────────────────────────────┐   ┌──────────────────────────────────────────────┐
│            ○ ○ ○             │   │                ( ensō 96 )                   │
│         ( ensō 120 )         │   │                TaoS                   │
│        TaoS           │   │  Quiet, private conversations with your      │
│ Quiet, private conversations │   │  family and bots.                            │
│ with your family and bots.   │   │  welcome_body (footnote)                     │
│ welcome_body (footnote)      │   │   [ I Have an Invitation ]  (prominent)      │
│ ┌──────────────────────────┐ │   │   [ Transfer from Another Device ]           │
│ │  I Have an Invitation    │ │   └──────────────────────────────────────────────┘
│ └──────────────────────────┘ │
│ Transfer from Another Device │
└──────────────────────────────┘
```

- **iOS ①** keeps its layout (§4.1); the primary button is `welcome_invitation` → ①a, the secondary
  `welcome_transfer` → ② (it was "I Have an Account"). **Create New Account is gone**: there is no
  server to create it on until an invitation names one.
- **iOS ①a Invitation**: glyph `envelope.open`, headline **Invitation** (`invite_title`), body `invite_body`, the field
  `invite_field` (URL keyboard, no autocap or autocorrect) with a trailing `PasteButton`, a bordered
  **Scan Baukode** (`invite_scan`, the scanner of §4.5.2, which takes invitation Baukodes here), then
  "Server: <host>" once a link is in, and **Continue** (disabled until there is a link, a spinner while
  checking). Errors in the footnote: `invite_need_link` for a bare code, `invite_https_only`, and the
  lookup errors of "Registration by invitation". For an account whose registration was refused the
  page is as before: the server is set and a bare code is taken.
- **Mac first run.** With no account the main window shows this view in the detail column (the sidebar
  empty); the Mac no longer makes an identity silently (§4.2). **I Have an Invitation** opens **Join by
  Invitation** (§4.2) with `invite_field`, Paste, **Choose Baukode Image…** (an image file, read as in §4.18)
  and "Server: <host>"; Join checks the code, then makes the identity and registers with it, and the
  window becomes the ordinary one. **Transfer from Another Device** opens the import of §4.18 (Import
  Account Code from Photos… / File…, or a pasted `taos://transfer-account` link).
- **Android**: the first onboarding page has the same two buttons (filled, then text); the invitation
  page has the field, Paste, **Scan Baukode** (the app's camera scanner) and the server line; Your
  Profile no longer has a Server field.
- **Windows**: the onboarding's first page offers the same two ways; the invitation takes a pasted link
  or the camera's Baukode; no server field. **Invitation** is a `ContentDialog` (`invite_body`, `invite_field`,
  Paste, **Scan Baukode**, "Server: <host>", the profile name, **Continue**); **Transfer from Another Device**
  unfolds the transfer link, Import Baukode image… and Scan Baukode on the same page.
- **Everywhere the server is read-only now**: the Mac's Settings › Advanced › Server shows "Server:
  <host>" with a copy button instead of the editable field (Register Account and Register Device stay);
  Settings › Account › Identity loses **Create New Account** — a new account needs an invitation:
  Delete Account, then the first run.

#### 4.22.2 App lock (iOS, Android)

```
┌──────────────────────────────────┐
│                                  │
│            ( ensō 96 )           │
│          TaoS is locked          │
│                                  │
│  [ faceid  Unlock with Face ID ] │
│                                  │
└──────────────────────────────────┘
```

- **iOS**: a window of its own above every scene's content (window level above `.alert`, so sheets,
  alerts and the call screen are covered), on `chatBackground`: the ensō, `lock_title`
  (`.title2.weight(.semibold)`) and one prominent button — glyph `faceid` / `touchid` / `lock.fill` and
  `lock_unlock_face_id` / `lock_unlock_touch_id` / `lock_unlock` by `LAContext.biometryType`. The
  system prompt's reason is `lock_reason`. VoiceOver: the view is modal and focus starts on the button.
  The **shield** is the same view without the title and the button.
- **Android**: a full-screen composable above the navigation host with the same content;
  `BiometricPrompt` title `lock_prompt_title`, subtitle `lock_reason`.
- **Settings**, iOS Privacy & Security / Android Privacy & Security: the row **App Lock**
  (`settings_app_lock`) whose value is `settings_app_lock_on` with the method (Face ID, Touch ID or
  `lock_method_passcode`; Android `lock_method_biometrics`), or `lock_no_passcode` in orange; the footer
  `settings_app_lock_footer_interval` with the broker's interval in words in the app's language ("1 hour",
  "1 час", "1 година"; iOS `DateComponentsFormatter` `.full`, Android ICU `MeasureFormat` `WIDE`, at most
  two units), or `settings_app_lock_footer` when the interval is 0 (docs/client.md "App lock"). It is a
  row, not a switch.
- **A device the server admin exempts** (docs/client.md "App lock"): the row's value is "Off" with
  `settings_app_lock_admin_off` ("Turned off by the server admin") in secondary text under it, then a
  switch row `settings_app_lock_anyway` ("Lock TaoS anyway", off by default), and the footer
  `settings_app_lock_admin_off_note` ("The server admin turned off the app lock on this device. You can
  still turn it on for yourself."). With the switch on, the row shows `settings_app_lock_on` and the
  usual footer again. A device without a passcode shows `lock_no_passcode` as before, exempt or not.
- **Server Admin** (`Server/web/server-admin.html`): every device of a person (not a bot, not one being
  erased) has a line **Do not lock this device** with a switch and the note under it (what it does, that
  the account is told and can still lock the device, that sign-out, erasing and new keys still ask), in
  en/ru/uk; the switch sends `device.app_lock` and shows the result as a status line. It shows only when
  the broker lists `app-lock-exempt`.

#### 4.22.3 Report sheet (all four)

```
┌ Report to the Server's Administrator ───────────┐
│ REASON                                          │
│  ○ Spam              ○ Abuse or harassment      │
│  ○ Illegal content   ○ Something else           │
│ [ What happened? (optional)                 ]   │
│ MESSAGES TO INCLUDE                             │
│  ☑ 12:04  Buy cheap watches at …                │
│  ☐ 12:03  Hello                                 │
│  The administrator will see the text of …       │
│ [◉] Also block Spammer                          │
│                    [ Cancel ]  [ Send Report ]  │
└─────────────────────────────────────────────────┘
```

- `report_title`; section `report_reason_header` with the four `report_reason_*` (an inline picker, none
  chosen at first); the comment `report_comment` (multi-line, at most 2000 characters); section
  `report_messages_header`: up to 20 rows — time and a one-line preview, a checkmark each — and the footer
  `report_messages_footer` (the section is absent when there are no messages, as for a Mini App); the
  switch `report_also_block` (on); **Cancel** and **Send Report** (`report_send`, disabled until a reason
  is chosen, a spinner while sending).
- iOS: a sheet with its own `NavigationStack` and a `Form`, Cancel and Send Report in the toolbar. macOS:
  a 480 pt sheet, `.formStyle(.grouped)`. Android: a full-screen dialog. Windows: a `ContentDialog`.
- Opened from a message's menu, that message is checked; from Contact Info, a contact request or a Mini
  App, none is.

#### 4.22.4 Block and report controls (all four)

- **Contact Info** (§4.15): two rows above **Remove Contact…**: `block_contact` (destructive,
  `hand.raised`) or, while blocked, `unblock_contact` (plain); and `report_contact`
  (`exclamationmark.bubble`).
- **Message menu** (§4.14.1, §4.14.2): `report_message` (`exclamationmark.bubble`) in the last group,
  before Delete, on other people's messages only.
- **Contact request**: **Block** (`block_button`) beside Accept and Decline; `report_contact` in its menu.
- **Mini App header**: an `ellipsis.circle` menu with `report_app` and `block_contact` for its bot (not
  on Server Admin).
- **A blocked contact's chat**: the composer's place holds a bar, `blocked_composer` and a bordered
  **Unblock**.
- **A message refused with `403 blocked`**: its bubble's failed footer (§4.8.3) with
  `exclamationmark.circle`; tapping it, or its menu, shows `blocked_by_peer`. No Retry.
- **Settings › Privacy & Security › Blocked** (`hand.raised`, the count as the value): avatar and name
  per row with **Unblock** (iOS: also the swipe action); `blocked_list_empty` when there are none.

#### 4.22.5 Devices, Erase, and the erased screen

```
 Devices                                        This device was erased
┌──────────────────────────────────────────┐   ┌──────────────────────────────┐
│ THIS DEVICE                              │   │         ( xmark.shield )     │
│  Anna's iPhone        This device        │   │   This device was erased     │
│ OTHER DEVICES                            │   │ The server's administrator   │
│  Anna's MacBook   Last active 5 min ago  │   │ erased TaoS on this device…  │
│                                [Erase…]  │   │ To use TaoS here again, …    │
│  Pixel   Erasing — waiting for the device│   │ ┌──────────────────────────┐ │
│ ERASED                                   │   │ │        Continue          │ │
│  Old iPad             Erased 3 Nov       │   │ └──────────────────────────┘ │
│ Lost a device? Erase it here: …          │   └──────────────────────────────┘
└──────────────────────────────────────────┘
```

- **Devices** (`devices_title`): iOS and Android Settings › Privacy & Security › Devices; macOS
  Settings › Account › Devices (a table); Windows Settings › Devices. Sections: this device
  (`devices_this`), the others (`devices_others`) — label, `devices_last_seen` with a relative time, or
  `devices_erasing` in orange while an order waits, and a destructive **Erase…** (`devices_erase`) — and
  the erased ones (`devices_erased_header`, each `devices_erased`). Footer `devices_footer`. iOS refreshes on appear and on pull.
- **Erase…** asks an alert: `devices_erase_confirm_title` with the label, `devices_erase_confirm_body`,
  **Erase** (`devices_erase_button`, destructive) and Cancel; a failure toasts the server's error. When
  the broker lists `key-rotation`, a successful order is followed by reissuing the keys (docs/client.md
  "Key rotation"), which toasts `keys_reissued` or `keys_reissue_failed`; the alert then also names the
  devices that would be left without the keys, if any (`keys_left_behind`, a paragraph of its own).
- **Reissue Keys…** (`keys_reissue`, destructive tint) under the device list when the broker lists
  `key-rotation`, with `keys_reissue_footer` below it: an alert `keys_reissue_confirm_title`,
  `keys_reissue_confirm_body` naming the devices that get the keys (`devices_this`, then the others'
  labels, comma-separated), then `keys_left_behind` for those left without them, if any, **Reissue**
  (`keys_reissue_button`, destructive) and Cancel.
- **The erased screen** (all four) has the Welcome page's layout: glyph `xmark.shield`, `wiped_title`,
  `wiped_body_admin`, `wiped_body_account` or `wiped_body_keys`, `wiped_next`, and **Continue** (`wiped_continue`) to the
  first run (§4.22.1). On the Mac it fills the main window. Windows draws Segoe Fluent's shield (it has no
  crossed one) above the same words, filling its window.

#### 4.22.6 Settings › Privacy & Security

- **iOS** (§4.16.1): a section **PRIVACY & SECURITY** (`settings_privacy`) between NOTIFICATIONS and
  ACCOUNT: **App Lock** (§4.22.2), **Devices ›** (§4.22.5), **Blocked ›** (§4.22.4). Devices and Blocked
  show only when the broker lists `device-wipe` / `blocks`.
- **Android**: the same section and rows in its Settings.
- **macOS** (§4.16.2): Settings › Account gains the groups **DEVICES** and **BLOCKED** (no app lock).
- **Windows**: Settings gains **Devices** and **Blocked** (no app lock).

#### 4.22.7 Frozen accounts (all four)

docs/client.md "Frozen accounts".

- **The frozen notice** has the erased screen's layout (§4.22.5): glyph `pause.circle`, `frozen_title`,
  `frozen_body`, `frozen_since` in secondary text when the date is known, and a bordered **Check Again**
  (`frozen_check`) that shows a spinner while it asks and then `frozen_still` under itself if the
  account is still frozen. It covers the whole app (iOS and Android full-screen, the Mac's main window,
  the Windows window); there is no way past it but the unfreeze. App lock (§4.22.2) still comes first.
- **A frozen contact**: `frozen_contact_badge` as a small grey capsule after the name in the chat list,
  the contact list and the We member list, the avatar at 50% opacity; Contact Info shows
  `frozen_contact_info` under the name and hides the call button; the chat's composer place holds a bar
  with `frozen_composer` (no button).
- **A message refused with `403 account_frozen`**: the failed footer of a blocked message (§4.22.4),
  showing `frozen_peer`. No Retry.

#### 4.22.8 A device left out of a key reissue (macOS, iOS, Android, Windows)

docs/client.md "Key rotation" (Left out; Contacts) and "Key pinning and the safety code".

- **The keys-left-out screen** has the erased screen's layout (§4.22.5): glyph `key.slash` (Android
  Material's `Key`/`KeyOff` equivalent), `keys_left_out_title`, `keys_left_out_body` in secondary text,
  then a destructive prominent **It was me — erase this device** (`keys_left_out_erase`) and a
  bordered **It wasn't me** (`keys_left_out_not_me`). It covers the whole app as the frozen notice
  does (iOS and Android full-screen, the Mac's main window); app lock (§4.22.2) still comes first.
  The erase button runs the erase at once (the person has just said yes) and the erased screen with
  `wiped_body_keys` follows. **It wasn't me** shows `keys_left_out_not_me_body` under the buttons, in
  secondary text, and keeps the screen. Identifiers: `keys-left-out`, `keys-left-out-erase`,
  `keys-left-out-not-me`, `keys-left-out-not-me-body`.
- **A contact's keys reissued** (accepted along its key chain): a dismissible banner at the top of the
  chat, above the timeline, in the place of the group key banner — `key.horizontal` glyph,
  `key_reissued_footnote` with the contact's name, and **OK** (`key_reissued_ok`). The verified badge
  is gone from the chat header, the chat list and Contact Info until the safety code is compared again;
  marking verified also removes the banner.
- **First keys without a bundle** (an unsigned hold): the changed-key footnote's place (§4.22.3) says
  `key_unsigned_footnote` with **Compare Safety Code** and **Accept Key** (`key_unsigned_accept`);
  Contact Info's pending-key section shows the same text and label. The composer works as for a
  changed key: messages wait until the hold ends. A toast `key_unsigned_toast` comes the first time.
- **We without a signed list**: a message sent in We stays in the outbox (the clock footer), with
  `we_membership_unknown` as the send's status, and goes out at a later retry once the admin's list
  applies.

#### 4.22.10 What others cannot draw (2026-12; macOS, iOS, Android, Windows)

docs/client.md "Blocking and reporting", "Replies", "Mini Apps and secret requests".

- **A blocked member's message** in We or a group takes its bubble's place as a quiet row
  (`TaoBlockedMessageNotice`): `hand.raised` + `blocked_message_collapsed` in `.caption`,
  `.secondary`, on the incoming side, then a borderless **Show** (`blocked_message_show`, a11y hint
  `blocked_message_show_hint`). Show reveals that message as usual for as long as the row lives; there
  are no buttons, reactions or secret button while it is collapsed. One's own messages never collapse.
- **A quote whose original is not held** (§4.8.6a): the name line reads "<peer or member> ·
  `reply_not_in_chat`", or `reply_not_in_chat` alone when the snapshot names anybody else.
- **The secret input sheet** (Mac sheet, iOS form) adds under the prompt a `lock` label in
  `.callout`, `.secondary`: `secret_answer_recipient` ("Your answer goes to <name> (<short id>)"),
  from the chat's contact, never from the request.
- **An open Mini App** has an app-owned strip over its page: `lock.open` + "<app> · <bot> ·
  `mini_app_not_e2e`" in `.caption`, `.secondary`, on `.bar`, two lines at most, then a divider. The
  app's name and the bot come from the launchpad's record of the instance (the button's title and its
  sender only when there is none). The page cannot draw over it.
- **A Mini App button** (`=>tao-mini-app:<id>`) is drawn only on a bot's message (the bot of a direct
  chat, a group's bot) or one's own preview; on anybody else's it is left out of the keyboard and the
  accessibility actions.

### 4.23 Accounts (Android)

Behaviour: [client.md "Several accounts"](client.md#several-accounts).

- **The switcher** is a bottom sheet, **Accounts**: for each account its photo, name, the server's host, the number of
  unread messages and a check mark on the shown one; then **Add Account** and the note `accounts_footer`. A tap shows
  the account. The row's menu has **Name on This Device**, **Move Up**, **Move Down**.
- **Ways in:** the **Accounts** row in Settings, under the profile (with their number when there are several); a long
  press on the Settings tab, which is also a named accessibility action; **Accounts** in the corner of a page that
  covers one account whole (frozen, stopped, unreadable).
- **A dot on the Settings tab** says that another account has something unread. Android's tab has a gear and not the
  person's photo, so the dot is on the gear.
- **Whose chats these are**, only with two or more accounts: the title of the chat list is the account's name, and the
  message field says **Message as NAME**.
- Switching makes the screens anew: no tab, scroll or open page of one account stays for another.
- **Add Account** is the first run with **Cancel** above it.
- **Sign Out…** in Settings › Account asks by the account's name. On the account's only device the text begins with
  that, and the button reads **Sign Out and Lose the Account**.
- The erase question of Settings › Devices adds that only this account is erased there.

Strings: `values*/accounts.xml` (en, ru, uk).

## 5. Platform-specific behaviour


#### 4.22.11 Confirming the device's owner (macOS, iOS, Android, Windows)

docs/client.md "Confirming the device's owner". No screen of TaoS's own: the system prompt
(Face ID / Touch ID / passcode on iOS, Touch ID / password on the Mac, `BiometricPrompt` on
Android) comes up **after** the action's own confirmation — Export Account Code (which has
none), **Erase** in `devices_erase_confirm_title`, **Reissue** in
`keys_reissue_confirm_title`, **Delete Account** in "Delete your account?" — and the action
runs only once it succeeds. Cancelled, nothing happens and nothing is said.

On a device without a passcode (screen lock) an alert takes the prompt's place, attached by
the view that started the action (`taoOwnerCheckWarning(_:for:)`: Devices for Erase and
Reissue, the Transfer section/page for the Baukode, the Delete Account section):

```
This device has no passcode                     (owner_check_no_passcode_title)
Anyone holding this device can do this. Set a passcode in the system settings
to protect your account.                         (owner_check_no_passcode_body)
                  [Cancel]   [Show Anyway | Continue Anyway]   (destructive)
```

**Show Anyway** for the transfer code, **Continue Anyway** for the others. Cancel (or Esc on
the Mac) is the default.

#### 4.22.12 Settings › Notifications › Hide message text (iOS, Android)

Under the Notifications row (iOS §4.16.1's NOTIFICATIONS section; Android Settings ›
Notifications) a switch **Hide message text in notifications** (`notifications_hide_text`,
off), with the footer `notifications_hide_text_footer` "Notifications show who wrote, but
not what." The Mac has no switch: its notifications never show message text.

#### 4.22.12a Settings › Privacy & Security › Show Chats in the Share Sheet (Android)

Under the app lock a switch (`share_suggestions`, on) with a footer that says what Android learns and when it goes
(`share_suggestions_footer`). Android 9 has no such targets and no switch. client.md "Chats in the share sheet".

#### 4.22.13 An unconfirmed order (macOS, iOS, Android, Windows)

docs/client.md "Signed orders". The server refuses this device as erased, or its account as
deleted, but gives no order signed by the account or by the server admin.

```
          ( exclamationmark.shield )
     The server asks to erase this device           (order_unconfirmed_wipe_title)
  The order is signed neither by your account
  nor by the server's administrator. Nothing        (order_unconfirmed_wipe_body)
  was erased: …
  The server names its administrator.               (order_unconfirmed_by_admin | _by_account)
  ┌──────────────────────────────────────────┐
  │           Erase This Device              │      (order_unconfirmed_erase, destructive)
  └──────────────────────────────────────────┘
  ┌──────────────────────────────────────────┐
  │                 Keep                     │      (order_unconfirmed_keep, bordered)
  └──────────────────────────────────────────┘
```

- **The screen** is the keys-left-out screen of §4.22.8 — the same view and state, with a kind:
  left out, an unconfirmed wipe or an unconfirmed deletion. Glyph `exclamationmark.shield`
  (Android Material's `GppMaybe`). For a wipe: `order_unconfirmed_wipe_title`,
  `order_unconfirmed_wipe_body`, then `order_unconfirmed_by_admin` or
  `order_unconfirmed_by_account` by `by`, and **Erase This Device** (`order_unconfirmed_erase`). For a
  deletion: `order_unconfirmed_delete_title`, `order_unconfirmed_delete_body` and **Remove from This
  Device** (`order_unconfirmed_remove`). Both end with a bordered **Keep** (`order_unconfirmed_keep`).
  It covers the whole app as §4.22.8 does; app lock (§4.22.2) still comes first.
- **Erase This Device / Remove from This Device** asks the owner check (§4.22.11) and then erases
  (the erased screen follows, `wiped_body_admin` or `wiped_body_account` by `by`) or leaves the
  account (the first run follows). Cancelled, the screen stays.
- **Keep** hides the screen until the next launch. The chats and history read as usual; nothing
  reaches the server; the status line (macOS and iOS `status`, Android's connection line) says
  `order_unconfirmed_status`.
- Identifiers: `order-unconfirmed`, `order-unconfirmed-erase`, `order-unconfirmed-keep`.
- **A key reissue without proof** changes no screen: `key_rotated_unproven` goes to the status line
  and the activity log.
- **The iOS extension**, for a wipe push it cannot check: the notification `push_wipe_unconfirmed`.

#### 4.22.14 The admin signs an order (macOS, iOS, Android, Windows)

docs/client.md "Signed orders", the admin's client. A native alert (a dialog on Android), one per
order, over whatever is open; never inside the Server Admin Mini App:

```
Sign the erase?                                     (order_sign_wipe_title)
Sign the order to erase “Petya's iPhone” of Petya (Os77…zzF)?
Until you sign, the device is only cut off from the server
and keeps its data.                                 (order_sign_wipe_body)
                    [Not Now]   [Sign]
```

- A deletion: `order_sign_delete_title` "Sign the deletion?", `order_sign_delete_body` with the name
  and short id.
- **Sign** (`order_sign_button`) asks the owner check (§4.22.11), then signs and sends; a failure
  toasts the server's error. **Not Now** (`order_sign_later`, the cancel) asks again at the next
  launch.

#### 4.22.15 Moving the account with a code (macOS, iOS, Android, Windows)

docs/client.md "Moving the account with a code (transfer v2)"; docs/protocol.md "Account transfer
v2". On a broker with `transfer-v2` this replaces the QR code of §4.18 on both devices; without it §4.18
is unchanged.

**The device with the account** (Settings › Account › Transfer to Another Device, where §4.18's QR code
is). **Export Account Code** → the owner check (§4.22.11) → the same white card (220 pt, a11y
"Account transfer code") with the link as its Baukode, and under it:

```
Scan this code with TaoS on your new device.       (transfer_v2_scan_hint)
Waiting for the new device…                         (transfer_v2_waiting)
[Copy Link]                                         (transfer_v2_copy_link)
```

and the ten-minute line of §4.18. When a device joins, a native alert (Android `AlertDialog`) over
whatever is open:

```
Add “MacBook”?                                      (transfer_v2_add_title)
The new device must show the code 090 718. Add it
only if it shows the same code: it gets this
account.                                            (transfer_v2_add_body)
                    [Cancel]   [Add]
```

- **Add** seals and sends; the card says "Sending…" (`transfer_v2_sending`) until the new device has
  the account, then hides with the success toast "The account is on “MacBook” now."
  (`transfer_v2_delivered`).
- **Cancel**, leaving the page or the ten minutes cancel the rendezvous and hide the card.
- A join whose proof does not hold: error toast "Somebody else answered this transfer code. Nothing
  was sent. Show a new code." (`transfer_v2_wrong_answer`), and the card hides.
- No v1 QR code is shown on such a broker, and there is no "old version" button (3.6-1).

**The new device.** Wherever a transfer code or link is read (§4.18 import, the first run's **Transfer
from Another Device** §4.22.1, the deep link), a v2 link opens a waiting sheet (iOS, macOS) or
dialog (Android):

```
Code 090 718                                        (transfer_v2_code_title, digits in monospaced
Confirm this code on your other device.              large type, grouped 3 + 3)
                                                    (transfer_v2_code_body)
                    [Cancel]
```

- Once the payload arrives the sheet closes and §4.18's import goes on: its questions (a link on an
  empty device asks **Use this account?**), toasts and landing.
- Errors close the sheet with an error toast: "This transfer code was already used. Show a new one on
  the other device." (`transfer_v2_taken`), "The other device cancelled the transfer."
  (`transfer_v2_cancelled`), "This transfer code has expired. Show a new one on the other device."
  (`transfer_v2_expired`), "This transfer did not come through. Show a new code on the other device."
  (`transfer_v2_unreadable`), and for a link that does not parse "This is not a TaoS transfer code."
  (`transfer_v2_not_a_link`).

#### 4.22.16 Keys that cannot be read (macOS, iOS)

In place of the start screens when the space is damaged (docs/client.md "When an identity is
missing"): on the Mac in the detail pane, on the iPhone the whole screen.

- `key.slash`, 56 pt light, `.secondary`, hidden from VoiceOver; the title `space_damaged`,
  "This account's keys can't be read on this device." (`.title2.semibold`); the body "Nothing
  was changed. Restart the device and open TaoS again. If that does not help, remove the
  account here and transfer it from another device." (`.body`, `.secondary`).
- **Remove Account from This Device…** (destructive) asks "Remove the account and its messages
  from this device?", with what is lost ("What only this device holds, such as drafts and
  unsent messages, is lost. The server keeps the account."), **Remove** and **Cancel**. Remove
  erases this space and starts the first run. Nothing else on the screen changes anything.

#### 4.22.17 Accounts (macOS, iOS)

Behaviour: client.md "Several accounts". With one account nothing below is visible but the ways in.

- **iPhone, iPad.** Settings, under the profile card: the row **Accounts** (`person.2`), with several the count and a dot when
  another has unread messages. A long press on the iPhone's Settings tab opens the same. The sheet: avatar 40, name, server host, unread
  count, a check mark on the one shown, then **Add Account**; `accounts_footer` below. **Edit** orders the list and turns the names into
  fields for **Name on This Device**. The Settings tab's badge counts the other accounts' unread, the Chats tab's this one's. With several, the chat list's
  title is the account's name.
- **Mac.** A menu under the avatar at the foot of the sidebar, with the dot, and the menu **Account** in the menu bar: "Work — host (3)",
  a check mark, ⌃1…⌃5, **Add Account…**. **Name on This Device** is in Settings › Account. The Settings, Thread and
  main windows follow the account shown; a Mini App's window stays with its own.
- **The composer** says `composer_as` ("Message as Work") with several accounts.
- **A call** (its card, screen, window and pictures) stays over whichever account is shown; the phone and video
  buttons of every account are disabled while it lasts.
- **Add Account** is the first run under a bar with **Cancel**. The sixth says `accounts_limit`.
- **A screen that covers the account** (frozen, keys left out, damaged, an invitation refused) has a bar with the switcher's menu at the top.
- **`choose_account`**: a dialog of the accounts, the shown one first, for a contact link that names no server.
- **Sign Out…** is the last row of Settings › Account, above Delete Account. Its question has a destructive **Sign Out**; the hard warning's
  says **Lose the Account**, the offline one's **Sign Out Anyway**.
- **Erase…** another device adds `erase_one_account_note` to its question.
- **The share sheet's window** shows the sending account under the chat's name with several.
- **Demo:** `-TaoSDemoAccounts <2…5>`, with `-TaoSDemoAccountsSheet YES`, `-TaoSDemoAddAccount YES`,
  `-TaoSDemoSignOut row|warning|only|offline` (on Settings) or `-TaoSDemoCover frozen|damaged`.

| Id | English | Русский | Українська |
|---|---|---|---|
| `accounts` | Accounts | Аккаунты | Акаунти |
| `account_add` | Add Account | Добавить аккаунт | Додати акаунт |
| `account_local_name` | Name on This Device | Название на этом устройстве | Назва на цьому пристрої |
| `accounts_limit` | This device already has %d accounts. (plural) | На этом устройстве уже %d аккаунтов. | На цьому пристрої вже %d акаунтів. |
| `accounts_footer` | All accounts receive messages at the same time. The servers are not told about each other, but both see the same phone's address and notification token. | Сообщения приходят во все аккаунты сразу. Серверы не узнают друг о друге, но видят один и тот же адрес и токен уведомлений телефона. | Повідомлення надходять до всіх акаунтів одразу. Сервери не дізнаються один про одного, але бачать ту саму адресу й токен сповіщень телефону. |
| `composer_as` | Message as %@ | Сообщение от «%@» | Повідомлення від «%@» |
| `choose_account` | Which account? | Для какого аккаунта? | Для якого акаунта? |
| `erase_one_account_note` | Only this account is erased there. Other accounts on that device stay. | Там будет стёрт только этот аккаунт. Другие аккаунты на том устройстве останутся. | Там буде стерто лише цей акаунт. Інші акаунти на тому пристрої залишаться. |

#### 4.22.18 Muting a chat; Reply and Mark as Read in a notification

docs/client.md "Muting a chat" and "Acting on a notification"; all of it only while the broker lists `chat-mute`. Written with the
Android client.

- **The row's menu** in Chats: after Mark as Unread, **Mute** opens **For an hour**, **Until morning**, **Forever**; a muted chat has
  **Unmute** there, which acts at once. A muted row has a crossed bell after the name (`bell.slash.fill`, Android
  `NotificationsOff`, Segoe Fluent `E7ED`), in the secondary colour, read as `muted_label`, and its unread badge is grey. The app's badge
  makes no difference. iPhone swipe actions stay as they are.
- **Contact Info, a group's page and We's page** have a row **Notifications** with the state: `notifications_on`, `mute_until` or
  `muted_forever`. It opens the three choices, and Unmute when muted; `mute_footer` stands under it, and `muted_by_admin` before that when the
  admin set it — it changes like any other. We's page on Android opens by a tap on We's header and has only this row.
- **`mute_until`** says the time when the end is today or tomorrow before noon, else the date and the time, in the system's format.
- **The chat's header** has the same small bell after the title, and nothing else.
- Saved Messages, the Server feed and Server Admin have none of it.
- **The Server feed** says `system_chat_muted_until`, `system_chat_muted` or `system_chat_unmuted`; a tap opens the chat.
- **A message's notification** has **Reply** (typed in place) and **Mark as Read**; only the second where this account cannot write.
  `unlock_to_reply` and `reply_not_sent` are notifications of their own in the chat's name; a tap opens the chat, behind the lock when it is due.

### 5.1 macOS

#### 5.1.1 Menu bar (`.commands { TaoCommands(model:) }`) — every existing shortcut becomes discoverable (UX-51)

Menu items are enabled through `@FocusedValue(\.taoChatContext)`, published by the key main window's root via `.focusedSceneValue`. In the Settings window, in sheets and when no chat is selected, the chat items are therefore **disabled**, and a menu key equivalent can never act behind modal UI. The **new** key equivalents are ⇧⌘N (New Chat, because ⌘N stays New Window) and, later, ⌘E (Open in Editor, §4.10.1); every other key equivalent below already exists today in the key monitor.

| Menu | Item | Shortcut | Action / notes |
|---|---|---|---|
| TaoS | Settings… | ⌘, | native `Settings` scene (kept) |
| File | New Window | **⌘N** | native `WindowGroup` item — **kept** (M-KB-09 / M-APP-07) |
| File | New Chat… | ⇧⌘N | directory sheet (`CommandGroup(after: .newItem)`) |
| File | Add Contact… | — | `beginAddingContact()` |
| File | Share My Contact… | — | `beginSharingContact()` |
| File | Close Window | ⌘W | native |
| Edit | Undo / Redo | ⌘Z / ⇧⌘Z | native in composers (kept) |
| Edit | Paste | ⌘V | text → composer; photos and videos → staged, the field's own Paste too (the key monitor handles ⌘V first, §5.1.3) |
| Edit | Emoji & Symbols | ⌃⌘Space | native |
| **Chat** | Go to Chat List | ⌘J | mirrors the monitor (M-KB-03) |
| Chat | Search | ⌘K | mirrors the monitor (M-KB-05) |
| Chat | Go to Message Field | ⌘L | mirrors the monitor (M-KB-04) |
| Chat | Go to Thread Reply | ⌘; | enabled only while a thread inspector is open (M-KB-06) |
| Chat | Open in Editor | ⌘E | the focus editor (§4.10.1) of the focused composer, else of the open chat; in a composer the editor's key monitor takes ⌘E first |
| Chat | Record Voice Message | ⌘R | *holding* ⌘R = push-to-talk via the monitor (M-KB-07, kept); *clicking the menu item* uses the accessibility toggle (§4.10: start → Cancel/Send bar → stop and send), because a menu click cannot be held |
| Chat | Mark as Unread / Mark as Read | — | `markChatUnread` / `markChatRead` (G-08) |
| Chat | Pin Chat / Unpin Chat | — | `setChatPinned` (G-04) |
| Chat | Contact Info | — | toggles the inspector in info mode (G-16) |
| Chat | Open Thread in New Window | — | enabled while a thread is open |
| Chat | Close Thread | (Esc in the thread composer) | `closeThread()` |
| Chat | Jump to Latest · Jump to First Unread | — | no shortcut (⌘↓ belongs to the text view) |
| Chat | Remove Contact… | — | §4.14.6 |
| View | Show / Hide Sidebar | ⌃⌘S | native |
| Window | Thread | — | the item SwiftUI adds for `Window("Thread")` (kept; empty state if no root) |

#### 5.1.2 Keyboard map (kept + the few changes)

| Keys | Context | Action | Engine | Status |
|---|---|---|---|---|
| ⌘V | main window (no sheet); the pasteboard holds photos or videos ([client.md](client.md) "Copy and paste of photos and videos") | **stage** them in the focused composer (thread composer if it is first responder, else main) | the window's monitor | **Changed** (was: only when the first type was an image, one image, no videos) |
| ⌘V | Thread window (no sheet); photos or videos | stage into that window's thread composer | the Thread window's monitor | **Changed** (was: sent to the main chat) |
| ⌘V | text; text listed before a picture (spreadsheet cells, rich text); files that are neither photos nor videos | normal text paste | passes through | **Changed** (UX-29: spreadsheet cells no longer become images) |
| ⌘V / ⌘J / ⌘L / ⌘K / ⌘; / ⌘R | Settings window, or any window with a sheet open | nothing custom: ⌘V is a normal paste; the others pass through | monitor does not act | **Changed** (M-KB-01 PRESERVE "seen in every app window": custom keys no longer act on the main window from behind Settings or sheets, UX-29/51) |
| ⌘J | main window | focus the chat list; select the first filtered chat if none | monitor + `RosterFocusBridge` (scoped, §5.1.4) | kept |
| ⌘L | main window | focus the composer; with no chat selected, first select and commit the top chat | monitor | kept (explicit replacement of the hidden `contacts.first` fallback) |
| ⌘K | main window | focus sidebar search | monitor → `rosterSearchFocusRequest` → `searchFocused` | kept |
| ⌘; | main window | focus the inline thread composer; passes through when none | monitor | kept |
| hold ⌘R / release R | main window or Thread window, with a selected chat | recording starts on keyDown into the main selected chat (as today, also from the Thread window); release = stop + send to the chat captured at start; a release < 0.5 s after recording started discards. Repeats swallowed; only the starting R keyUp consumed. With **no chat selected ⌘R passes through**. | monitor | kept + **Changed** (G-26 timer, too-short discard, target at start; G-29 no silent recording into `contacts.first`) |
| Esc while ⌘R-recording | main window | cancel (discard) the recording; the pending R keyUp is swallowed | monitor | new (G-26 cancel) |
| Esc while an incoming voice message auto-plays | main window or Thread window | stop the arrival (`stopIncomingAudio()`); consumed before the composer sees it | monitor | new (§4.12 "Stop"; a later fix) |
| Return / keypad Enter | chat list focused | `commitRosterSelection()` | monitor | kept |
| ↑ / ↓ | chat list | change the selection (switches chat, marks read) | native `List` | kept (deliberately) |
| Return | search field | open the first match, clear, focus composer | `.onSubmit(of: .search)` | kept |
| Esc | search field | clear the search | `.searchable` | new (native behaviour of the system field) |
| Return · ⌘/⌥/⌃+Return | composers | send / submit edit; never during IME composition | `MessageTextView.keyDown` | kept + IME fix |
| ⇧Return | composers | newline | same | kept |
| ↑ | an empty composer | edit the last sent message of that chat or thread (§4.10) | same | new |
| ⌘E | composers (any window, no sheet) | open the focus editor with the text, caret and selection (§4.10.1); its window to the front when open | `TaoFocusEditorController`'s monitor | new |
| ⌘E / Esc | focus editor | close it and go back to the composer, which gets the caret (Esc not during IME composition) | same | new |
| Esc | main composer | cancel the edit (restores the pre-edit draft) | `onCancel` now passed to the main composer | new (part of the edit accessory) |
| Esc | thread composer | cancel the edit if any, else close the thread / detached window | same | kept |
| ⌘Z / ⇧⌘Z | composers | undo / redo | native | kept |
| ⌘C / ⌘A | expanded large text, selectable text | copy / select all | native | kept |
| Return / Esc | sheets and dialogs | default / cancel action (Add Contact "Add" or "Add Bot" by focused field / "Cancel"; Share My Contact "Close"; confirmations) | `.keyboardShortcut(.defaultAction / .cancelAction)` | improved (UX-54) |
| Esc / Space | Quick Look | close | QL panel | native (replaces the preview sheet's Done/Esc) |
| ⌘, / ⌘N | app | Settings / New Window | native | kept |
| ⇧⌘N | app | New Chat | menu key equivalent | new (the only new shortcut) |

#### 5.1.3 Key monitor — the single engine for custom shortcuts (M-KB-01)

- `TaoKeyboardShortcutBridge` (a local `NSEvent` monitor for `.keyDown`/`.keyUp`) **stays the implementation** for ⌘V, ⌘J, ⌘L, ⌘K, ⌘;, hold ⌘R and Return-in-list, so every current semantic survives. It keeps the hardware key codes 9/38/37/40/41/15/36/76 (+ 53 Esc for the ⌘R cancel), auto-repeat swallowing, the rule that only `.command` membership is checked, removal in the coordinator's deinit, and one monitor per main window.
- **Own-window scoping (new):** each bridge instance learns **its own** `NSWindow` from a zero-size `TaoHostWindowReader` (`NSViewRepresentable` whose `NSView` reports `window` from `viewDidMoveToWindow`), and acts only when `event.window === ownWindow` **and** `ownWindow.attachedSheet == nil`. With two main windows, each monitor therefore handles only its own window's events and nothing fires twice. The **Thread window** gets its own bridge instance (mode `.threadWindow`) that handles only ⌘V (stage into its composer) and hold ⌘R (records into the main selected chat, as today); ⌘J/⌘L/⌘K/⌘; pass through there. Settings and every sheet get normal keys (UX-29/51). The image-⌘V branch additionally requires the first responder to be a composer text view, or a non-text view.
- **Menu mirror:** the Chat menu items carry the same key equivalents. Local monitors see key events before menu key equivalents, so a consumed event can never double-fire. When the monitor passes an event through (e.g. ⌘; with no thread), the corresponding menu item is disabled.
- **Lost keyUp (UX-40 / M-KB-07 BUG):** on `NSApplication.didResignActiveNotification` during a ⌘R hold, the recording **switches to the toggled state** (Cancel/Send bar visible, §4.10) instead of running invisibly or sending by surprise.

#### 5.1.4 Focus bridges (UX-52 hardening, no behaviour change)

- **⌘J** keeps `focusRoster()` → `rosterListFocusRequest` → `RosterFocusBridge`. The bridge is now attached as the sidebar `List`'s `.background` and finds its table by walking **up from itself** to the nearest ancestor that contains an `NSTableView` / `NSOutlineView`, never by a depth-first search from the window's content view. It records that table's identity.
- **"List focused" for Return** = the key window's first responder is **that recorded table** (not any table in the window), so adding other Lists or Tables cannot hijack Return.
- The bridge is **kept** (decided); it is not replaced by `@FocusState` on the `List`.

#### 5.1.5 Hover & pointer

- The bubble hover bar (§4.8.7), full-date tooltips on times, delivery tooltips "Sending..." / "Sent" / "Read" (kept words), reaction-chip tooltips "You and Mom reacted with ❤️", and pinned-bar tooltips showing the full preview.
- Kept `.help` strings: "Jump to latest", "Send", "Attach", "Remove attachment", "Hold to record voice message" / "Release to send voice message", "Play audio" / "Pause audio", "Open thread in new window", "Close thread", "Sent", "Read", "Copy Account ID", "Close" (sheet close buttons), plus the toolbar tooltips "Share my contact", "Add bot or contact", "Open settings".
- Links use `.pointerStyle(.link)` (macOS 15).

#### 5.1.6 Drag & drop (M-ATT-06, G-27)

- `.onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform:)` over the chat detail (iOS 14 / macOS 11; the item providers are loaded as file URLs exactly as today's `sendDroppedAttachment(from:)` does). The Transferable `dropDestination(for:action:isTargeted:)` is not used (marked deprecated in the 26 SDKs; its replacement is 26-only). While targeted, a visible target: a 2 pt dashed `accentText` inset (radius 16, 12 pt inset) and a centred glass capsule "Drop to attach to Mom". This fixes "no drop highlight" (UX-30).
- **Every dropped file** → the main composer's tray (§4.10 ③), in the order dropped (`stageDroppedFiles(_:into:)`; kind "video" rule kept, a movie joins once converted), up to 10; the rest are refused with one toast. A second drop adds to the first. The tray goes as one message (**Changed**: several files used to open a "Send N items" sheet that sent one message per file).
- Drops over the **thread inspector or the Thread window** (their own `.onDrop`, which wins over the detail's because it is the innermost target) stage into that thread composer; several files open the same sheet in thread mode (`sendThreadFilesSeparately(_:caption:root:)`, §4.11) (**Changed**; they used to go to the main chat).
- Refused while editing (toast "Finish editing before sending attachments.", kept string) and with no chat selected (no drop target is shown).
- Edit › Paste (`onPasteCommand(of: [.image])`, macOS-only API) stages the same way; the thread view has its own `onPasteCommand` (M-ATT-07 changed).
- There is no drag *out* of bubbles (not built, §9).

#### 5.1.7 Windows & Dock

- The main window is 860 × 560 minimum; the sidebar collapses and the inspector is resizable. The Thread window is single-instance (kept) with restoration disabled (kept). Each main window still starts its own session loop and `taos://` links may open another main window (known issues, G-30 out of scope; the redesign opens no extra windows by default).
- Dock badge = total unread. While the app is inactive, the selected chat accrues unread, and it is marked read on activation (G-09).
- **Windows**: the same minimum (never more than the monitor's work area). The window opens where it was closed, at its size and maximized if it was, brought wholly inside the work area; centred when that monitor is gone. The total unread is a red overlay number on the taskbar button (`99+` above 99) and stands in the tray icon's tooltip.
- **Windows, the keyboard**: the composer has it after a chat is opened and after a message is sent, the thread's composer after a thread is opened or a reply sent. A dialog or another text box in use keeps it.

### 5.1a Windows (WinUI 3)

- **Calls** (switched off, so no buttons yet): the card is a bar over the chats; the pictures have a window of
  960 × 540, at least 480 × 270, whose close button hangs up. A lost connection blurs the picture with acrylic, and darkens it where Windows
  draws none (transparency effects off, battery saver).
- **The thread window** is one for each account. What a message in it opens — a dialog, a video — stands over the main
  window, which comes forward.
- **Custom colours** (§2.10): the base is picked from a menu, and Save applies them.
- **Ringing** while nobody is at the window: a Windows incoming-call notification with Decline, Answer and Answer with video.
- **Keys**: Ctrl+1…5 accounts, Ctrl+K the chat filter, Ctrl+J the chat list, Ctrl+L the composer, Ctrl+; the open thread's field.
- **Accounts**: the switcher is a menu at the chat list; Add Account is the first run under a bar with Cancel.

### 5.2 iOS / iPadOS

#### 5.2.1 Gestures

| Gesture | Where | Result |
|---|---|---|
| Tap row | Chats | open chat |
| Swipe row → (leading) | Chats | Unread/Read (full swipe), Pin/Unpin |
| Swipe row ← (trailing) | Chats | Remove (confirmation) |
| Long-press row | Chats, Contacts | context menu (+ mini-chat preview in Chats; does not mark read) |
| Pull down | Chats, chat timeline | refresh (poll) + result toast (kept I-LIST-04, I-MSG-05) |
| Tap header | Chat | Contact Info |
| Tap **Talk** | Chat header | Walkie-Talkie |
| Double-tap bubble text | Chat, thread | open the thread (kept I-BUB-04) |
| Long-press bubble (incl. images) | Chat, thread | system context menu with bubble preview + reaction palette (the G-36 quick bar) |
| **Swipe bubble ←** | Chat, thread | the chat's default reply: Reply (people, Saved, We, groups, the thread panel) or Reply in Thread (bot chats, roots) (§4.8.6 — `UIGestureRecognizerRepresentable`, horizontal dominance, leftward only) |
| Swipe from the left edge / content back swipe (26) | Chat, info | back (system; never competed with) |
| Drag timeline | Chat, thread | interactive keyboard dismiss (kept) |
| Tap timeline | Chat, thread | hide the keyboard (simultaneous with the bubble's own taps; §4.10 "Keyboard") |
| Tap image / file / voice / link / chip / "N Replies" | bubble | viewer / Quick Look / play-pause / open / toggle / thread |
| Long-press reaction chip | bubble | who reacted |
| Hold mic · slide ← | composer | push-to-talk · cancel (a quick tap is a too-short hold and sends nothing) |
| Hold the big button · slide away | Walkie | push-to-talk · cancel |
| Pinch / double-tap / swipe ↓ / swipe ←→ | media viewer | zoom / 1× ↔ 2.5× / dismiss / next-previous |
| Pointer hover over a bubble (iPad with trackpad/mouse) | Chat, thread | hover bar with React / Reply in Thread / More (§4.8.7) |

Every gesture has a visible or VoiceOver twin (principle 6); the recording toggle for VoiceOver, Switch Control and Voice Control is the mic's accessibility action (§4.10).

#### 5.2.2 Keyboard handling (invariants)

- The composer is the existing UIKit bridge with all its stability rules (text written only when different, height clamp applied async with a 0.5 pt threshold, never resigns in `updateUIView`) and exactly the four edits listed in §4.10. Its `text` binding reads and writes the model's per-contact composer state (G-05), and **writes are equality-gated** (an identical text is never republished).
- Software Return = newline; the Send button sends (**Changed**). Hardware keyboard: Return sends, ⇧Return inserts a newline, Esc cancels an edit (in a thread with an empty composer, Esc closes the thread sheet). No other key commands are added (no `.commands`, no ⌘-shortcuts on iPad; I-COMP-05 "no shortcuts" otherwise kept).
- Keyboard avoidance comes from `safeAreaBar` / `safeAreaInset`; the timeline stays pinned to the bottom when it was near the bottom (growth-follow rule, which reads `contentInsets.bottom`).
- Opening a thread resigns the main composer (kept); the thread composer auto-focuses (kept). Edit focuses the composer (new). Chat open does not auto-focus on iPhone, but does on iPad when a hardware keyboard is attached.

#### 5.2.3 iPad specifics

- Split view + me-bar + inspector as in §3.4; column-relative bubble widths; the composer grows to 8 lines.
- **Pointer:** `.hoverEffect(.highlight)` (iOS-only API) on toolbar and composer buttons; the hover bar (§4.8.7) appears on bubbles under a pointer.
- **Drag & drop in** (G-27): one `.onDrop(of: [.image, .movie, .fileURL, .item], isTargeted: $isDropTargeted, perform:)` on the chat detail delivers `[NSItemProvider]` to `stageDroppedItems(_:for:)`, which stages every item in the tray, up to 10 (it revives the dead `sendPastedImage(from:to:)` provider code as staging), as the Mac does. iOS threads take no attachments, so the thread sheet/inspector has no drop target.
- **Multiple windows:** every window mirrors the model-owned navigation (§3.4, §3.6); composer state is keyed by contact (G-05), so a draft is the same in every window that shows that chat. Everything else global (thread selection, recording, scanner flags, one polling loop per window) is unchanged and out of scope (G-30).
- Walkie-Talkie stays a full-screen cover; sheets use `.presentationSizing(.form)`.

---

## 6. Accessibility & localization

### 6.1 VoiceOver, Voice Control, keyboard access

**Every existing label, hint and tooltip is kept verbatim** (M-A11Y-01, I-A11Y-01); new elements get new labels, but no existing label is renamed:
- connection status: iOS lamp label "Connected" / "Offline" (+ the new "Updating") with the latest status as its value, which keeps the combined "Connected|Offline, <status>" reading; Mac dot label = its text;
- unread badge "<n> unread"; presence "Online"; "Jump to latest";
- thread link "Open thread, <summary>";
- images "Open image" / "Open <alt or filename>" with `.isButton` and the filename as value (one label layer only; the three stacked Mac layers are merged, UX-72);
- audio: "Play" / "Pause" (Mac, help "Play audio" / "Pause audio") and "Play Audio" / "Pause Audio" (iOS); the duration is the `accessibilityValue`, never part of the label;
- "Attach"; "Send"; "Send Thread Reply"; "Remove attachment" / "Remove Attachment";
- recording: "Record Voice" / "Stop Recording" with the hint "Hold to record and send a voice message" (iOS) and help "Hold to record voice message" / "Release to send voice message" (Mac) — still accurate, because holding remains the pointer/finger way to record (§4.10);
- walkie: "Record Audio" / "Stop Recording", hint "Hold to send an audio message to <name>", default toggle action;
- "Close" (the icon-only close buttons of the Mac Add Contact and Share My Contact sheets, the iOS scanner, walkie and thread); Baukode "My TaoS contact Baukode"; "Copy Account ID";
- roster row "Open chat with <name>, <preview>, <time>, N unread", now extended with ", pinned", ", bot", ", typing", ", draft" where they apply, hint "Opens chat";
- "<name> avatar" (hidden when redundant next to the name);
- tick tooltip and label "Sent" / "Read" (kept; pending "Sending...").

**New / fixed**

| Element | Label / value | Traits & actions |
|---|---|---|
| Bubble (`.accessibilityElement(children: .contain)` with a labelled content element) | "<Outgoing\|Incoming> message, <preview>, <time>[, pending\|sent\|read][, edited][, reactions: heart from you and Mom][, thread with N replies]" (I-BUB-07 format kept — its "pending\|sent" words — and extended) | custom actions: React… (opens the accessible 8-emoji palette), Reply in Thread, Open Thread, Copy, Select Text, Edit, Pin/Unpin, Play/Pause, Open (image/file), Share, Save, one action per bot button ("Answer: Yes please"), Show Reactions. Bot buttons, the play button, the thread link and reaction chips stay separately focusable (fixes `children: .ignore`, UX-71). VoiceOver double-tap = activate = open media / play voice when present, else no-op; it is never the quick reaction. |
| Delivery glyphs / reaction chips / typing | "Sending..." / "Sent" / "Read"; "Heart, you and Mom" + hint; "typing" | labelled (UX-72) |
| Composer mic | "Record Voice" / "Stop Recording" (kept) | a real `Button`; the default action toggles (start → stop and send, §4.10); new custom action "Cancel Recording"; **Magic Tap** (`.accessibilityAction(.magicTap)`, iOS only inside `#if os(iOS)` — unavailable on macOS, where Chat › Record Voice Message is the equivalent) toggles recording anywhere in a chat (fixes UX-40, G-26) |
| Day capsule, "Unread Messages" | text | `.isHeader` → the Headings rotor jumps by day |
| **Rotors** (chat) | "Unread Messages", "Voice Messages", "Pinned Messages" | `accessibilityRotor` over the message ids |
| Chat header | "Weather, Bot, online" (a person: just the name) | `.isButton`, hint "Shows contact details" |
| Talk, lamp, ✎, `+`, mic, jump, tab bar items | icon-only or compact | `accessibilityShowsLargeContentViewer` |
| Swipe-to-thread, double-tap, hover bar | — | every one has a menu or action equivalent |
| Incoming message in the open chat | — | polite announcement "Mom: See you at 7" (`AccessibilityNotification.Announcement`), throttled to one per 3 s; streaming deltas are not announced, only "Weather replied" when a stream finishes in the open chat; a bot's quiet message (§4.8.13) is never announced |
| Recording start / sent / cancelled; toasts | — | announced; errors also play the `.error` haptic |
| Origin caption (§4.8.12) | "from the browser" (or the sender's label); hint = the label for a known surface | one combined element under the bubble |
| Other Apps switch (§4.15) | "Show my messages from other apps here", on/off | a standard switch; disabled while the server answers |

- **Dynamic Type (iOS):** all text uses text styles; avatar and icon sizes use `@ScaledMetric` capped at 1.5×. At accessibility sizes: the chat-row time moves under the name and names wrap to 2 lines; the header shows the name on 2 lines with the status hidden (moved into the a11y label); the bubble max width → 90 %; bot keyboard rows fall back to 1 button per row; the composer keeps ≥ 44 pt targets and grows to 3 lines before scrolling; the Talk capsule becomes icon-only. There is no in-app text-size preference; the system setting is the one control (§9).
- **macOS text size:** message text is a fixed 14 pt (13 pt system default is too small for a messenger); there is no in-app scale (§9).
- **Contrast:** custom tokens ≥ 4.5:1 (§2.1); Increase Contrast switches to the IC columns and strengthens strokes.
- **Reduce Motion:** as in §2.8. **Reduce Transparency:** glass becomes opaque automatically; custom materials become `secondarySystemBackground`.
- **Differentiate Without Colour:** unread uses a number; presence also appears as text ("Bot · online"); delivery uses glyph shapes; bots use shape plus the "Bot" text; errors use an icon plus text; the recording state shows a timer plus text.
- **Smart Invert:** photos, avatars and Baukodes use `.accessibilityIgnoresInvertColors()`.
- **Voice Control:** `.accessibilityInputLabels` — Send ["Send", "Send message"], mic ["Record", "Voice message"], ✎ ["New chat", "Compose"], Talk ["Talk", "Walkie-Talkie"].
- **Keyboard:** Full Keyboard Access (iOS) reaches every control. On the Mac every action is in a menu. The list, timeline and composer are separate focus groups (⌘J / ⌘L).

### 6.2 Localization readiness

- **String Catalogs** (`Localizable.xcstrings`) in both targets. `TaoUI.swift` uses `String(localized:comment:)` with the main bundle, so each app's catalog supplies its strings; the shared strings must be added to both catalogs. English is the development language. **Russian** is the first translation, and every count uses catalog plural variants (one/few/many/other): "N Replies", "N unread", "Imported N contacts", "N new messages", "N messages cached".
- **No text without a translation:** `scripts/apple-strings-check.py` checks both apps ([docs/client.md](client.md) "Validation Commands").
- No sentence concatenation: "Say hello to %@", "Remove %@?", "Thread — %@", "with %@", "You: %@", "Draft: %@", "Drop to attach to %@" are single format keys.
- Dates, times, durations, byte counts and numbers use `FormatStyle`, `ByteCountFormatter` and `.formatted()`; nothing is hand-built. `TaoUIDate` takes `locale:` and `calendar:` parameters (testable).
- **RTL:** leading/trailing layout only; outgoing bubbles sit on the trailing side; `TaoUIBubbleShape` flips; swipe-to-thread follows the reading direction (a trailing-to-leading swipe in RTL); waveform progress and "slide to cancel" mirror; SF Symbols with `.rtl` variants flip automatically.
- **Length:** there are no fixed-width text containers except avatars and badges. Buttons wrap or stack. Test with the double-length and right-to-left pseudo-languages.
- Server-provided strings (push previews, bot text, banner) are displayed as-is. The brand "TaoS" is not translated.

---

## 7. Model additions required (in-scope gap ids only)

### 7.0 Project / infrastructure changes (no behaviour change by themselves)

1. **`Client/TaoS/TaoS/TaoUI.swift`** (§10). The macOS target picks it up automatically (synchronized folder). It must be **added by hand to the iOS target** (PBXFileReference + PBXBuildFile + group `A10000312FD3000000000001` + Sources phase `A10000202FD3000000000001`), exactly like `TaoCore.swift`. Every *new* iOS view file created while splitting `TaoIOSContentView.swift` (including the per-target components of §10.8) needs the same treatment, or the iOS group is converted to a synchronized folder (inventory §6.1). The Notification Service Extension does **not** compile it.
2. **Asset catalogs.** AccentColor = paper green: light `#365A46` in both; dark `#476F58` in the macOS catalog and `#A4C7AA` in the iOS catalog (§2.1); IC variants per §2.1. iOS build setting `ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor`. No image assets are added (the ensō is drawn in code, §2.9).
3. **`TaoSiOS/Info.plist`.** Add `NSPhotoLibraryAddUsageDescription` = "TaoS saves photos you choose to your photo library." (fixes the likely Save Image crash, UX-46). Change `NSMicrophoneUsageDescription` to "TaoS uses the microphone to record voice messages and for Walkie-Talkie." (UX-78).
4. **`TaoS.entitlements`.** `com.apple.security.files.user-selected.read-write` replaces `…read-only`, needed for Save Baukode, Save attachment and Save image (UX-77).
5. **App files.**
   - `TaoSApp.swift`: `WindowGroup(id: "main")`, `.commands { TaoCommands(model:) }` (no `handlesExternalEvents`; §3.5). `TaoAppDelegate` adopts `UNUserNotificationCenterDelegate` (sets itself as the delegate in `applicationDidFinishLaunching`, buffers responses until `model` is attached), forwards `NSApplication` did-become-/did-resign-active to the model, and holds `var openMainWindow: (() -> Void)?` plus a weak set of registered main `NSWindow`s for §3.8.
   - `TaoSiOSApp.swift`: the root chooses the phone or pad layout by idiom; `TaoIOSAppDelegate` adopts `UNUserNotificationCenterDelegate` with the same buffering. No `.commands`.
6. **Imports** (member-import visibility is on): views using `quickLookPreview` import `QuickLook`; iOS Save to Photos imports `Photos`; files posting `AccessibilityNotification.Announcement` import `Accessibility`; the iOS chat view imports `GameController` (`GCKeyboard.coalesced`); the app delegates import `UserNotifications` (both model files already import it, CV:18 / IV:16, and keep it for `UNNotificationPresentationOptions`); per-target files that hash (waveform bars) import `CryptoKit`. `TaoUI.swift` imports only `SwiftUI` and, behind `#if os(macOS)` / `#else`, `AppKit` / `UIKit`.
7. **Access changes** required by the file split (inventory §6.2/§6.3): the Mac `QRCodeRenderer` becomes internal. On iOS, `TaoIOSMessageButton`, `TaoIOSParsedMessage` (+ `static parse`), `TaoIOSChatMessage.parsedMessage`, `previewText(parsedText:)`, `TaoIOSImageAttachment.init(filename:mimeType:data:)`, `sendButtonReply`, `sendBannerButtonReply` become internal. The demo seeds live in the model files (fileprivate inits) or the inits become internal.
8. **`TaoCore.swift`** (already compiled into both app targets) gains `enum TaoKeyFingerprint { static func format(_ keyData: Data) -> String }` — SHA-256 of the raw public key, first 16 bytes, 8 groups of 4 uppercase hex characters, `"XXXX XXXX XXXX XXXX\nXXXX XXXX XXXX XXXX"` — used by both models for G-16 and unit-tested in `TaoSTests` against a fixed vector.

### 7.1 Rules for every addition

1. **Local only.** There is no protocol or server change. The model logic of the button parsers, onboarding steps and startup order is untouched.
2. **Codable compatibility.** Every new persisted field is **Optional** and decoded with `decodeIfPresent`, on `TaoIOSStartupSnapshot`, `TaoIOSContact`, `TaoIOSChatMessage` and attachments (iOS), and on `TaoClientSnapshot`, `TaoClientStartupSnapshot` and the message snapshot types (macOS). A `keyNotFound` would fail the whole iOS startup decode and fall into the fresh-install branch (new deviceID, empty roster).
3. **Keyboard stability (I-APP-04 / I-COMP-05 PRESERVE).** Every new `@Published` value is **assigned only when it differs** (`if new != current { current = new }` at the assignment site — the existing `markClientOnline` practice; no helper is added). This applies to `composerStates`, `threadComposerStates`, `pinnedChatIDs`, `unreadSeparators`, `typingContactIDs`, `syncPhase`, `feedback`, `profileDisplayName`, `profileAvatar`, `recordingStartedAt`, `isToggledRecording`, the iOS navigation state (`tab`, `selectedChatID`, `chatPath`, `contactsPath`, `settingsPath`, `inspector`, `navigationEvent`) and the iOS bot-presence set. Nothing new republishes on an unchanged poll cycle. Derived orderings (`chatListContacts`) are computed, not published. Existing publishers are not touched (e.g. the Mac `onlineContactAccountIDs` stays as it is; see G-37 in §9).
4. **High-frequency state lives on separate `ObservableObject`s** owned by the model and observed only by the views that need it: `playback` (10 Hz progress) and `activity` (the log). Neither touches the main model's `objectWillChange`.
5. **Naming.** macOS uses `Tao*`, iOS uses `TaoIOS*`; the shared file uses `TaoUI*`; `Tao[IOS]X` in this spec means one type per target. The two models stay separate. Pinned chats are always "chat pinned" (`pinnedChatIDs`, `isChatPinned`, `setChatPinned`) and never reuse the message-pin API names `pin(for:)`, `pins(for:)`, `togglePin(messageID:)`.
6. **`status` stays.** Every existing `status = …` assignment keeps writing `status` (diagnostics). Only user-initiated paths *additionally* go through `report(…)` (G-17, §4.21 rule).
7. **No performance refactors.** The `messagesByContact` cache stays invalidated as today, images decode as today and no caches are added; G-37 is deferred (§9). The additions below are cheap at family scale (≤ ~30 contacts, ≤ 500 cached messages).

### 7.2 API additions per gap id

Shapes are given for macOS (`TaoClientModel`, `TaoContact`, `TaoChatMessage`) and iOS (`TaoIOSModel`, `TaoIOSContact`, `TaoIOSChatMessage`). Names are identical on both unless stated.

#### G-01 (order by activity) + G-34 (every contact listed)
```swift
// macOS
// TaoMessageListCache (CV:7014) additionally stores `lastMessage: TaoChatMessage?` (causal last, incl. thread replies)
func lastChatMessage(for contactID: String) -> TaoChatMessage?
func lastActivityDate(for contactID: String) -> Date?          // = lastChatMessage?.timestamp
var chatListContacts: [TaoContact] { get }                     // computed on read (sort of ≤ ~30 contacts), never published
// iOS (lastMessage(for:) already exists, IV:3668)
func lastActivityDate(for contactID: String) -> Date?
var chatListContacts: [TaoIOSContact] { get }
```
- **Sort:** chat-pinned ids in `pinnedChatIDs` order (most recently pinned first) → contacts with a last message, by `lastActivityDate` desc → contacts without messages, by `displayName.localizedStandardCompare`.
- `contacts` itself stays unsorted, because purge/restore reinserts by index (CV:3951).
- Thread replies bump activity, consistent with previews that already include them. Cross-chat order compares sender clocks (accepted).
- G-34 needs no further model API: the directory groups `contacts` by kind in the view.

#### G-02 / G-03 (relative times, day separators)
No model change. View helpers: `TaoUIDate.rowTimestamp`, `TaoUIGrouping.daySections` (consecutive runs over the causal array; a section starts only when `startOfDay` increases).

#### G-04 (pinned chats, local)
```swift
@Published private(set) var pinnedChatIDs: [String] = []       // equality-gated; most recently pinned FIRST
func isChatPinned(_ contactID: String) -> Bool
func setChatPinned(_ contactID: String, _ pinned: Bool)        // true: remove if present, insert at index 0; false: remove. Save; no network
```
Persistence: `pinned_chat_ids: [String]?` in `TaoClientSnapshot` **and** `TaoClientStartupSnapshot` (Mac) and `TaoIOSStartupSnapshot` (iOS). `removeContact` purge drops the id and its failure-restore re-inserts it at its old index (CV:3926-3964; IV:3967-3991). Local only (not synced across devices).

#### G-05 (per-chat drafts, edit and staged attachments — keyed by contact; thread composers keyed by root)

**Design decision (fixes the feasibility must-fix):** composer state is **stored per contact id** and the composer view binds to *its* contact's state. There is **no stash/swap** in `enterChat`/`leaveChat` or a `selectedContactID` didSet. Those fire around the chat's full-screen covers (camera, walkie, media viewer, scanner) and would overwrite a captured camera photo or cancel an open edit.

```swift
// macOS
struct TaoComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    var preEditText: String?                 // restored by cancelEdit
    var stagedImage: TaoImageAttachment?
    var stagedAudio: TaoAudioAttachment?     // kept: unreachable today but still counts toward canSend
    var stagedFile: TaoFileAttachment?       // image AND file may coexist (kept)
}
struct TaoThreadComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    var preEditText: String?
    var stagedImage: TaoImageAttachment?
    var stagedFile: TaoFileAttachment?
}
@Published private(set) var composerStates: [String: TaoComposerState] = [:]          // key = contactID
@Published private(set) var threadComposerStates: [UUID: TaoThreadComposerState] = [:]  // key = thread root local id; memory only

func composer(for contactID: String) -> TaoComposerState
func setDraftText(_ text: String, for contactID: String)        // no-op when equal; schedules draft persistence
func flushDraft(for contactID: String)                          // writes drafts_by_contact now (chat switched away / app resigns active)
func canSendDraft(for contactID: String) -> Bool                // edit mode: text required; else text or any staged attachment
func sendOrSubmitDraft(for contactID: String)                   // edit → submitEdit(for:), else sendDraftMessage(for:)
func sendDraftMessage(for contactID: String)                    // optimistic pending + background delivery (pipeline unchanged); clears THAT contact's text + staged; clearUnreadSeparator(for:)
func beginEdit(messageID: UUID)                                 // root → composerStates[contact]; thread reply → threadComposerStates[root]
func cancelEdit(for contactID: String)                          // restores preEditText; staged attachments untouched
func submitEdit(for contactID: String)                          // → submitEdit(messageID:text:) with the composer text; clears the edit
func submitEdit(messageID: UUID, text: String)                  // THE primitive: same validation/isEdited/self-sync/"Edited."/"Edit failed: …" as today
func choosePhotoVideoAttachment(for contactID: String)          // NSOpenPanel → staged (image or movie→file, no size limit)
func chooseFileAttachment(for contactID: String)
func removeStagedAttachment(_ id: UUID, for contactID: String); func clearStagedAudio(for contactID: String)
func trayRoom(for target: TaoComposerTarget) -> Int             // 10 less what is staged and the movies converting for it
func draft(for contactID: String) -> String?                    // trimmed non-empty text, nil while editing → "Draft:" preview
func threadComposer(for rootID: UUID) -> TaoThreadComposerState
func setThreadDraftText(_ text: String, for rootID: UUID)
func cancelThreadEdit(for rootID: UUID)
func submitThreadComposer(for root: TaoChatMessage)             // edit → submitEdit(messageID:text:); else sendThreadReply(text, root:, images:, files:) then clear
func removeThreadStagedAttachment(_ id: UUID, for rootID: UUID)
```
```swift
// iOS
struct TaoIOSComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    var preEditText: String?
    var staged: [TaoIOSStagedAttachment] = []   // the tray: up to 10 photos and files, sent as one message
}
struct TaoIOSThreadComposerState: Equatable { var text = ""; var editingMessageID: UUID?; var preEditText: String? }
@Published private(set) var composerStates: [String: TaoIOSComposerState] = [:]
@Published private(set) var threadComposerStates: [UUID: TaoIOSThreadComposerState] = [:]

func composer(for contactID: String) -> TaoIOSComposerState
func setDraftText(_ text: String, for contactID: String)
func flushDraft(for contactID: String)
func canSendDraft(for contactID: String) -> Bool
func sendOrSubmitDraft(to contactID: String)                    // existing signature; now reads composerStates[contactID]
func sendDraftMessage(to contactID: String)                     // existing signature; per-contact state; clearUnreadSeparator(for:)
func beginEdit(messageID: UUID)                                 // routes root/reply; **no longer clears staged attachments** (Changed, see below)
func cancelEdit(for contactID: String)
func submitEdit(for contactID: String)
func submitEdit(messageID: UUID, text: String)
func attachPhoto(_ item: PhotosPickerItem, to contactID: String) async
func attachCameraPhoto(_ image: UIImage, to contactID: String)
func attachFile(from url: URL, to contactID: String) async
func clearStagedImage(for contactID: String); func clearStagedFile(for contactID: String)
func draft(for contactID: String) -> String?
func threadComposer(for rootID: UUID) -> TaoIOSThreadComposerState
func setThreadDraftText(_ text: String, for rootID: UUID)
func cancelThreadEdit(for rootID: UUID)
func submitThreadComposer(for root: TaoIOSChatMessage)         // edit → submitEdit(messageID:text:); else sendThreadReply(text, root:) then clear
```
- **Removed** (replaced; every internal caller — ⌘V, drop, paste, camera, edit — migrates): the global `draftMessage`, `editingMessageID`, `selectedImageAttachment`, `selectedAudioAttachment` (Mac), `selectedFileAttachment`, `canSendDraft`, the no-argument `sendOrSubmitDraft()` / `sendDraftMessage()` / `cancelEdit()` / `submitEdit()` / `clearSelected*()` / `attach*(_:)` variants. Voice notes still send immediately (unchanged).
- **Staged attachments during an edit (decided, consistent on both):** they are preserved, hidden while editing, and back afterwards. `submitEdit` never ships them (Mac behaviour kept; **iOS Changed**, where `beginEdit`/`cancelEdit` used to clear them). The attach menu, drop and paste are disabled or refused while editing.
- **Persistence:** `drafts_by_contact: [String: String]?` (text only) in the startup snapshots. Written by `flushDraft(for:)` when a chat is switched away from (iOS `selectChat(_:)`; Mac `.onChange(of: model.selectedContactID)` in the main window root calls it for the old id), on app resign-active/background, and at most once every 2 s while typing (debounced, coalesced) — **never per keystroke**, because `saveSnapshot` re-encodes messages. Edit and staged state and thread composers are memory only. `removeContact` purges the contact's composer state and restores it on failure.
- **Binding:** views build `Binding(get: { model.composer(for: id).text }, set: { model.setDraftText($0, for: id) })`. The iOS UIKit bridge (with its four §4.10 edits) and the Mac `GrowingMessageEditor` receive this binding.

#### G-07 (unread separator + jump to first unread)
```swift
private var firstUnreadMessageIDByContact: [String: UUID] = [:]  // set when a count goes 0 → 1; a thread reply records its ROOT's local id
@Published private(set) var unreadSeparators: [String: UUID] = [:] // per contact; equality-gated
func unreadSeparatorMessageID(for contactID: String) -> UUID?
func clearUnreadSeparator(for contactID: String)
```
- `markChatRead(_ id:)` moves **that chat's** first-unread id into `unreadSeparators[id]` **before** clearing the count, and removes the first-unread entry. It never touches other chats' entries. Chats that were marked unread manually (G-08) have no anchor, so no band appears.
- An entry is removed by `clearUnreadSeparator(for:)`, which is called from exactly two places: `sendDraftMessage` for that chat, and leaving the chat — iOS `selectChat(_:)` for the previously selected chat (never `leaveChat`, which also runs around full-screen covers); Mac the detail's `.task(id: contact.id)` for the previous id. Because one chat is selected at a time, at most one band is visible in practice, but the storage is keyed so no chat can clear another's band.
- Persistence: `first_unread_by_contact: [String: String]?` (UUID strings) next to the unread counts. `unreadSeparators` is memory only.
- macOS also counts **stream-created** messages (`mutateMessage` createIfMissing, CV:5609-5616) when not replaying, so streaming bots produce unread like iOS.
- A bot's quiet message (§4.8.13) never counts and never anchors: `incrementUnreadIfNeeded` returns early for `isQuiet`, on both platforms.

#### G-08 (mark as unread)
```swift
func markChatUnread(_ contactID: String)   // unreadCountsByContact[id] = max(1, current); save; no separator; reported to the broker (read state)
```

#### G-09 (total unread → badges; app-activity awareness)
```swift
var totalUnreadCount: Int { get }                 // sum of unreadCountsByContact
// badge side effect, gated by `private var lastPublishedBadge`:
//   macOS  NSApp.dockTile.badgeLabel = total > 0 ? total.formatted() : nil
//   iOS    UNUserNotificationCenter.current().setBadgeCount(total)
private(set) var isAppActive: Bool = true
// macOS: fed by the app delegate, through TaoMacAttention ("Someone at the Mac" below)
func applicationDidBecomeActive()   // isAppActive = true; markChatRead(activeChatContact) (captures the separator) + clear delivered
func applicationDidResignActive()   // isAppActive = false; flushDraft for the selected chat
// iOS: observed inside the model (UIApplication.didEnterBackgroundNotification / didBecomeActiveNotification)
func applicationDidEnterBackground(); func applicationDidBecomeActive()   // on return: markChatRead(activeChatContactID) + one pollInbox
```
**Someone at the Mac.** `NSApp.isActive` alone is not enough: AppKit keeps the app active behind a locked screen, a sleeping display and a screen saver, and the open chat then read every arrival and sent its read receipt to nobody. The delegate tells the model the app came forward or went away when `TaoMacAttention.isAttending` changes: the app active, the screen not locked (`CGSessionCopyCurrentDictionary`), the session on console, the main display awake, no screen saver, a main window visible (not miniaturized, `occlusionState` visible) and input within `idleLimit` = 120 s (`CGEventSource.secondsSinceLastEventType`). It re-asks on workspace sleep/wake and session notifications, the lock and screen-saver distributed notifications, window occlusion and miniaturization, and every 5 s for the idle clock. Coming back is `applicationDidBecomeActive()`, so the chat on screen is read on the first touch. A hermetic launch keeps `NSApp.isActive`. Windows does the same (`TaoUserPresence`: the window in front, not locked, not idle for 120 s; docs/client.md "Someone at the device").

`incrementUnreadIfNeeded` counts a message for the on-screen chat when `!isAppActive`, where today it never counts the selected/active chat in the background (CV:4238-4242; IV:3693). This is a deliberate PRESERVE change (M-LIST-08, I-LIST-09 **Changed**). Polling is untouched (G-30 out of scope).

#### G-10 (bot typing in the list and header)
```swift
@Published private(set) var typingContactIDs: Set<String> = []   // equality-gated; memory only
private var lastStreamActivityByContact: [String: Date] = [:]
func isTyping(_ contactID: String) -> Bool
```
Maintained where stream anchors and deltas are applied (insert) and where `done` is applied (remove). An entry goes stale after 60 s without a delta; the sweep runs once per poll cycle. The macOS `rosterPreviewText` returns "typing…" for an empty stream (today nil → the account id is shown, CV:6997).

#### G-12 (bots only) — iOS bot presence port (decided: built)
```swift
@Published private(set) var onlineContactAccountIDs: Set<String> = []   // equality-gated; bots only
func isContactOnline(_ contactID: String) -> Bool                       // kind == .bot && onlineContactAccountIDs.contains
// refreshBotPresence(): GET /v1/presence/{id} for bots, every 3rd poll cycle (iOS polls every 1.5 s)
```
The scope allows it ("iOS may port bot presence") and the design needs it (the "Bot · online" status and the presence dot on iOS, §4.4, §4.7.2, §4.15, screenshots ios-07, ios-13, ipad-03), so it is part of this work, not optional. There is no presence for people (G-12 proper is out of scope).

#### G-13 (iOS contact kind; stop demoting bots)
```swift
enum TaoIOSContactKind: String, Codable, Sendable { case person, bot }
// TaoIOSContact gains:  var kind: TaoIOSContactKind?    ← Optional (Codable rule)
var isBot: Bool { kind == .bot }
```
- `contact(from: RosterContactPayload)` (IV:3993) maps `payload.kind`.
- `upsertRosterEntry` sends `contact.kind?.rawValue`, i.e. **nil when unknown**, so the server's `COALESCE(?4, kind)` keeps the stored kind and new entries default to `'person'` — except the broker's own server-trusted bots, which a nil kind records as `'bot'` (a later fix). It never sends a default "person".
- `contactForIncoming` (IV:5309) and `importBundle` (IV:4742) send nil. `contactForIncoming` adopts the kind the server's upsert response returns; after `importBundle`, one roster pull (`syncRosterFromServer`) runs so the new contacts learn their kind. The Mac follows the same rule (a later fix): its `.person` is always a guess or an echo, so `contactForIncoming`, `importContactBundle` and the startup push send it as nil.
- macOS gains only `var isBot: Bool` on `TaoContact`.

#### G-14 (own profile — iOS mirrors macOS)
```swift
// iOS
@Published private(set) var profileDisplayName: String?            // persisted Optional `profile_display_name`; nil = never chosen
@Published private(set) var profileAvatar: TaoIOSImageAttachment?  // persisted Optional `profile_avatar`
static let profileAvatarContentTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif]   // mirrors CV:4653
enum TaoIOSProfileAvatarChange: Equatable { case keep, set(data: Data, mimeType: String), remove }
func updateProfile(name: String, avatar: TaoIOSProfileAvatarChange) async
     // validate (≤ 4 MB, decodable, allowed MIME) → upright JPEG ≤ 512 px → save locally → PUT /v1/accounts/me/profile (clear_avatar on .remove)
     // → IAM to contacts with kind == .person (never bots, R-05) → report "Profile saved." / "Profile shared." / "Profile update failed: …"
func fetchOwnServerDisplayName() async -> String?                   // GET /v1/accounts/<me> (same call discovery uses) → onboarding ③ prefill
private var lastPushedProfileSignature: String?                     // memory
```
`ensureServerReady` PUTs the profile only when `profileDisplayName != nil` and the signature changed since the last successful PUT. It **never** PUTs `UIDevice.current.name` (UX-65). An account that was transferred and whose profile was never edited on this device therefore keeps its server name.
```swift
// macOS (from the G-14 gap entry: "optionally add commitProfile(name:) so a sheet broadcasts once")
func commitProfile(name: String)                                // trim → displayName → persistSettings() → one broadcastProfileToRoster()
```
The Settings name field now calls `commitProfile` on Return or blur, instead of binding `displayName` + `scheduleProfileBroadcast()` per keystroke (UX-63). No first-run flag is added (§4.2).

#### G-16 (Contact Info data)
```swift
func sharedMedia(for contactID: String) -> [Message]    // image attachments, roots + replies, newest first
func sharedFiles(for contactID: String) -> [Message]    // file/video attachments
func voiceNotes(for contactID: String) -> [Message]
func keyFingerprint(for contactID: String) -> String?   // TaoKeyFingerprint.format(Data(base64URL: contact.encryptionPublicKey)) — nil if undecodable
var ownKeyFingerprint: String? { get }                  // from account.encryptionPublicKey (same base64url raw representation, CORE:201)
```
(`Message` = `TaoChatMessage` / `TaoIOSChatMessage`.)

#### G-17 (in-context errors, sync phase, activity)
```swift
// macOS (iOS identical with the TaoIOS… names)
enum TaoSyncPhase: Equatable, Sendable { case starting, syncingContacts, syncingHistory, preparingNotifications, ready }
@Published private(set) var syncPhase: TaoSyncPhase = .starting    // set next to the literal phase strings (CV:3372-3389 / IV:3753-3778); .ready after "Ready."
struct TaoFeedback: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case error, success, info }
    enum Action: Sendable, Equatable { case openSettings /* iOS */, openPrivacySettings /* macOS microphone */, openNotificationSettings }
    let id: UUID; let kind: Kind; let message: String; let displayText: String?; let contactID: String?; let action: Action?; let date: Date
    var text: String { displayText ?? message }
}
@Published private(set) var feedback: TaoFeedback?                  // the current toast (equality-gated)
@MainActor final class TaoActivityLog: ObservableObject {           // separate object; ring buffer of 100
    struct Entry: Identifiable, Sendable { let id: UUID; let date: Date; let text: String }
    @Published private(set) var entries: [Entry] = []               // newest first
    func append(_ text: String)                                     // records repeats too
    func joined() -> String                                         // "Copy All"
}
let activity = TaoActivityLog()
// `status` gains: didSet { activity.append(status) }  — records repeats too
// `pushNotificationStatus` gains: didSet { activity.append("Push: " + pushNotificationStatus) }
func report(_ message: String,
            kind: TaoFeedback.Kind,
            contactID: String? = nil,
            displayText: String? = nil,              // e.g. "Up to date" for "No new messages."
            action: TaoFeedback.Action? = nil)
     // sets status = message (diagnostics unchanged) and feedback (coalescing identical messages within 60 s)
func dismissFeedback(_ id: UUID)
```
- **Call sites (decided, §4.21 rule):** `report` replaces `status = …` exactly at the strings of catalogue classes **A, C, D and F**, and only where they are produced on a path the user started. That includes `removeContact` ("Removed X." / "Removing X failed: …", CV:3916 / IV:3957 and their failure branches). Classes B, E, G, H, I, J and K keep writing `status` (or `pushNotificationStatus`) only. Background loops never call `report`.
- The pull-to-refresh result is reported with `.info` and a `displayText`. There is no other message rewriting (no clock-skew mapping; raw errors stay verbatim).
- The connection UI reads `syncPhase` + `isClientOnline` + (Mac) `clientReconnectDelaySeconds`.

#### G-21 (forward a message)
```swift
@Published var forwardRequest: Tao[IOS]ForwardRequest?             // the message waiting for a chat; the window root presents the picker off it
func beginForward(_ message: Tao[IOS]ChatMessage)                  // menu item → picker (no-op when !canForward)
func cancelForward()
func forwardMessage(_ message: Tao[IOS]ChatMessage, to contactID: String)  // appendOutgoing(…, forwardedFrom:) + "Forwarded to X." toast
func canForward(_ message: Tao[IOS]ChatMessage) -> Bool            // not streaming, and text or an attachment to copy
func forwardedName(for origin: TaoForwardOrigin) -> String         // own roster name > "you" for self > the forwarder's label
```
- `TaoForwardOrigin` (`account_id`, `display_name`) lives in the **shared** `TaoCore.swift` and is the payload's new optional `forwarded_from` (docs/protocol.md). It is one more Optional on the row and in both snapshots (§7.1 rule 2), so old caches decode unchanged.
- A forward is an ordinary outgoing message — same text, same inline attachments, same pending → sent pipeline, same self-sync copy — plus the attribution. Forwarding a copy keeps the **first** author, never the last forwarder. A forward never carries `thread_root_id`: it lands in the target chat, not in a thread.

#### G-22 (search: contacts and chats)
No model API on iOS; the Mac keeps `rosterSearchText` and its commit semantics. Both platforms filter `chatListContacts` in the view with the M-LIST-01 predicate: the trimmed query matched with `localizedStandardContains` (case- and diacritic-insensitive) against `displayName`, `accountID` and the row's preview string. Message search (global or in-chat) is not built (§9).

#### G-23 (open / preview / share / save files)
```swift
// macOS
func temporaryFileURL(for file: TaoFileAttachment) async throws -> URL     // written once per content hash in Task.detached(priority: .userInitiated); cached URL afterwards
func temporaryFileURL(for image: TaoImageAttachment) async throws -> URL
func temporaryFileURL(for audio: TaoAudioAttachment) async throws -> URL
func quickLookItems(around messageID: UUID, contactID: String) async throws -> (urls: [URL], selected: URL)
     // the clicked item + up to 10 earlier and 9 later media/file messages of the chat (roots and replies, causal order), written in one detached task
func purgeTemporaryAttachmentFiles()                       // at launch
func openAttachment(_ file: TaoFileAttachment) async       // NSWorkspace.shared.open(temp URL)
func saveAttachment(_ file: TaoFileAttachment)             // NSSavePanel (read-write entitlement)
func saveImage(_ image: TaoImageAttachment)                // NSSavePanel
// iOS
func temporaryFileURL(for file: TaoIOSFileAttachment) async throws -> URL
func temporaryFileURL(for image: TaoIOSImageAttachment) async throws -> URL
func temporaryFileURL(for audio: TaoIOSAudioAttachment) async throws -> URL
func saveImageToPhotos(_ image: TaoIOSImageAttachment) async throws   // PHPhotoLibrary add-only
```
Temp files live at `FileManager.default.temporaryDirectory/TaoSAttachments/<sha256-prefix>/<sanitized filename>` (inside the sandbox container on the Mac) and are purged at launch. They are written **only when an action needs them** (Share…, Quick Look, Open With, drag to another app is not built), never while a menu or row is built. Failures → `report("Couldn't open the file.", kind: .error)`.

#### G-24 (media viewer)
```swift
func mediaMessages(for contactID: String) -> [Message]   // image-bearing messages in causal order (viewer paging)
```

#### G-25 (voice notes: duration, one player)
```swift
@MainActor final class TaoAudioPlaybackController: ObservableObject {     // iOS: TaoIOSAudioPlaybackController
    enum Source: Equatable { case bubble(UUID), autoPlay }
    @Published private(set) var currentMessageID: UUID?
    @Published private(set) var currentContactID: String?
    @Published private(set) var source: Source?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0   // 10 Hz while playing — on THIS object only
    @Published private(set) var duration: TimeInterval = 0
    func toggle(messageID: UUID, contactID: String, data: Data)   // bubble playback; stops anything else first
    func playAutomatically(data: Data, contactID: String)         // Mac incoming auto-play, iOS walkie auto-play; source .autoPlay
    func pause(); func stop()
    func stopIfPlaying(messageID: UUID)                           // called from a voice row's onDisappear; stops only .bubble(messageID)
    var outputDeviceID: String?          // macOS: selectedAudioOutputDeviceID → AVAudioPlayer.currentDevice (kept routing)
    var onWillPlay: (() -> Void)?        // iOS: the model stops TTS here
}
let playback: TaoAudioPlaybackController   // owned by the model
// Audio attachments gain:  var duration: TimeInterval?   (Optional Codable; computed once at creation/ingest via AVAudioPlayer(data:).duration;
//                          for older cached attachments computed lazily on first display and kept in a non-persisted dictionary)
```
Mac `playIncomingAudio` (CV:5898-5916) and iOS walkie auto-play (IV:5594-5612) route through `playAutomatically`, so exactly one player exists. The iOS `AVAudioSession` rule is §4.12 (the controller sets `.playback`/`.spokenAudio` only when no recorder exists and the walkie is closed). TTS stays on the model's `AVSpeechSynthesizer` (`playback.stop()` before speaking; `onWillPlay` stops speaking). `clearLocalHistory` calls `playback.stop()`. There is no seek API and no Now Playing state.

#### G-26 (recording: timer, cancel, race fix, accessibility toggle)
```swift
// macOS
@Published private(set) var recordingStartedAt: Date?          // set once when the recorder actually starts, nil at stop
@Published private(set) var isToggledRecording = false         // the accessibility/menu toggle state (Cancel/Send bar)
private var recordingTargetContactID: String?                  // captured at begin (not read at release, CV:4994)
private var stopRequestedWhilePreparing = false               // a release/cancel arrived before the recorder started → discard on start
func beginHoldRecording()                                      // existing; starts on press-down; captures the target; guarded by activeChatContact != nil
func endHoldRecording() async                                  // existing; release: < 0.5 s since recordingStartedAt → discard, else stop + send; while preparing → discard on start
func cancelHoldRecording()                                     // new: stop + discard (or discard on start while preparing)
func toggleHoldRecording() async                               // new: accessibility default action and Chat menu item — start in the toggled state, or stop + send
func switchToToggledRecording()                                // new: called on app resign-active during a ⌘R hold (lost keyUp)
// iOS
@Published private(set) var recordingStartedAt: Date?
@Published private(set) var isToggledRecording = false
func toggleAudioRecording(to contactID: String, threadRootMessageID: String?) async   // accessibility default action / Magic Tap; generalises toggleWalkieTalkieRecording
// beginAudioRecording/endAudioRecording (IV:4423-4435): remember a stop requested while preparing → discard on start;
// endAudioRecording discards recordings < 0.5 s; slide-to-cancel and chat changes use the existing cancelAudioRecordingIfNeeded(for:threadRootMessageID:)
```
No level meter is added (not required by the IN list; §9).

#### G-27 (stage pasted / dropped media)
```swift
// macOS
func stageClipboardMedia(from pasteboard: NSPasteboard = .general, into target: TaoComposerTarget) -> Bool
     // ⌘V, Edit › Paste and the field's Paste: true (consumed) when the pasteboard holds photos or videos (TaoPastedMedia); false leaves it to the text view
func stageDroppedFiles(_ urls: [URL], into target: TaoComposerTarget)      // every dropped file → the tray, up to 10 (no size limit; movie → kind "video")
func stageAttachment(from url: URL, for contactID: String)                  // one file, the same way
func stageAttachment(from url: URL, forThreadRoot rootID: UUID)
// iOS
func stagePastedImage(_ image: UIImage, for contactID: String)               // a picture the clipboard offers only as UIImage; into the tray; no size limit
func stageDroppedItems(_ providers: [NSItemProvider], for contactID: String) async
     // iPad .onDrop and the composer's Paste: every item into the tray, up to 10 (revives the dead sendPastedImage(from:to:) provider code)
```
Receivers decode only the first image, audio and other attachment of a message (R-26), so the composer never stages more than one of each (Mac: image + file; iOS: one). Several items always go as separate messages. All staging is refused while that composer is editing ("Finish editing before sending attachments."). iOS thread composers take no attachments (their paste closure is nil, §4.10).

#### G-28 / N-01…N-03 (notifications)
```swift
// macOS
func openChat(accountID: String, messageTransportID: String?)      // select + commitRosterSelection + resolve → scrollTargetMessageID (history-around fetch like jumpToPin when not loaded)
func presentationOptions(forSender accountID: String) -> UNNotificationPresentationOptions
func clearDeliveredNotifications(for contactID: String)           // called from markChatRead; thread-id "taos-<accountID>"
// iOS
func handleNotificationResponse(senderAccountID: String, messageTransportID: String?)   // resolve → navigate(to: .chat / .thread) + scroll target
func presentationOptions(forSender accountID: String) -> UNNotificationPresentationOptions
func clearDeliveredNotifications(for contactID: String)
private var pendingNotificationRoute: (accountID: String, transportID: String?, deadline: Date)?   // unknown sender: retried on contacts change for 10 s
private func message(transportID: String, contactID: String) -> Message?                         // lookup helper (roots and replies)
```
The app delegates buffer the response until the model is attached (cold launch). The Mac no-window case is §3.8.

#### G-29 (explicit no-chat on Mac; model-owned navigation on iOS)
```swift
// macOS
var activeChatContact: TaoContact? { get }   // selectedContactID lookup WITHOUT the contacts.first fallback (CV:3283)
// used by send, unread suppression, ⌘R, ⌘V, drop, paste, notification presentation.
// `selectedContact` (with fallback) is no longer used by any view; kept only until its remaining call sites are migrated.
// purgeContactLocally (CV:3945): when the removed contact was selected, selectedContactID = nil (was contacts.first?.id);
//   the failure-restore closure re-selects the removed contact. dismissContactImportForExistingRoster (CV:5303) is unchanged
//   (a bundle import still selects the first contact when nothing is selected, M-CONT-03 / M-NOTIF-03 kept).
// iOS — navigation STATE is model-owned (scope: "model-owned navigation/selected chat on iOS")
enum TaoIOSTab: String, Hashable, Sendable { case chats, contacts, settings }
enum TaoIOSSharedItemsKind: Hashable, Sendable { case media, files, voice }
enum TaoIOSChatRoute: Hashable, Sendable { case contactInfo(contactID: String, origin: TaoIOSContactInfoOrigin); case sharedItems(contactID: String, kind: TaoIOSSharedItemsKind) }
enum TaoIOSContactInfoOrigin: Hashable, Sendable { case chat, directory }
enum TaoIOSInspectorMode: Hashable, Sendable { case info, thread }
enum TaoIOSSettingsDestination: Hashable, Sendable { case profile, myQRCode, account, keyFingerprint, transfer, useExistingAccount, serverInfo, connection, storage }
@Published private(set) var tab: TaoIOSTab = .chats                      // iPhone only
@Published private(set) var selectedChatID: String?
@Published private(set) var chatPath: [TaoIOSChatRoute] = []
@Published private(set) var contactsPath: [TaoIOSChatRoute] = []
@Published private(set) var settingsPath: [TaoIOSSettingsDestination] = []
@Published private(set) var inspector: TaoIOSInspectorMode?              // iPad (compact width: presented as a sheet)
struct TaoIOSNavigationEvent: Equatable, Sendable { let id: Int; let target: TaoIOSNavigationTarget }
@Published private(set) var navigationEvent: TaoIOSNavigationEvent?     // one per navigate(to:) → roots dismiss covers and set/clear their sheet (§3.6)
func setTab(_ tab: TaoIOSTab); func setChatPath(_ path: [TaoIOSChatRoute]); func setContactsPath(_ path: [TaoIOSChatRoute])
func setSettingsPath(_ path: [TaoIOSSettingsDestination]); func setInspector(_ mode: TaoIOSInspectorMode?)
func selectChat(_ contactID: String?)
     // equality-gated; for the previous chat: clearUnreadSeparator, cancel an in-progress main-chat recording ("Recording discarded" info report),
     // flushDraft; then selectedChatID = contactID, chatPath = []
enum TaoIOSNavigationTarget: Equatable, Sendable {
    case chats
    case chat(contactID: String, messageID: UUID?)
    case thread(contactID: String, rootID: UUID)
    case contactInfo(contactID: String)
    case settings(TaoIOSSettingsDestination)
}
func navigate(to target: TaoIOSNavigationTarget)
     // per-target effects of §3.6 (tab, selectChat, chatPath / inspector / settingsPath, openThread(for:), scrollTargetMessageID), then navigationEvent
var activeChatContactID: String? { get }             // was private (IV:3402); read-only; still set by enterChat/leaveChat (I-MSG-01 kept)
```
Every iPad window binds to the same state (mirrored like the Mac's `selectedContactID`); per-window navigation is G-30 (out of scope). Demo mode drives the same `navigate(to:)`.

#### G-32 (Mac initials + colour avatars)
```swift
extension TaoContact { var initials: String { TaoUIInitials.make(displayName: displayName, fallback: shortAccount(accountID)) } }
```
plus `TaoUIAvatar` with `TaoUIAvatarPalette` (exact iOS hash).

#### G-33 (header status)
No model API. Each target's view resolves `Tao[IOS]ChatStatus.resolve(isOnline:isSyncing:reconnectIn:isTyping:isBot:isBotOnline:)` (§10.8; iOS passes `reconnectIn: nil`) from `isClientOnline`, `syncPhase`, `clientReconnectDelaySeconds` (Mac), `isTyping`, `isBot` and `isContactOnline`.

#### G-36 (who reacted)
```swift
struct TaoReactionSummary: Identifiable, Equatable {     // iOS: TaoIOSReactionSummary
    var id: String { emoji }
    let emoji: String
    let count: Int
    let reactorNames: [String]   // "You" first (own account), then contact display names; unknown ids → shortAccount
    let includesMe: Bool
}
func reactionSummary(for message: Message) -> [TaoReactionSummary]   // ordered: count desc → quick-set order → emoji string
```

### 7.3 Small non-gap hooks the new UI depends on (minimal; bug fixes named in the inventory)

1. **iOS bundle import no longer resets onboarding** (I-APP-02 BUG, UX-56, R-54). `importBundle(_:fromOnboarding:)`: only the onboarding call sets `didFinishOnboarding = false` / `.bundle`. It returns the imported contact ids (`addBundleFromDraft() async -> [String]`). After onboarding it reports "Imported 1 contact." / "Imported N contacts." (the Mac wording) and calls `navigate(to: .chat(contactID: first, messageID: nil))`; during onboarding it keeps today's status "Imported 1 contact. Open Messenger when ready." / "Imported N contacts. Open Messenger when ready." Deep links still require an identity (message kept). A roster pull follows (G-13).
2. **iOS bot-button lock ordering** (I-BOT-01 BUG, UX-60). `sendButtonReply(_:contactID:sourceMessageID:) -> Bool` (true = accepted and sent); the view sets its local lock only on `true`. The types and methods become internal (§7.0 item 7).
3. **macOS `QRCodeRenderer` internal** (views use it).
4. **macOS detached-window close fix** (M-WIN-01 BUG) is view-only: `.onDisappear { model.closeDetachedThreadWindow() }` on the Thread window's root.

### 7.4 DEBUG demo mode (inventory §7, extended)

- **Flags** (launch arguments land in the volatile `NSArgumentDomain`, never persisted):
  - `-TaoSDemoMode YES`
  - `-TaoSDemoScenario family|bots|empty|offline|onboarding`
  - `-TaoSDemoRoute chats|contacts|settings|newchat|addcontact|myqr|chat:<name>|thread:<name>|info:<name>|viewer:<name>|walkie:<name>|search:<query>` (the search route types into the Chats search field; it filters chats and contacts)
  - `-TaoSDemoComposer idle|typing|staged|editing|recording|toggled`
  - `-TaoSDemoError "<message>"`
  - `-TaoSDemoInspector info|thread` (iPad/Mac)

  Routes go through `navigate(to:)` (iOS) / `selectedContactID` + `commitRosterSelection` + `openThread` (Mac), which exercises the G-28/G-29 path. Composer states are applied through the per-contact composer API, plus a demo-only `recordingStartedAt` / `isToggledRecording` injection that never touches the microphone.
- **Hooks** exactly as inventory §7.1/§7.2, all required:
  - a persistence guard (`saveSnapshot` returns in demo — no Keychain, UserDefaults or JSON writes);
  - a session guard (`startClientSession` → `markClientOnline()`, `syncPhase = .ready`, `status = "Ready."` / `""`);
  - a network backstop (`unsignedJSON` / `signedJSON` / `signedRequest` / `request` / `ensureServerReady` throw; `serverURL = "https://demo.invalid"`);
  - early returns for `syncChatMetadata`, `pollInbox`, `importBundle` and `handleIncomingURL`;
  - local success paths (`deliverPendingMessage` → `markMessageSent` with `"demo-"+UUID`, `togglePin` local, `removeContact` local purge, `sendReaction`/`sendEdit`/`sendHiddenButtonReply` return);
  - `observeSortSequences(in:)` after seeding on iOS;
  - `messagesByContact` assigned **once**;
  - markdown images as `data:` URIs only;
  - `transferQRPayload` left empty;
  - `deviceLabel` = "Anna's MacBook Pro" / "Anna's iPhone" (never the real host name);
  - audio devices seeded as "MacBook Pro Microphone" / "MacBook Pro Speakers";
  - `playback` and the notification delegate inert; bot presence seeded (`onlineContactAccountIDs`) with no network.
- **Seed content and screenshots:** §11.
- **UI tests:** `app.launchArguments = ["-TaoSDemoMode", "YES", …]` in `TaoSUITests`; this also makes the launch tests hermetic.

---

## 8. Parity map (every checklist id)

Status legend:
- **Kept**: same behaviour, restyled.
- **Moved**: same behaviour in a new place.
- **Improved**: kept, then extended or fixed.
- **Changed**: a deliberate behavioural change; the reason is given.
- **Unchanged**: model or infrastructure with no UI change.

Every PRESERVE clause in the inventory is honoured unless the row says **Changed**.

### 8.1 macOS

| ID | Where it lives in this design | Status |
|---|---|---|
| M-APP-01 | one `TaoClientModel` shared by `WindowGroup(id: "main")`, `Window("Thread")` and `Settings`; `appDelegate.model` assigned in `onAppear`/`onOpenURL`; notification responses buffered until attached (§3.5, §3.8) | Improved |
| M-APP-02 | `NavigationSplitView` sidebar (Chats) + detail (Chat) + one `.inspector` (§3.5); min 860 × 560; window title = contact name; sheets on the root so they work with no chat; windows mirror the selection; ⌘N New Window kept | Improved |
| M-APP-03 | root `.task { startClientSession() }` unchanged (order, statuses, responsiveness); phases drive `syncPhase` UI; the silently created identity keeps its default name until the user edits it — the No Chat Selected state offers Edit Profile… (§4.2; no first-run sheet). The multi-window re-entry BUG stays (G-30 out of scope) | Improved |
| M-APP-04 | polling, backoff and re-registration unchanged; footer Online / Updating… / Reconnecting in Ns / Offline; chat status "Reconnecting in Ns" / "Offline"; the per-cycle reassignment of `onlineContactAccountIDs` stays as today (G-37, §9). The poison-message BUG is out of scope | Improved |
| M-APP-05 | headless `--probe-bot` CLI untouched (stays in `App.init`; its known BUG is outside this redesign) | Unchanged |
| M-APP-06 | persistence unchanged; new snapshot fields Optional (`pinned_chat_ids`, `drafts_by_contact`, `first_unread_by_contact`) (§7) | Unchanged |
| M-APP-07 | `.commands`: File (New Window **⌘N kept**, New Chat ⇧⌘N — the only new key equivalent, Add Contact…, Share My Contact…), Edit, **Chat** menu mirroring every existing custom shortcut, View, Window › Thread kept; ⌘, Settings (§5.1.1) | Improved |
| M-WIN-01 | detached `Window("Thread")`: same id, sizes, restoration, empty state; title "Thread — <name>"; pop-out from inspector ⧉ and menu; async `openWindow` after the model update; inline panel closes on detach; red-close BUG fixed via `onDisappear` → `closeDetachedThreadWindow()`; accepts drops, ⌘V and Edit › Paste into its composer (own key-monitor instance); double-click on the root focuses its composer (§4.11) | Improved (double-click case Changed) |
| M-KB-01 | `TaoKeyboardShortcutBridge` stays **the engine** for all existing custom keys (codes, repeat swallowing, consume rules, one monitor per main window); each instance acts only on **its own** window (`TaoHostWindowReader`) and only without a sheet; the Thread window gets its own instance (⌘V, hold ⌘R); in the Settings window and in sheets the custom keys no longer act; Chat menu mirrors it (§5.1.3) | Changed (scoping; PRESERVE "seen in every app window" dropped deliberately, UX-29/51) |
| M-KB-02 | ⌘V with an image (first pasteboard type) → **staged** in the focused composer (main or thread); text paste untouched; not intercepted in Settings or sheets; refused while editing (toast), still consumed | Changed (G-27 stage instead of send; UX-29 spreadsheet cells paste as text) |
| M-KB-03 | ⌘J → `focusRoster()` + `RosterFocusBridge` scoped to the sidebar's own table (walks up from itself); selects the first filtered chat if none | Improved (UX-52 hardening) |
| M-KB-04 | ⌘L always consumed; focuses the composer; with no chat selected, first selects and commits the top chat | Improved (explicit instead of hidden fallback) |
| M-KB-05 | ⌘K → `rosterSearchFocusRequest` → `.searchFocused` on the sidebar `.searchable` field | Kept |
| M-KB-06 | ⌘; focuses the thread composer when a thread inspector is open, else passes through | Kept |
| M-KB-07 | hold ⌘R = push-to-talk with the recording bar and timer; a release < 0.5 s after recording started discards; repeats swallowed; only the starting keyUp consumed; target captured at **start**; Esc cancels; resign-active switches to the toggled Cancel/Send state; with no chat selected ⌘R passes through; the Chat menu item is the accessibility toggle (a menu click cannot be held) | Improved (G-26, G-29; target-at-start and too-short discard Changed) |
| M-KB-08 | Return/keypad Enter with the **sidebar table** as first responder → `commitRosterSelection()` (monitor); ⌘J → arrows → Return → type flow kept | Kept (hardened) |
| M-KB-09 | arrows switch chat and mark read (kept by decision); ⌘Z/⇧⌘Z; ⌘C/⌘A in large text; ⌘, Settings; **⌘N New Window** | Kept |
| M-LIST-01 | `.searchable(placement: .sidebar)` bound to `rosterSearchText` (trimmed, case- and diacritic-insensitive; name / id / row preview); results are the filtered rows (no message search, G-22 scope); Return opens the first match (clear + focus composer); ⌘K focuses; Esc clears (new); clear button (native) | Improved |
| M-LIST-02 | `List(selection: $model.selectedContactID)` over `chatListContacts` (pinned → activity → no-message contacts); click = select **+** `commitRosterSelection` via the kept `simultaneousGesture`; arrows select only; Return commits; selection persisted in commit | Improved (G-01) |
| M-LIST-03 | sidebar states: skeleton during sync, "No chats yet" + detail actions, "No matches" (`ContentUnavailableView.search`); states are unselectable (§4.3.2) | Improved |
| M-LIST-04 | row: 40-pt photo / initials-gradient avatar (squircle for bots), name (semibold), Bot badge, pin glyph, relative time (G-02), 2-line preview with ticks, "You:", "Draft:", "typing…", unified attachment labels and the "Message" fallback, accent unread capsule 99+ (a11y "<n> unread"); a contact without messages shows "Say hello 👋" / "Bot · tap to start" instead of `shortAccount(accountID)` (the id is in Contact Info and the directory subtitle) | Changed (G-02/05/10/32; preview labels and the account-id fallback Changed) |
| M-LIST-05 | `TaoUIAvatar` presence dot for online bots (kept size `max(7, size × 0.34)`, ring, a11y "Online"); bots only | Kept |
| M-LIST-06 | footer me-bar connection line: dot + "Online" / "Reconnecting in <n>s" (live) / "Offline" (+ "Updating…" during sync); dot a11y = text | Kept |
| M-LIST-07 | sidebar toolbar ✎ New Chat + `person.badge.plus` Add Contact (help "Add bot or contact"); footer `square.on.circle` Share My Contact (help "Share my contact") and `SettingsLink` gear (help "Open settings"); avatar click → Settings › General | Moved |
| M-LIST-08 | unread semantics kept (live incoming in non-active chats incl. thread replies; not history replay); + stream-created messages count; unread band (G-07), mark unread (G-08), Dock badge (G-09); the selected chat now accrues unread while the app is inactive and is marked read on activation; arrow browsing still marks read | Changed (background accrual, G-09) + Improved |
| M-CONT-01 | Add Contact sheet bound to `isAddingContact` (model closes it; `beginAddingContact()` resets drafts), 520 wide, icon-only Close kept (a11y "Close") + Cancel with Esc, inline errors (§4.5.1) | Improved |
| M-CONT-02 | disclosure "Add a Bot by Account ID" (Account ID, Name, **Add Bot**); same `addContactFromDraft()` (creates `.bot`), `canAddContactDraft`, "Adding…", name fallback; Return submits this path; errors inline + toast | Improved (honest label; the sheet's `.defaultAction` **Changed** to the bundle field, §4.5.1) |
| M-CONT-03 | "Link or code" field + `PasteButton` + Add (`.defaultAction`); all accepted formats and the import-all behaviour kept; Return never maps to Add Bot | Kept |
| M-CONT-04 | Choose Baukode from Photos (item reset) / Choose Baukode File… (own importer on the sheet root); routing messages kept (tab name "Account" in the transfer message) | Kept |
| M-CONT-05 | Remove Contact… from row menu, directory row, Contact Info and Chat menu; same dialog copy and `@State` pattern; optimistic purge + restore; "Removed X." / "Removing X failed: …" as toasts; removing the open chat → No Chat Selected (purge sets `selectedContactID = nil` instead of the first contact, §7 G-29) | Improved (post-removal selection Changed, G-29) |
| M-CONT-06 | discovery unchanged (never on history replay; discovered bots labelled person); new chats surface by activity | Unchanged |
| M-CONT-07 | roster sync pull-then-push unchanged (BUG/decide items on overrides are out of scope) | Unchanged |
| M-SHARE-01 | Share My Contact sheet bound to `isSharingContact`: **loading first** (no error flash), avatar 64, name, short id, Baukode 240 on a white card, text, error state + Try Again, icon-only Close kept (a11y "Close") and now Esc (§4.6) | Improved |
| M-SHARE-02 | ShareLink (subject/message kept), Copy Link, Save Baukode… (NSSavePanel, read-write entitlement); statuses → toasts + Activity | Improved |
| M-SHARE-03 | `QRCodeRenderer` (now internal) / `QRCodeImageReader` unchanged; `.interpolation(.none)` | Unchanged |
| M-HDR-01 | `navigationTitle(name)` on the view wrapping chat + inspector (title stays while a thread is open) + `navigationSubtitle` status (G-33) + toolbar avatar → Contact Info + `info.circle` (Chat › Contact Info; no shortcut) | Improved |
| M-HDR-02 | "No Chat Selected" `ContentUnavailableView` (ensō, New Chat, Add Contact, Share My Contact…, Edit Profile…) whenever the selection is nil or dangling (§4.7.7) | Improved (G-29) |
| M-HDR-03 | pane = top stack (pinned + banner) → timeline `.id(contact.id)` → composer; composer state now per chat | Improved (G-05) |
| M-MSG-01 | `ScrollView`/`VStack` (eager, render window) with day capsules and a floating copy, grouping, causal order, roots only; empty / loading states; list cache invalidation unchanged | Improved (G-03) |
| M-MSG-02 | follow on new last root when near bottom or outgoing (incl. self-sync); **growth-follow** when near bottom; opens at the unread band when one exists, else at the bottom; double `scrollTo` kept | Changed (open at the band, G-07) + Improved |
| M-MSG-03 | glass jump-to-latest (36 pt, `chevron.down`) + new-message count; 0.16 s transition kept; help/a11y "Jump to latest"; reused in the thread view | Improved |
| M-MSG-04 | `onScrollGeometryChange` replaces the NSScrollView observer (96 pt threshold kept); no `defaultScrollAnchor(for: .sizeChanges)` | Changed (robustness, UX-52) |
| M-MSG-05 | `scrollTargetMessageID` → double `scrollTo(anchor: .center)` + 1.2 s highlight; target cleared next runloop (re-jump kept); pins on thread replies open the thread | Changed (anchor `.bottom` → `.center`) + Improved |
| M-MSG-06 | `.task(id: contact.id)`: clear the previous chat's band → capture unread anchor → `markChatRead` → `syncChatMetadata` (pins; banner for bots); failure clears pins/banner (kept) | Kept |
| M-BUB-01 | messenger bubbles: theirs left (warm ivory + stroke), mine right (forest green); max width `min(w × 0.70, 560)`; 80 pt opposite space; tails on group ends; grouping; pending = clock glyph with help "Sending..." (no orange tint); whole bubble is the `contentShape` | Changed (familiar messenger styling) |
| M-BUB-02 | inside: image → audio → file → text → footer (order kept); reactions, bot keyboard and thread link moved **outside below** | Changed (documented) |
| M-BUB-03 | in-bubble footer: "edited" · time · clock / ✓ **Sent** / ✓✓ **Read** with help + a11y (kept words); typing glyph while streaming; inline only for single-line text | Changed (glyphs: "Sending..." text → clock, `checkmark.circle.fill` → double tick; words kept) |
| M-BUB-04 | the 3 pt accent bar is replaced by the "N Replies · time ›" link under the bubble | Changed (one thread idiom on both platforms) |
| M-BUB-05 | "N Replies · last time ›" link (`accentText`), hidden inside threads, → `openThread(for:)` | Improved |
| M-BUB-06 | double-click on the **text/padding layer** opens the thread (`simultaneousGesture`, with the decided `highPriorityGesture` fallback on that layer only, §4.8.6); images, buttons, voice and files respond to a single click at once; root in inspector → focus composer; detached window → focus its composer | Improved (UX-44; detached-window case Changed) |
| M-BUB-07 | full context menu (§4.14.2) incl. reaction palette, Copy (parsed), Edit, Pin/Unpin, Reply in Thread, Open Thread in New Window, Quick Look / Open With / Save / Share; now also on thread bubbles and on image areas; same visibility rules (Edit also requires text) | Improved |
| M-CONTENT-01 | Textual markdown, selectable; empty parts skipped; banner uses the same renderer; 24 000 B / 240-line thresholds → fallback | Kept |
| M-CONTENT-02 | markdown image-extraction parser unchanged (escape parity, parens, `<…>`, titles, malformed stays text) | Kept |
| M-CONTENT-03 | skeleton loading, "Image unavailable" failure, loaded → Quick Look; only data:/http(s); a11y "Open <alt or filename>" | Improved |
| M-CONTENT-04 | collapsed preview of the first 4 000 characters (cut at the last whitespace) + Show Full Text / Collapse / Copy Text (copies FULL text); per-row `isExpanded` | Improved (word-boundary cut) |
| M-CONTENT-05 | `LargePlainTextView` (NSTextView, 180/320/520, ⌘C/⌘A, string set only when changed) kept in the bubble | Kept |
| M-ATT-01 | media bubble, edge-to-edge, aspect fit ≤ 320 × 280, "Image unavailable" fallback; decoding unchanged (no cache, G-37 deferred) | Improved |
| M-ATT-02 | click → Quick Look; click-and-hold ≥ 0.45 s → `NSSharingServicePicker` (kept, now anchored at the image); the image area's own menu is **merged** into the message menu (Copy Image, Copy Link (http(s) only), Share…, Save…, Open With…) | Changed (menu merged; UX-21/44) |
| M-ATT-03 | Quick Look panel (zoom, arrows, Share, Open in Preview; Esc/Space) replaces the preview sheet; filename = panel title; size in the tooltip; undecodable → the bubble placeholder | Changed (G-24 native viewer) |
| M-ATT-04 | `TaoImageSharePresenter` kept, anchored at the **bubble / image** through a per-bubble `TaoSharingAnchor` (new `present(items:relativeTo:of:preferredEdge:)` overload) instead of the window centre; Copy Image / Copy Link kept | Improved |
| M-ATT-05 | file chip (film/doc rule kept, size) → Quick Look; Open / Save… / Share… (G-23) | Improved |
| M-ATT-06 | `.onDrop(of: [.fileURL], isTargeted:)` with a drop target highlight; every file → the tray, sent as one message (the "Send N items" sheet is gone); thread-area drops → thread composer; refused while editing / with no chat | Changed (G-27 staging; UX-30; several attachments) |
| M-ATT-07 | Edit › Paste (`onPasteCommand(of: [.image])`) → staged; refused while editing ("Finish editing before sending attachments.") | Changed (G-27) |
| M-AUD-01 | voice bubble: play/pause (help "Play audio"/"Pause audio", a11y "Play"/"Pause", duration as value), pseudo-waveform, duration; single model-owned player with output-device routing; playback stops when its bubble scrolls away or the chat changes (kept) | Improved (G-25) |
| M-AUD-02 | transcript under the player (4 lines + More), selectable; placeholder "Voice message" (was "Audio message"); late transcript updates in place without resetting playback | Changed (placeholder wording, principle 9) |
| M-AUD-03 | 5-bar animated waveform → 30-bar deterministic pseudo-waveform, static when paused, a11y hidden (no per-frame `TimelineView`) | Changed (UX-73 performance, familiar idiom) |
| M-AUD-04 | mic **inside** the capsule (kept); hold = push-to-talk (kept), drag-out cancels, a release < 0.5 s discards, timer, real Button with the accessibility toggle action + "Cancel Recording", race fix; labels and help kept; mic permission and statuses kept; Settings mic used | Improved (G-26; too-short discard Changed) |
| M-AUD-05 | incoming auto-play in every chat kept, now through the single player, so a manual play stops it and nothing overlaps; `clearLocalHistory` stops it. Later fix: a Stop bar above the timeline, Esc, and the note's own bubble pauses it (§4.12 "Stop") | Kept + Improved (Stop) |
| M-AUD-06 | on-device transcription unchanged; language in Settings › Audio | Kept |
| M-BOT-01 | typing bubble (`TimelineView` dots — Timer leak fixed); "typing…" in footer, header and row (G-10); growth-follow | Improved |
| M-BOT-02 | bot keyboard grid (`TaoInlineKeyboardLayout`, ≤ 3 text / ≤ 6 glyph per row) under incoming bubbles; one-shot disable of **all** buttons (persisted); pending spinner; reply inherits thread root; **outgoing = read-only preview chips**; parser unchanged | Changed (outgoing no longer pressable; layout) |
| M-BOT-03 | collapsible banner card for bots (markdown + images + large-text fallback + keyboard-grid buttons); buttons never disabled; spinner until refresh or 5 s; hidden reply + banner re-fetch unchanged | Improved |
| M-REACT-01 | reaction chips under the bubble; **tap toggles** mine (kept); mine highlighted; count ≥ 2 shown; order count → quick order → emoji; who-reacted tooltip + right-click menu (G-36); a11y label; works in threads | Improved (order Changed, UX-25) |
| M-REACT-02 | the same 8 emoji (toggle) as a palette row at the top of the context menu, replacing the "React" submenu, + the hover-bar popover; the submenu returns only on a platform that fails the §4.13 screenshot check | Changed (one level up; same set and semantics) |
| M-REACT-03 | edit accessory with the original text; raw text loaded; pre-edit draft saved and restored; focus moves to the field; ✓ submit glyph; **Esc cancels**; empty submit cancels; attach disabled, staged tray hidden but preserved; per-chat edit (never submits another chat's edit) | Improved (Edit hidden for voice/file-only messages, UX-24 — **Changed**; §4.14 row 8) |
| M-REACT-04 | Copy = **parsed** visible text (markup stripped); the markdown body stays selectable | Changed (UX-23) |
| M-PIN-01 | pinned glass bar: "Pinned i of N", preview (fallbacks kept), thumbnail, cycling, list menu, history-around fetch kept, highlight; errors → toast; `pinnedAt` ordering | Improved |
| M-FWD-01 | "Forward…" in the message menu (§4.14.2 item 2a) → `TaoForwardPicker` off `model.forwardRequest`; one message to one chat; "Forwarded to X." toast; the selected chat does not move | New (G-21) |
| M-FWD-02 | "Forwarded from <name>" above the bubble (§4.8.11); this device's own roster name wins over the label the forwarder sent | New (G-21) |
| M-PIN-02 | Pin / Unpin in the context menu (non-optimistic kept; spinner until re-sync); "Pinned." / "Unpinned." / "Pin failed: …" → toasts | Improved (id-less Pin hidden, UX-24 — **Changed**; §4.14 row 9) |
| M-THR-01 | inspector column (min 300 / ideal 360 / max 520; chat ≥ 300; where a wide sidebar leaves less than 600, the two share it) with a divider to drag, in plain views: `HSplitView` and `.inspector` count the sidebar into their minimum width and leave an empty strip beside the chat in a narrow window; `.id(threadRoot.id)`; global selection semantics (hides in other chats, reappears); drops on the thread pane now go to the thread | Changed (own column; drop routing) |
| M-THR-02 | inspector header "Thread · with <name>", ⧉ "Open Thread in New Window" (inline only; help kept), ✕ "Close Thread" (help kept) | Improved |
| M-THR-03 | root (no summary) + "N Replies" divider + replies, empty "No Replies Yet" (iOS wording, was "No replies yet"); anchors, follow and jump (14/16 pt) kept; replies now get the context menu and hover bar; double-click on the root focuses the composer | Improved (empty-state wording Changed) |
| M-THR-04 | thread composer: `+` Photo or Video / File, growing editor, send inside the capsule, staged previews with remove; Return / ⇧Return / Esc; draft and staging in the model per root (survive close/switch/detach); edit mode for my replies (`submitEdit(messageID:text:)`); ⌘V / Edit › Paste / drops stage here (every file into the thread tray, sent as one reply); layout bug fixed; no mic (⌘R records into the main chat) | Improved (draft lifetime Changed) |
| M-THR-05 | focus on appear, root change and ⌘; — the main composer no longer steals focus when the inspector changes | Improved |
| M-THR-06 | `openThread(for:)` semantics (canStartThread, same root → refocus, different root → nil then new), `closeThread()`, flat threads, replies hidden | Kept |
| M-COMP-01 | [+] · capsule [field · mic↔send inside] · staged tray · edit accessory; placeholder "Message <name>"; overlap and placeholder-inset bugs fixed | Improved |
| M-COMP-02 | `GrowingMessageEditor` (NSTextView, 30→92 pt, plain text, undo, set-only-when-different) bound to the per-chat draft | Improved (G-05) |
| M-COMP-03 | Return / keypad Enter send (⌘/⌥/⌃+Return too), ⇧Return newline, IME `hasMarkedText()` guard (new), Esc cancels edit (main, new) / closes thread (thread, kept); Return still no-ops when nothing to send | Improved |
| M-COMP-04 | edge-triggered focus counters kept (`composerFocusRequest`, ⌘L); focus on commit; deferred first responder | Kept |
| M-COMP-05 | Send inside the capsule, shown only when sendable (mic otherwise); accent when enabled; help/a11y "Send" | Changed (UX-32 mic↔send swap) |
| M-COMP-06 | `+` menu "Photo or Video…" / "File…" (NSOpenPanel, routing kept, no size limit); **disabled while editing** | Changed (disabled while editing, UX-34) |
| M-COMP-07 | staged tray (image 56 thumbnail, file chip, remove "Remove attachment"); image + file coexist; `stagedAudio` still counts toward canSend | Kept (per chat) |
| M-COMP-08 | optimistic pending + background delivery pipeline unchanged; draft cleared immediately (kept) | Unchanged |
| M-SET-01 | Settings scene, tabs General · Audio · Account · Advanced, grouped forms, fixed width 600, height follows the selected tab (max 720, then the Form scrolls), not resizable; each importer on its own subview; live bindings | Changed (regrouped; size; nothing removed) |
| M-SET-02 | Settings › General › Profile: avatar choose/remove (types, validation, statuses kept → toasts), Display name commits on Return/blur with **one** broadcast (`commitProfile`), Share Profile Now | Changed (UX-63 no per-keystroke broadcast) |
| M-SET-03 | Settings › Advanced › Server: Server URL and Device label with today's live bindings (URL applied immediately and reloads Server Info; label saved on change), Register Account / Register Device (statuses kept → toasts) | Moved |
| M-SET-04 | Settings › Advanced › Storage: count + Clear Local History… with the same dialog copy ("on this Mac"); effects unchanged | Moved |
| M-SET-05 | status → Settings › Advanced › Connection & Activity (current status, sync phase, push status, **Activity log** of the last 100) + in-context toasts for user actions | Improved (G-17) |
| M-SET-06 | Settings › Advanced › Server Info (same rows, Refresh, `.task(id: serverURL)`, direct `TaoServerClient`) | Moved |
| M-SET-07 | Settings › Audio unchanged (Microphone, Speaker, Speech language, Reload, red Recording label; picker onChange rule kept) | Kept |
| M-SET-08 | Settings › Account › Identity (Account ID copy row kept, Device ID, keys) + own fingerprint; Create New Account / New Device ID kept without confirmation | Improved |
| M-SET-09 | Settings › Account › Transfer: warning kept; Export Account Code → the code, 220, on a **white card** with a11y label; Save QR… (removed in Dec 2026); payload lifetime unchanged | Changed (white card + a11y label) |
| M-SET-10 | Settings › Account › Use an Existing Account: Photos / File importers (own subviews), no confirmation (kept); transfer statuses kept → toasts; a bundle Baukode fills `contactBundleDraft` (kept) + info toast | Moved |
| M-NOTIF-01 | APNs callbacks unchanged; push status in Connection & Activity | Unchanged |
| M-NOTIF-02 | authorization at startup unchanged; + `UNUserNotificationCenterDelegate` routing, foreground rules, Dock badge | Improved (G-28/G-09) |
| M-NOTIF-03 | `taos://` semantics unchanged (transfer immediate; bundle imports all + selects first; key-export retired; unsupported); window behaviour unchanged (no `handlesExternalEvents`, G-30); results → toasts | Improved |
| M-A11Y-01 | every label and tooltip kept verbatim (§6.1), incl. the icon-only "Close" of the Mac sheets and "Sent"/"Read"; one image label; new labels for chips, typing, the mic's "Cancel Recording" action and bubble actions | Improved |

### 8.2 iOS / iPadOS

| ID | Where it lives in this design | Status |
|---|---|---|
| I-APP-01 | one `TaoIOSModel`, one `WindowGroup`; app delegate + notification delegate; `appDelegate.model` assigned in `onAppear` and `onOpenURL` | Improved |
| I-APP-02 | `switch model.screen` kept: `.keys` → Welcome/Move/Profile pages (view-local sub-steps), `.bundle` → Add Your People, `.roster` → tab bar (iPhone) / split view (iPad); bundle import after onboarding **no longer resets it** (§7.3) | Improved (BUG fix) |
| I-APP-03 | `.task(id: model.sessionTaskID) { startClientSession() }` unchanged (cancelled by SwiftUI; statuses → `syncPhase` + Activity) | Unchanged |
| I-APP-04 | polling and re-registration unchanged; equality gating kept and extended to every new `@Published`; lamp + title show the state | Kept |
| I-APP-05 | **decided:** navigation is model-owned (G-29 scope) and every iPad window mirrors it, exactly like Mac windows mirror `selectedContactID`; sheets/popovers/covers stay per window; composer state keyed by contact; scan presenters attach to each window's topmost surface; the rest of the mirrored state (thread selection, recording, multiple polling loops) remains (G-30 out of scope) | Changed (two iPad windows now show the same chat; per-window navigation is G-30) |
| I-APP-06 | persistence unchanged; Keychain identity ⇒ onboarding skipped; new fields Optional (`kind`, `profile_display_name`, `profile_avatar`, `pinned_chat_ids`, `drafts_by_contact`, `first_unread_by_contact`, audio `duration`) | Unchanged |
| I-APP-07 | every status string routed (§4.21 classes A–K): user-action errors / confirmations → toasts, pull-to-refresh → info toast, background → connection state, onboarding → footnotes; **all** → Activity log | Improved (G-17) |
| I-ONB-01 | Apple-style pages: 3 page dots, paper background, one 520 pt column, bottom buttons in a safe-area inset | Changed (UX-57 double titles) |
| I-ONB-02 | page ② Move Your Account (Scan / Photos / Files, status footnote) + page ③ Your Profile (Continue = Next, disabled without a name); view-local page rules (§4.1); no confirmation (kept); transfer with contacts → roster, without → ③ | Improved (G-14) |
| I-ONB-03 | page ④ Add Your People: Scan / Photos / Files / always-visible link field (URL keyboard, no autocap) + Paste / Download Contacts (`canAddBundle`) / kept result strings / **Start Messaging** or **Skip for Now** (never disabled); own account skipped; no Back to step 1 | Changed (headline, button titles, disclosure removed) |
| I-Baukode-01 | full-screen scanner cover from the topmost presenter: viewfinder, Close, torch, rotation relayout, stop on disappear, denied state with Open Settings; one-shot `didScan` kept; no in-scanner Photos shortcut (it would re-create the UX-59 race) | Improved |
| I-Baukode-02 | photo / file scan presenters driven by the same model flags, attached by the presentation host to the **topmost** presenter (root or sheet) — sheets no longer dismiss first; item reset and security-scoped reads kept | Changed (UX-59 fix) |
| I-Baukode-03 | purpose routing and wrong-type strings kept; one-shot flow kept (scanner closes, full message as toast / footnote) | Kept |
| I-QR-04 | renderer kept (`.interpolation(.none)`, CIContext per render as today); 240 / 220 pt on white cards with a11y labels; My Baukode gains Share Baukode (the transfer code stays unshareable, as today) | Improved |
| I-LIST-01 | Chats tab: `List` in the split-view sidebar (stack on iPhone), large title "Chats", programmatic navigation (§3.6); order = G-01 (every contact listed) | Changed (native List, G-29) |
| I-LIST-02 | row: 52-pt avatar (squircle bots), name (bold when unread), Bot badge, pin glyph, relative time (G-02), 2-line preview ("You: " + ticks, "Draft:", "typing…", "Photo"/"Voice message"/"File"/"Video"/"Message" fallbacks), badge + system disclosure chevron; a contact without messages shows "Say hello 👋" / "Bot · tap to start" instead of the short account id; VoiceOver "Open chat with …, N unread" + "Opens chat" kept (+ pinned/bot/typing/draft) | Changed (account-id fallback) + Improved |
| I-LIST-03 | `ContentUnavailableView` "No Chats Yet" + Add Contact / Show My Baukode (reachable with zero contacts or after removing the last) | Improved |
| I-LIST-04 | pull-to-refresh kept; result as info toast "Up to date" / "N new messages" (raw strings in Activity) | Kept (feedback now visible) |
| I-LIST-05 | Chats toolbar: lamp (leading), ✎ New Chat (trailing); Add Contact + Share My Contact in Quick Actions / directory / Settings; Server Info + Account in the Settings tab (iPad: me-bar → Settings sheet) | Moved |
| I-LIST-06 | per-window `activeSheet` router extended (`.newChat`, `.addContact`, `.shareContact`, `.settings` (iPad), `.sendItems`); dismissed (or set to Settings on iPad) on `navigationEvent`; sheets no longer need to dismiss themselves before pickers (§3.7) | Improved |
| I-LIST-07 | always-visible **connection lamp** (green / orange / red; a11y "Connected" / "Updating" / "Offline" with the latest status as value) + title "Updating…" / "Offline"; the latest status text is one tap away (first row of Connection & Activity); user-action results → toasts; the bottom developer-string bar is removed | Changed (UX-02 lamp kept) |
| I-LIST-08 | `TaoUIAvatar` with the **same** hash, palettes and initials (shared with macOS); squircle for bots; a11y "<name> avatar"; sizes 52/40/32/96/88/64 | Kept |
| I-LIST-09 | unread semantics kept (incoming non-self-sync incl. thread replies and stream anchors, not history) + band, manual unread, app badge; the active chat now accrues unread while the app is in the background (G-07/08/09) | Changed (background accrual, G-09) + Improved |
| I-CONT-01 | Remove from trailing swipe, row menu, directory, Contact Info; same dialog, `@State` pattern, optimistic purge + restore; "Removed X." / "Removing X failed: …" toasts | Improved |
| I-CONT-02 | Add Contact sheet: Scan Baukode, link + Paste + Add (`canAddBundle`), Photos, Files; pickers present **over** the sheet; success closes the sheet and opens the first chat; failure inline + toast | Changed (closes on success; UX-59) |
| I-CONT-03 | bundle pipeline unchanged (import all, subscriptions, own skipped); kind nil on the wire + roster pull; **no onboarding reset** after onboarding | Improved (G-13, §7.3) |
| I-CONT-04 | discovery unchanged (never on replay); kind nil on the wire | Unchanged |
| I-CONT-05 | "Contact Missing" / "This contact is no longer in the roster." state (kept copy) + Back to Chats; contact re-resolved each render; no composer, **no Talk**, no info | Improved (BUG fix) |
| I-SHARE-01 | My Baukode (push / sheet): loading → Baukode card 240 (a11y kept) with profile name, Share Link (subject/message kept), **Share Baukode**, Copy Link (toast visible in the sheet); error + Try Again; bundle validity rules kept | Improved |
| I-SET-01 | Settings › Account: Account ID copy row (kept component), Device ID (read-only, kept), own fingerprint | Moved |
| I-SET-02 | Settings › Audio › Speech language (same picker and kept label, footnote, no-write-in-onChange rule, equality gating) | Moved |
| I-SET-03 | Settings › Advanced › Storage: Clear Local History… (disabled without history) + count; dialog names the real device model | Moved (copy fix UX-78) |
| I-SET-04 | Settings › Account › Transfer to Another Device (Export Account Code → the code on a white card; no share/save, as today) / Use an Existing Account (Scan / Photos / Files over the Settings surface; no confirmation, as today); a zero-contact import lands on onboarding ③ (§4.18) | Improved (white card, UX-59 pickers) |
| I-SET-05 | Settings › Advanced › Server Info (same sections, Refresh, local state, re-entrancy guard) + Push Notifications row | Moved |
| I-HDR-01 | principal toolbar button: avatar 32 + name + status (G-33), max width 240, VoiceOver combined + hint; tap → Contact Info; hidden when the contact is missing; the short account id caption moves to Contact Info | Changed (caption) + Improved |
| I-HDR-02 | trailing **Talk** capsule (`person.wave.2.fill` + "Talk", icon-only when tight; a11y "Walkie-Talkie") → walkie cover; hidden when the contact is missing | Improved (labelled; BUG fix) |
| I-MSG-01 | `.task(id:)` enterChat + poll + metadata; `.onAppear` enterChat; `.onDisappear` leaveChat (kept); main-chat recording discarded in `selectChat(_:)` on chat change / back (not `onDisappear`) | Changed (consistency with thread/walkie) |
| I-MSG-02 | windowing by estimated height (pages of ~3 200 pt), held position while a page lands above; `.id(contact.id)`; the window expands for scroll targets, or detaches around a far one | Improved |
| I-MSG-03 | follow rules (64 pt, last-root trigger, outgoing) + growth-follow via `onScrollGeometryChange`; double `scrollTo`; jump button (glass/material, `chevron.down`, count); forced scroll resets the window to 80 | Improved |
| I-MSG-04 | pin jump with window expansion (fixes BUG), `anchor: .center`, highlight, thread-reply pins open the thread; history-around fetch kept; "Pinned message is not loaded." toast | Changed (anchor) + Improved |
| I-MSG-05 | chat pull-to-refresh kept unconditionally (identity stable), result toast; "Say hello" empty state + "Loading messages…" | Improved |
| I-MSG-06 | `.scrollDismissesKeyboard(.interactively)` on chat and thread | Kept |
| I-PIN-01 | pinned glass bar (cycling, list, thumbnail) + collapsible bot banner card; the banner is fetched for bots and unknown kind only (was every contact); bar/banner collapse when empty; within the iPhone top-stack budget | Changed (banner fetch, G-13) + Improved |
| I-PIN-02 | Pin / Unpin in the context menu (non-optimistic; spinner); **hidden for id-less** pending messages; still offered on thread replies | Changed (UX-24) |
| I-PIN-03 | banner buttons: hidden reply (suppress), never disabled, spinner until refresh or 5 s, "Button failed: …" toast | Improved (UX-60) |
| I-BUB-01 | ink / paper bubbles, tails, grouping, width from the measured timeline width (`onGeometryChange`, no `UIScreen.main`), 48 pt opposite space, `.id(message.id)`; order inside kept, reactions/keyboard/thread link outside | Improved |
| I-BUB-02 | in-bubble footer: time, "edited", "typing…", clock / ✓ **Sent** / ✓✓ **Read**; pending beats read; secondary tokens | Changed (read glyph → double tick; words kept) |
| I-BUB-03 | typing bubble (`TimelineView` dots) for empty streaming; space placeholder for non-streaming empty; `thread_root_id` kept | Kept |
| I-BUB-04 | double-tap on the text layer (`simultaneousGesture`) opens the thread (kept); + swipe-left, menu "Reply in Thread", link, VoiceOver action | Kept |
| I-BUB-05 | "N Replies · time ›" link replaces the border/stripe/shadow/capsule; a11y "Open thread, <summary>" kept; suppressed in the thread view | Changed (one idiom) |
| I-BUB-06 | system context menu with bubble preview + reaction palette + items (§4.14.1) incl. Select Text, Copy Image, Share… (kept `UIActivityViewController` with the Copy Image activity), Save to Photos; images show the **message** menu; thread-sheet bubbles: Edit targets the thread composer | Improved |
| I-BUB-07 | bubble label format kept and extended (pending/sent/read, edited, reactions, thread); `children: .contain` so inner controls are reachable; full action set | Improved |
| I-CONTENT-01 | Textual markdown (white on outgoing) with inline selection kept; + a Select Text sheet as a second door; the bubble owns no image sheet (viewer); no large-text fallback (as today) | Kept (+ Select Text) |
| I-CONTENT-02 | inline images: same parser and rules, skeleton / failed / loaded, tap → viewer, long-press → message menu (Copy Link for http(s)), a11y kept | Improved |
| I-BOT-01 | keyboard grid under incoming bubbles; one-shot all-buttons disable (persisted, double lock kept); local lock **after** the model accepts (`-> Bool`); outgoing read-only preview; parser unchanged (line-start `:::`) | Improved (BUG fix; outgoing preview Changed) |
| I-REACT-01 | the same 8 emoji (toggle, optimistic, "Reaction failed: …") as the palette row of the long-press menu, replacing the submenu; the submenu returns only if the §4.13 screenshot check fails | Changed (one level up; same set and semantics) |
| I-REACT-02 | chips under the bubble: tap toggles (kept), mine highlighted, count, long-press → who reacted (G-36) | Improved (order Changed to count → quick order → emoji, UX-25) |
| I-REACT-03 | edit accessory with the original text; field auto-focuses; attach **disabled**; staged attachments **preserved** (hidden) instead of cleared; empty submit cancels; per-chat edit; "Edited." / "Edit failed: …" | Improved (staged handling Changed, §7 G-05; Edit hidden for voice/file-only messages, UX-24 — **Changed**, §4.14 row 8) |
| I-REACT-04 | Copy = parsed text (`:::` stripped), hidden when empty; + Select Text, Copy Transcript | Kept |
| I-ATT-01 | media bubble edge-to-edge, aspect fit (never cropped), fallback; decoding unchanged (no cache, G-37 deferred) | Improved |
| I-FWD-01 | "Forward…" in the message menu (§4.14.1 item 1a) → `TaoIOSForwardPicker` off `model.forwardRequest`; one message to one chat; "Forwarded to X." toast; navigation does not move | New (G-21) |
| I-FWD-02 | "Forwarded from <name>" above the bubble (§4.8.11); this device's own roster name wins over the label the forwarder sent | New (G-21) |
| I-ATT-02 | full-screen media viewer (zoom transition, pinch/pan, paging, Share, Save, Reply, Info with filename/size) replaces the 0.72 sheet | Improved (G-24) |
| I-ATT-03 | long-press → the message menu; its Share… opens the kept `UIActivityViewController` with the source URL and the custom "Copy Image" activity; Save to Photos; `NSPhotoLibraryAddUsageDescription` added | Changed (long-press opens the menu first, UX-21; crash fix) |
| I-ATT-04 | file chip (video-icon rule kept) → Quick Look; Share… (system sheet incl. Save to Files) | Improved (G-23) |
| I-ATT-05 | `+` menu Camera (availability check) / Photo Library / Files (statuses kept, no size limit); items stage; **disabled while editing** | Changed (disabled while editing, UX-34) |
| I-ATT-06 | camera capture bridge (photo, full-resolution JPEG, refused while editing) | Changed (no 4 MB downscale) |
| I-ATT-07 | staged tray inside the composer, **per chat**, up to 10 photos and files (XOR gone), remove "Remove Attachment" per item; caption = draft; no longer cleared by `beginEdit` (hidden and preserved) | Changed (G-05; several attachments) |
| I-ATT-08 | paste image → **staged** (first image; image beats text kept; no size limit; refused while editing) | Changed (G-27) |
| I-AUD-01 | voice bubble: duration, pseudo-waveform, single player, AVAudioSession playback; playback stops when its bubble scrolls away or the chat changes; a11y "Play Audio"/"Pause Audio" kept (duration as value) | Changed (stops on disappear; one player, G-25) |
| I-AUD-02 | mic inside the capsule (chat and thread): hold = PTT (kept), slide-cancel, a release < 0.5 s discards, timer, haptics, real Button with the accessibility toggle action + "Cancel Recording" + Magic Tap, race fix; per contact + thread state; thread-sheet dismiss discards (kept); statuses kept | Improved (G-26; too-short discard Changed) |
| I-AUD-03 | Walkie full-screen: hold to record (kept), slide-away cancel, timer, too-short discard, visible errors in the status line, race fix; labels/hints/toggle action kept; Close discards | Improved (G-26) |
| I-AUD-04 | walkie auto-play + TTS only while open (kept); auto-play through the single playback controller; TTS on the existing synthesizer; a **streamed** reply is spoken by `.streamDone`, never per delta (§4.12). Later fix: a Stop in the cover's status line, and Close silences the sentence in progress (§4.19) | Changed (streamed replies were silent — BUG; Stop added) |
| I-AUD-05 | on-device transcription unchanged; microphone usage text fixed | Kept |
| I-THR-01 | `.inspector` → sheet in compact width (large detent, drag indicator), column on iPad (replaces `.sheet(item:)`); derived-binding semantics (nil → close); `openThread` guarded + dismisses the keyboard | Changed (native container) |
| I-THR-02 | "Thread · with <name>", root, divider, replies / "No Replies Yet", composer, Close; draft kept per root; editing replies in **this** composer (`submitEdit(messageID:text:)`); recording discarded on dismiss | Improved (UX-22; draft lifetime Changed: kept per root instead of lost on dismiss) |
| I-THR-03 | anchors, 64 pt threshold, double `scrollTo`, follow on last reply, jump button kept; + growth-follow | Kept |
| I-THR-04 | thread composer = the same UIKit bridge (Return: software newline, hardware send), thread-scoped mic, Send (a11y "Send Thread Reply"), `canSend` = trimmed text; paste is text-only (the bridge's image-paste closure is nil in threads); `thread_root_id` payload unchanged | Changed (reliable Return semantics) |
| I-COMP-01 | [+] · capsule [field · mic↔send inside] on the bottom bar; tray and edit accessory; whole capsule tappable; `canSendDraft(for:)` | Changed (UX-32 no longer both visible) |
| I-COMP-02 | `TaoIOSComposerTextView` / `TaoIOSImagePastingTextView` kept with every stability invariant (clamp, set-only-when-different, async height, FocusState mirror, never resigns) and **exactly four edits** (§4.10): software Return = newline, hardware keyCommands + IME guard, staging paste (nil in threads), line-clamp parameter; binding → per-contact state | Improved |
| I-COMP-03 | software Return = **newline**; hardware Return = send, ⇧Return = newline; Return with empty edit text still cancels | Changed (iPhone messenger convention) |
| I-COMP-04 | background send pipeline unchanged | Unchanged |
| I-COMP-05 | no new shortcuts (no `.commands`, no `.keyboardShortcut`); hardware Return/⇧Return/Esc in the composer; focus rules (Edit focuses; thread auto-focuses; iPhone no autofocus on open; iPad autofocus with a hardware keyboard); equality gating kept; iPad drag-and-drop staging (new) | Improved |
| I-NOTIF-01 | APNs token path unchanged; push status visible in Connection & Activity / Server Info | Improved (visibility) |
| I-NOTIF-02 | Notification Service Extension unchanged (entitlement and double-completion fixes are N-06, out of scope) | Unchanged |
| I-NOTIF-03 | `taos://` semantics unchanged + toasts; bundle links after onboarding no longer reset onboarding; identity still required | Improved |
| I-A11Y-01 | all labels and hints kept verbatim (§6.1) + the mic's toggle action, "Cancel Recording", Magic Tap, rotors, Large Content Viewer, reachable inner controls; bubble width Dynamic-Type aware | Improved |

### 8.3 Notifications requirements (inventory §8.6)

| ID | Where | Status |
|---|---|---|
| N-01 | tap → `openChat(accountID:messageTransportID:)` (Mac) / `handleNotificationResponse` → navigation request (iOS) + scroll / history-around fetch + highlight; cold-launch buffering; unknown-sender retry (§3.8) | Implemented (G-28) |
| N-02 | `willPresent` → `presentationOptions(forSender:)` suppresses the chat on screen | Implemented |
| N-03 | `markChatRead` clears delivered notifications (thread-id `taos-<account>`); Dock / app badge from `totalUnreadCount` | Implemented (G-09) |
| N-04 | no UI and no client change; recorded in §9 as out of scope (G-40) | Waived (out of scope, G-40) |
| N-05 | (b) **decided**: iOS bundle links keep requiring an identity ("Set up your TaoS identity before adding contacts.", kept) and no longer reset onboarding (§7.3 #1). (a) confirmation before a `transfer-account` import — deep link and code — is **built** (Nov 2026, with the ten-minute transfer code, protocol.md "Account Transfer QR"): replacing another account asks **Replace this account?** (§4.18); extended Dec 2026: other keys for this account, another server, and a link on an empty device ask too | Implemented |
| N-06 | the Notification Service Extension stays as it is (I-NOTIF-02); nothing in this redesign depends on it (N-01…N-03 work without it). The three fixes — communication-notification entitlement + `NSUserActivityTypes` (or dropping the `INSendMessageIntent` code), a single `contentHandler` call, a download size cap — are NSE/provisioning work outside the in-scope list and are listed in §9 | Deferred (not in the in-scope list; flagged) |
| N-07 | not built (optional in the inventory; not in the in-scope list). When built it is one `TaoQRCodePayload.parse` case for `taos://chat/<accountID>` that calls the existing routing — macOS `openChat(accountID:messageTransportID: nil)`, iOS `navigate(to: .chat(contactID:messageID: nil))` — and nothing else (§9) | Deferred |
| N-08 | `taos://` semantics and every status string kept (toasts + Activity log) | Kept |

---

## 9. Deliberate non-goals and deferrals

**Out of scope (would need protocol, server or multi-window work). None of these may appear as dead UI:**
- Group or family chats (G-35). The protocol is 1:1: no group creation, member lists or sender names in bubbles.
- Human typing indicator (G-11) and real presence / last seen for people (G-12). Only bots show "online" (presence, ported to iOS) and "typing" (streaming).
- Mute (G-06), delete message (G-19), quote-reply (G-20; done 2026-11-12 as **Reply**, docs/client.md "Replies": the default reply between people, Reply in Thread with bots), contact rename (G-15), contact requests / block (G-38).
- ~~forward (G-21)~~ — **built after the redesign** (§4.4.1, §4.8.11): it needed the payload's new optional `forwarded_from`, which is the protocol work this list meant. Nothing else about it is new transport: a forward is an ordinary message.
- Failed-send state redesign and delivered-vs-read semantics (G-18). Pending keeps retrying silently with a clock glyph; the double tick keeps today's word **Read** and meaning (a receipt means the message reached a device).
- `push_behavior: "suppress"` for control messages (G-40 / N-04), history limits / per-chat caches (G-31), one session loop per app and per-window state (G-30) — including per-window navigation on iPad, `handlesExternalEvents` for `taos://` links on the Mac, and the global thread/recording/scanner state — and the poison-message stall and probe-CLI bug (M-APP-04/05 BUGs).

**Not in the in-scope list, therefore deferred (each is a ready-to-build note, not UI):**
- **UX-61:** confirmations before Create New Account and New Device ID. (~~N-05 (a) / UX-62~~ — **built in Nov 2026**: a transfer that would replace another account asks first, and the transfer code is hidden after ten minutes, §4.18.)
- **N-06:** communication-notification entitlement + `NSUserActivityTypes` (or dropping the `INSendMessageIntent` code), a single NSE `contentHandler` call, and an NSE download size cap.
- **N-07:** a `taos://chat/<accountID>` link (the routing it would call already exists).
- ~~**G-37 performance work**~~ — **built after the redesign**, because the deferral was measured on a real roster (348 messages, 11 chats) and cost seconds: the cache was 20.3 MB (9.8 MB of message attachments, 9.0 MB of avatars, one of them 4 MB), every one of the ~40 save paths re-encoded all of it on the main actor, opening a chat wrote 11.8 MB, launch parsed the markdown of all 348 messages, and a full-resolution photo was decoded on **every** body pass for a 40 pt circle. What shipped, on both clients: attachment bytes moved to one file each in `TaoAttachmentStore` (the snapshot keeps a `storage_id` reference, reads the old inline shape, and sweeps unreferenced files once per launch); received avatars stored at display scale (512 px); `saveSnapshot` coalesced into one write per burst, written off the main actor through `TaoSnapshotWriter` and flushed synchronously when the app leaves; markdown parsed lazily and memoised per text (`Tao[IOS]ParsedMessageMemo`), with the menu's fenced-code and inline-image scans memoised too; per-key `messagesByContact` invalidation; and a downsampling decode cache (`Tao[IOS]ImageThumbnail`) at every draw site, full resolution kept for the viewer, share and save. Measured after, same data: launch reads 618 KB instead of 19.8 MB, parses 6 messages instead of 348, decodes 584 KB of avatars instead of 5.8 MB; opening a chat writes nothing instead of 11.8 MB. **Follow-up (done):** both models moved from `ObservableObject`/`@Published` to `@Observable`, so a view re-runs only when a property it read changes (state that was never published is `@ObservationIgnored`, and the memoised list/timeline caches register access to `messagesByContact` on a hit); snapshot JSON encoding moved onto the `TaoSnapshotWriter` queue with the write; the Mac `onlineContactAccountIDs` is equality-gated; the iOS QR renderer keeps one `CIContext`.
- **Message search** (global or in-chat). In-chat search was allowed "if cheap"; it is not cheap here (a second search field inside the chat, render-window expansion for every hit), so G-22 is contacts-and-chats search only.
- ~~**A message text-size preference**~~ — **built later:** Settings › Chats on both clients, per device (`@AppStorage`). Mac: 12–22 pt through the `taoMessageFontSize` environment value (default 14); iOS: System (Dynamic Type) or a pinned `DynamicTypeSize` applied to the bubble rows only. Still deferred: a **Mac first-run welcome sheet** (needs an "identity created this launch" model flag; the No Chat Selected state offers Edit Profile… instead), an **iOS large-text fallback** (the KEEP list names only the Mac one), a **Now Playing capsule** (G-25 asks only for one player at a time), **hands-free tap-to-record** (G-26 asks only for an accessibility toggle), walkie extras (idle-timer override, last-incoming card, "is talking" status), Mac Server URL validation, and new keyboard shortcuts (↑ to edit, next/previous chat, ⌘F, ⌘I, ⇧⌘U, iPad `.commands`).

**Deliberately left out even though cheap (simplicity):**
- A **tab bar on iPad and Mac.** It would give a double sidebar or collide with the iPadOS floating tab bar, and `.sidebarAdaptable` is forbidden. Those platforms keep native sidebar and me-bar navigation while the four phone destinations remain tabs.
- A **custom long-press overlay** (Telegram-style lifted bubble). The system context menu with a palette row is more accessible and far less code.
- **Wallpapers, textures and patterned backgrounds.** Plain paper only.
- **Filter chips** in the chat list (All / People / Bots / Unread). A 3–30 contact circle doesn't need them; the directory groups by kind.
- **Reactor mini-avatars inside chips.** In a 1:1 chat they carry little information; who-reacted lives in the long-press or hover menu.
- **Telegram's spacer-run footer trick.** Injecting clear or figure-space characters into Textual markdown pollutes selection and Copy. The footer is inline only for single-line text.
- **`defaultScrollAnchor(.bottom, for: .sizeChanges)`**, which can shift content while the user is scrolled up. Growth-follow uses `onScrollGeometryChange` near the bottom only.
- **Button-parser unification** (R-33). Parsers stay per platform (Mac `:::` anywhere, iOS line-start). Only rendering is unified: an equal-width grid, and read-only on my own messages.
- **Bundle review list** before import (R-14). Imports stay all-at-once, as today.
- **Onboarding model changes.** No new persisted onboarding steps, no change to the notification-authorization timing, and no new `screen` cases. Pages are view-local.
- Slide-up-to-lock recording, real audio waveforms, waveform seeking, playback speed, recording level meters, drag-out of attachments on the Mac, link previews, stickers/GIFs, an emoji picker beyond the 8, archive, per-chat notification settings, an auto-play toggle, `⌘1…⌘9` chat shortcuts, sharing or saving the private-key transfer code on iOS, and a second search field on the Mac.
- Unifying the two models, and moving attachments out of the JSON/UserDefaults snapshots.

---

## 10. Shared design-system file — `Client/TaoS/TaoS/TaoUI.swift`

**Scope and rules (kept deliberately small, per the brief: tokens, avatar palette/initials, bubble shape, date formatting, message grouping helpers)**
- A single file compiled into **TaoS** (automatic) and **TaoSiOS** (added to PBX by hand, §7.0). It references **no model types**; call sites map `TaoChatMessage` / `TaoIOSChatMessage` into the plain value types below. It contains exactly §10.1–§10.7; everything else is a per-target component (§10.8).
- Imports: `SwiftUI`, and `#if os(macOS) import AppKit` / `#else import UIKit`. Every AppKit/UIKit use is inside `#if os(macOS)` / `#if os(iOS)`; every macOS-unavailable API (`contentShape(.contextMenuPreview/.hoverEffect, …)`) is inside `#if os(iOS)`.
- The app targets default to `MainActor` isolation. Every **pure helper is `nonisolated`** (date formatting, grouping, palette index, initials) so it can be unit-tested from `TaoSTests` (hosted by the macOS app; the test target has no default MainActor). Views stay MainActor.
- Every symbol is prefixed `TaoUI`; nothing clashes with `FlowLayout`, `TaoReactionEmoji`, `TaoIOSStyle`, `TaoIOSFlowLayout` and friends. `TaoIOSStyle.avatarGradient` is deleted once `TaoUIAvatar` replaces it; the flow layouts and reaction-emoji lists stay in their targets.
- User-visible strings use `String(localized:comment:)`; the keys go into both targets' catalogs.
- Unit tests (added to `TaoSTests`): `rowTimestamp` / `daySeparator` for today, yesterday, weekday, same-year and older in `en_US` and `ru_RU`; `daySections` with clock skew; `positions` at the gap boundary (300 s) and with `breaksGroupAfter`; `TaoUIInitials`; the palette index for a fixed seed equals today's iOS index; `TaoUIMetrics.bubbleMaxWidth`. Per-target pure helpers of the macOS target (keyboard rows for 6 dice / 3 text / mixed / 7 text, `jumboCount`, the chat-status truth table, the large-text preview cut at whitespace) are tested in `TaoSTests` too; `TaoKeyFingerprint` (TaoCore) against a fixed vector.

### 10.1 Colour
```swift
enum TaoUIColor {
    static var accentFill: Color { get }            // L #365A46  D #476F58  ICL #294A37  ICD #365A46
    static var accentText: Color { get }            // L #365A46  D #A4C7AA  ICL #294A37  ICD #B8D8BD
    static var outgoingBubble: Color { get }        // = accentFill
    static var outgoingText: Color { get }          // white
    static var outgoingSecondary: Color { get }     // white 85% / 92% / IC 100%
    static var incomingBubble: Color { get }        // #FFFEF9 / #242923
    static var incomingStroke: Color { get }        // black 8% / white 8% ; IC 30% / 35%
    static var incomingText: Color { get }          // #272D29 / #EFF3EA
    static var incomingSecondary: Color { get }     // #6E756A / #ADB8AA ; IC #4B5147 / #CFD9CB
    static var chatBackground: Color { get }        // #F6F4EC / #121713
    static var bannerBackground: Color { get }
    static var bannerStroke: Color { get }
    static var unreadBandFill: Color { get }
    static var unreadBandHairline: Color { get }
    static var highlightFlash: Color { get }
    static var kindBadgeFill: Color { get }         // #EFEBE4 / #34322E
    static var kindBadgeText: Color { get }         // #57534B / #CFCAC0
    static var draftLabel: Color { get }            // #B3261E / #FF6B61
    static var reactionChipFill: Color { get }
    static var reactionChipMineFill: Color { get }
    static var reactionChipMineStroke: Color { get }
    static func codeBackground(outgoing: Bool) -> Color
    static let online = Color.green, connecting = Color.orange, offline = Color.red, recording = Color.red
    static let mediaOverlay = Color.black.opacity(0.55)
    static let qrCard = Color.white
    static let mediaViewerBackground = Color.black
}
extension Color {
    /// Dynamic colour from 0xRRGGBBAA values; IC variants fall back to the normal ones when nil.
    init(taoLight: UInt32, dark: UInt32, contrastLight: UInt32? = nil, contrastDark: UInt32? = nil)
    // macOS: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) … }
    // iOS:   UIColor { traits in switch (traits.userInterfaceStyle, traits.accessibilityContrast) … }
}
```

### 10.2 Avatar palette, initials, avatar view
```swift
enum TaoUIAvatarPalette {
    static let gradients: [[Color]]      // exactly: [blue,teal] [indigo,pink] [green,mint] [orange,red] [purple,cyan] [brown,orange] (system colours)
    nonisolated static func index(for seed: String) -> Int
        // Int(seed.unicodeScalars.reduce(UInt32(0)) { $0 &* 31 &+ $1.value } % 6) — identical to TaoIOSStyle.avatarGradient
    static func gradient(for seed: String) -> LinearGradient   // .topLeading → .bottomTrailing
}
enum TaoUIInitials {
    nonisolated static func make(displayName: String, fallback: String) -> String
        // first letters of the first two whitespace-separated words, uppercased; else the first 2 characters of `fallback` (callers pass shortAccount(accountID)), uppercased
}
enum TaoUIAvatarShape: Sendable { case circle, squircle }         // bots → .squircle (corner radius 0.28 × size, continuous)
struct TaoUIAvatar: View {
    init(image: Image?, name: String, seed: String, size: CGFloat,
         shape: TaoUIAvatarShape = .circle, isOnline: Bool = false, accessibilityHidden: Bool = false)
    // photo clipped to shape | gradient + initials (.system(size: max(9, size*0.38), weight: .semibold, design: .rounded), white)
    // 0.5 pt primary@8% stroke; online dot max(7, size*0.34) (kept M-LIST-05 formula) with a 2 pt background ring, bottom-trailing (on the arc for squircles)
    // a11y "<name> avatar" unless accessibilityHidden; .accessibilityIgnoresInvertColors()
}
```

### 10.3 Bubble shape, bubble modifier and ensō shape
```swift
enum TaoUIBubbleTail: Sendable { case none, leading, trailing }
struct TaoUIBubbleShape: InsettableShape {
    init(tail: TaoUIBubbleTail, radius: CGFloat = TaoUIMetrics.bubbleRadius, tailSize: CGSize = TaoUIMetrics.bubbleTail)
    func path(in rect: CGRect) -> Path     // continuous rounded rect + optional cubic tail curl (control points 40% / 90%), closes 8 pt inside the corner
    func inset(by amount: CGFloat) -> TaoUIBubbleShape
}
extension View {
    /// Fill, stroke (incoming), clip, `.contentShape(shape)` and RTL flip on both platforms.
    /// Inside `#if os(iOS)` only (both kinds are unavailable on macOS): `.contentShape(.contextMenuPreview, shape)` and `.contentShape(.hoverEffect, shape)`.
    func taoBubble(isOutgoing: Bool, tail: TaoUIBubbleTail, isMediaOnly: Bool = false, highlighted: Bool = false) -> some View
}
struct TaoUIEnsoShape: Shape {           // brand mark drawn in code (§2.9): an open circle with a 25° gap at the upper right
    func path(in rect: CGRect) -> Path    // stroked by callers with StrokeStyle(lineWidth: size × 0.09, lineCap: .round) (+ the 0.05 taper pass)
}
```

### 10.4 Grouping, day sections (G-03)
```swift
struct TaoUITimelineEntry: Sendable, Equatable {
    let id: UUID
    let isOutgoing: Bool
    let timestamp: Date
    let breaksGroupAfter: Bool        // true when the item shows reaction chips, a bot keyboard or a thread link below its bubble
}
struct TaoUIGroupPosition: Sendable, Equatable { let isFirst: Bool; let isLast: Bool; var hasTail: Bool { isLast } }
struct TaoUIDaySection: Sendable, Equatable, Identifiable { var id: Date { day }; let day: Date /* startOfDay */; let range: Range<Int> }
enum TaoUIGrouping {
    nonisolated static let maxGap: TimeInterval = 300
    nonisolated static func daySections(_ entries: [TaoUITimelineEntry], calendar: Calendar = .current) -> [TaoUIDaySection]
        // walks the causal array; opens a new section only when startOfDay strictly increases (clock skew never re-sorts)
    nonisolated static func positions(_ entries: [TaoUITimelineEntry], breakBefore: Set<UUID> = [], calendar: Calendar = .current) -> [UUID: TaoUIGroupPosition]
        // same direction ∧ same day ∧ |Δt| ≤ maxGap ∧ !previous.breaksGroupAfter ∧ id ∉ breakBefore (unread band anchor, section starts)
}
```

### 10.5 Dates & durations (G-02, G-03)
```swift
enum TaoUIDate {
    nonisolated static func rowTimestamp(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String
        // today → "14:05" (.dateTime.hour().minute()); yesterday → "Yesterday"; 2–6 days → "Mon" (abbreviated weekday);
        // same year → "12 Mar" (.day().month(.abbreviated)); older → "12.03.24" (.day(.twoDigits).month(.twoDigits).year(.twoDigits)), all locale-ordered
    nonisolated static func daySeparator(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String
        // "Today" / "Yesterday" / "Monday" (2–6 days, wide weekday) / "3 March" (same year) / "3 March 2024"
    nonisolated static func bubbleTime(_ date: Date, locale: Locale = .current) -> String      // "14:05"
    nonisolated static func fullTimestamp(_ date: Date, locale: Locale = .current) -> String   // "Monday, 12 March 2026 at 14:05" (tooltips, a11y)
    nonisolated static func duration(_ seconds: TimeInterval) -> String                        // "0:07", "12:40", "1:02:03"
}
```

### 10.6 Metrics
```swift
enum TaoUIMetrics {
    static let space: [CGFloat] = [2, 4, 6, 8, 10, 12, 16, 20, 24, 32]
    static let bubbleRadius: CGFloat        // 18 iOS / 16 macOS
    static let bubbleTail: CGSize           // 7×10 iOS / 6×9 macOS
    static let bubblePadding: EdgeInsets    // 12h/7v iOS; 10h/6v macOS
    static let groupSpacing: CGFloat = 2, betweenGroups: CGFloat = 10
    nonisolated static func bubbleMaxWidth(container: CGFloat, accessibilitySize: Bool) -> CGFloat  // iOS min(w×0.78, 520) (AX: w×0.90); macOS min(w×0.70, 560)
    static let minHitTarget: CGFloat        // 44 iOS / 28 macOS
    static let rowAvatar, headerAvatar, infoAvatar, directoryAvatar: CGFloat   // §2.2
    static let pinnedBarHeight, bannerCollapsedHeight, jumpButton, keyboardButtonHeight, reactionChipHeight: CGFloat
    static let dayCapsuleHeight: CGFloat    // 28 iOS / 24 macOS (unread-band open offset, §4.7.6)
    static let topStackMaxBars = 2
    static let bannerMaxViewportFraction: CGFloat = 0.30
}
```

### 10.7 Materials & glass (surface tokens with availability fallbacks built in)
```swift
extension View {
    /// Floating control surface. 26: .glassEffect(tint.map { .regular.tint($0) } ?? .regular, in: shape) (+ .interactive() when asked).
    /// iOS 18: background(reduceTransparency ? secondarySystemBackground : .regularMaterial, in: shape) + 0.5 pt primary@8% stroke + optional shadow.
    func taoGlass<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil, shadow: Bool = true) -> some View
    func taoProminentButtonStyle() -> some View      // 26 .buttonStyle(.glassProminent) / 18 .borderedProminent — both .tint(TaoUIColor.accentFill)
    func taoGlassButtonStyle() -> some View          // 26 .buttonStyle(.glass) / 18 .bordered + .buttonBorderShape(.capsule)
    func taoBottomBar<C: View>(@ViewBuilder _ content: () -> C) -> some View   // 26 safeAreaBar(edge: .bottom) / 18 safeAreaInset(edge: .bottom) + .bar + top hairline
    func taoTopBar<C: View>(@ViewBuilder _ content: () -> C) -> some View      // 26 safeAreaBar(edge: .top) / 18 safeAreaInset(edge: .top)
    func taoSoftScrollEdge(_ edges: Edge.Set) -> some View                     // 26 scrollEdgeEffectStyle(.soft, for:) / 18 no-op
    func taoGlassID<ID: Hashable & Sendable>(_ id: ID, in ns: Namespace.ID) -> some View   // 26 glassEffectID / 18 no-op
}
struct TaoUIGlassGroup<Content: View>: View { init(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) }  // 26 GlassEffectContainer / 18 plain
```
Every helper checks `if #available(iOS 26, macOS 26, *)` internally, which is always true on the macOS target (26.1). `sharedBackgroundVisibility` is **not** wrapped here: it is a `ToolbarContent` modifier and is applied directly to the Mac header's avatar `ToolbarItem` (§2.6).

### 10.8 Per-target components (not in the shared file)

These are written once per target — `Tao…` in the macOS target, `TaoIOS…` in the iOS target (notation `Tao[IOS]X`) — because the brief limits the shared file to the list above and because several of them bind to a model type. Each takes plain values; the behaviour is specified where it is used.

| Component | macOS / iOS names | Specified in |
|---|---|---|
| Unread badge (accentFill capsule, "99+", a11y "<n> unread") | `TaoUnreadBadge` / `TaoIOSUnreadBadge` | §4.3 |
| Kind badge ("Bot" capsule) | `TaoKindBadge` / `TaoIOSKindBadge` | §2.1, §4.3 |
| Typing indicator (`TimelineView(.periodic(from: .now, by: 0.4))`, static with Reduce Motion, a11y "typing") | `TaoTypingIndicator` / `TaoIOSTypingIndicator` | §2.8, §4.8.9 |
| Connection dot | `TaoConnectionDot` / `TaoIOSConnectionDot` | §4.21 |
| Day capsule, unread band | `TaoDayCapsule`, `TaoUnreadBand` / `TaoIOSDayCapsule`, `TaoIOSUnreadBand` | §4.7.6 |
| Jump-to-latest button (replaces `TaoJumpToLatestButton` / the iOS jump button) | `TaoJumpButton` / `TaoIOSJumpButton` | §4.7.6 |
| Reaction chip | `TaoReactionChip` / `TaoIOSReactionChip` (laid out by the kept `FlowLayout` / `TaoIOSFlowLayout`) | §4.13 |
| Bot keyboard: row calculator, equal-width layout, button style | `TaoKeyboardRows`, `TaoInlineKeyboardLayout`, `TaoBotButtonStyle` / `TaoIOS…` | §4.8.8 |
| Bubble footer layout | `TaoBubbleFooterLayout` / `TaoIOSBubbleFooterLayout` | §4.8.4 |
| Delivery state + glyph ("Sending..." / "Sent" / "Read") | `TaoDeliveryState`, `TaoDeliveryGlyph` / `TaoIOS…` | §4.8.4 |
| Waveform bars (SHA-256 of the first 64 KB → 30 values 0.25…1.0) + view | `TaoWaveform`, `TaoWaveformView` / `TaoIOS…` | §4.9 |
| Jumbo-emoji count (1…3 emoji grapheme clusters only) | `TaoEmoji` / `TaoIOSEmoji` | §4.9 |
| Chat status resolver `resolve(isOnline:isSyncing:reconnectIn:isTyping:isBot:isBotOnline:)` + `text`, `isAccent` | `TaoChatStatus` / `TaoIOSChatStatus` | §4.7.2, §4.21 |
| Toast view | `TaoToast` / `TaoIOSToast` | §4.21 |
| Ensō view (strokes `TaoUIEnsoShape`) | `TaoEnsoMark` / `TaoIOSEnsoMark` | §2.9 |
| Reaction menu style constant (§4.13 check) | `TaoReactionMenuStyle` / `TaoIOSReactionMenuStyle` | §4.13 |
| Scroll metrics | `TaoScrollMetrics` / `TaoIOSScrollMetrics` | §4.7.6 |
| Model-owned types: feedback, activity log, sync phase, playback controller, composer states, reaction summary | `TaoFeedback`, `TaoActivityLog`, `TaoSyncPhase`, `TaoAudioPlaybackController`, … / `TaoIOS…` | §7.2 |
| Share anchor, host-window reader (macOS only) | `TaoSharingAnchor`, `TaoHostWindowReader` | §4.14.2, §5.1.3 |
| Large-text fallback (macOS only, kept) | `TaoLargeMessageTextLimits` (+ whitespace cut), `LargePlainTextView` | §4.9 |
| Key fingerprint formatting | `TaoKeyFingerprint` in `TaoCore.swift` (shared core, not UI) | §7.0 item 8 |

---

## 11. Demo data set & screenshot proof

### 11.1 Rules
DEBUG only, behind `-TaoSDemoMode YES`, with **zero** network, Keychain, UserDefaults or JSON writes (hooks in §7.4). The seed lives in the model files (fileprivate inits and private state). `messagesByContact` is assigned **once**. iOS calls `observeSortSequences(in:)` after seeding. Every message has a `clientMessageID`, a `transportMessageID` and a strictly increasing `sortSequence`. Timestamps are relative to launch: now, −2 min, −15 min, yesterday 18:40, 3 days ago, 2 weeks ago. Avatars are **generated at seed time** by rendering an emoji onto a pastel circle (`UIGraphicsImageRenderer` / `NSImage(size:flipped:)`), so no bundled photos are needed. Images are generated 1200 × 900 JPEG drawings (≤ 4 MB). Voice notes are an in-memory 16-bit mono PCM WAV (`audio/wav`, 1.2 s tone) with `duration` set. Markdown images use `data:image/png;base64,…` only. The macOS account uses deterministic keys (`TaoAccount.importRaw` with fixed raw keys) so the account id and fingerprint are stable across runs.

### 11.2 Cast

| Contact | Kind | Avatar | Presence | Notes |
|---|---|---|---|---|
| **Anna** (me) | — | generated 🌸 | — | display name "Anna"; device label "Anna's MacBook Pro" / "Anna's iPhone"; share bundle `taos://contact-bundle/DEMO` issued by and containing the demo account |
| Mom | person | generated 👩 | — | chat-pinned first (so it shows second); 2 unread with a first-unread anchor (band); 1 message pin |
| Dad | person | none → initials gradient | — | 3 unread with anchor |
| Masha | person | generated 👧 | — | marked unread manually (badge 1, no band) |
| Grandma Lena | person | generated 👵 | — | draft "Happy birthday, Grandma! 🎂" |
| Uncle Pete | person | none | — | **no messages** → "Say hello 👋" |
| Weather | bot | none (squircle initials) | online | chat-pinned last (most recent pin → shows at the top); banner; **3 pins** (bar cycling); 2 unread |
| Assistant | bot | generated 🤖 | online | streaming (typing in list and header) |
| Family Calendar | bot | generated 📅 | — | active keyboard + a used keyboard |
| Riddles | bot | generated 🎲 | — | dice keyboard ⚀…⚅ (one row of 6) |
| Translator | bot | none | — | **no messages** → "Bot · tap to start" |

### 11.3 Conversations (family scenario)

- **Mom** (proves bubbles, grouping, tails, day capsules, band, reactions, thread, media, voice, file, ticks, pending, edited, jumbo):
  - *2 weeks ago:* ← "Did you get the tickets for Saturday?" (pinned), → "Yes! 🎟️", → `Tickets.pdf` (file, 1.2 MB).
  - *3 days ago:* ← image "Masha's drawing" (edge-to-edge, footer overlay) with reactions `["❤️": [me, mom]]`; → "It's beautiful 😍" (✓✓ Read).
  - *Yesterday 18:40:* ← **thread root** "Dinner on Sunday? 🍲" with 3 replies (← "Yes! What should I bring?", → "Bring the pie 🥧", ← voice 0:04 with transcript "And the kids' drawings"); → "🎉🎉" (jumbo); → "See you at 7 — the tickets are in my bag" with `isEdited = true`.
  - *Today:* **Unread Messages band**, then ← "Are you coming at 7?" + ← "Dad says hi 👋" (a group of 2, tail on the last); → voice note 0:07 with transcript "On my way, ten minutes" (✓ Sent); → `Beach.mov` (video, 14 MB); → "On my way" (**pending**, clock).
- **Weather:**
  - banner `**Berlin** 21°C ☀️ · rain after 18:00\n:::[Refresh=>/weather] [Tomorrow=>/weather tomorrow]`;
  - markdown forecast with a heading, a bullet list and an inline `![map](data:…)`;
  - 3 pins (pinnedAt −3 d / −1 d / −1 h);
  - an older message with a **used** keyboard (`areButtonsDisabled = true`) followed by my reply "Tomorrow";
  - 2 unread.
- **Assistant:** → "Can you summarise the school newsletter?"; ← a markdown reply with a fenced code block and a 3-column table; ← a long plain-text message ("Here is the full log…"): **30 KB on macOS** → the kept large-text preview; **2 KB on iOS** (iOS has no fallback, so the iOS seed stays small); the newest message is **streaming** with partial text ("The newsletter covers three things: …" + typing glyph). Scenario `bots`: the newest message is an empty streaming message → typing bubble.
- **Family Calendar:** ← "Dentist tomorrow at 10:00 — confirm?\n:::[👍 Yes|Yes please=>yes] [No] [Remind me=>later]" (**active**); an older ← "Pick up Masha at 17:00?" with a used keyboard + → "Yes please".
- **Riddles:** ← "Roll the dice! 🎲\n:::[⚀] [⚁] [⚂] [⚃] [⚄] [⚅]" → one row of six.
- **Dad:** → "Running late" (✓ Sent, not delivered), then band, then 3 × ← (group) ending with "Can someone pick up Masha at 5?".
- **Masha:** ← image-only message (no caption); ← voice note **without** transcript ("Voice message" placeholder); manual unread.
- **Grandma Lena:** ← "How are my darlings? ❤️" (3 days ago); → "All good! Photos soon" (✓✓); the draft is set via `setDraftText`.
- **Search scenario:** query "gra" → the filtered rows: Grandma Lena (name match); Return opens her chat.
- **Offline scenario:** `isClientOnline = false`; Mac `clientReconnectDelaySeconds = 8`, `clientReconnectAttempt = 3`; a toast from `-TaoSDemoError "Pin failed: The network connection was lost."`.
- **Empty scenario:** account, no contacts (Mac: No Chat Selected with Add Contact / Share My Contact… / Edit Profile…). **Onboarding scenario (iOS):** `account = nil` → Welcome.

### 11.4 Screenshot matrix (each shot in **light and dark**; `-AppleInterfaceStyle Dark` / `xcrun simctl ui booted appearance dark`; iOS status bar overridden to 9:41 / full battery)

**iPhone** (iPhone 17 Pro simulator, iOS 26; shots marked † repeated on an iOS 18.x simulator to prove the non-glass fallbacks):

| # | File | Route / flags | Proves |
|---|---|---|---|
| 1 | `ios-01-welcome` | scenario onboarding | ensō, serif headline, page dots, primary button |
| 2 | `ios-02-profile` | onboarding → page ③ | G-14 profile page |
| 3 | `ios-03-people` | onboarding → page ④ | bundle step with Paste / Download |
| 4 | `ios-04-chats` † | `chats` | tab bar with badge, lamp, order (pinned → activity → no-message), times, Draft:, typing, ticks, badges, squircle bots, Say hello / Bot · tap to start |
| 5 | `ios-05-search` | `search:gra` | filtered chat rows (contacts and chats; no message search) |
| 6 | `ios-06-chat-mom` † | `chat:Mom` | header (no status for a person), pinned bar, day capsules, band, grouping/tails, reactions, thread link, image, voice, file, video, Sent/Read/pending, edited, jumbo, composer |
| 7 | `ios-07-chat-weather` | `chat:Weather` | pinned 1 of 3 + banner expanded, markdown + inline data image, used keyboard, "Bot · online" |
| 8 | `ios-08-chat-calendar` | `chat:Family Calendar` | active keyboard grid (3 per row) |
| 9 | `ios-09-chat-riddles` | `chat:Riddles` | dice keyboard, one row of 6 |
| 10 | `ios-10-chat-assistant` | `chat:Assistant` | "typing…" header, streaming footer, code block, table |
| 11 | `ios-11-thread` † | `thread:Mom` | thread sheet, divider, voice reply, thread composer |
| 12 | `ios-12-info-person` | `info:Mom` | Contact Info, fingerprint, pinned list, media grid, no E2E claim |
| 13 | `ios-13-info-bot` | `info:Weather` | squircle, Bot · online (iOS bot presence, G-12), About Bots |
| 14 | `ios-14-editing` | `chat:Mom` + `-TaoSDemoComposer editing` | edit accessory with the original text, ✓ |
| 15 | `ios-15-staged` | `chat:Mom` + `staged` | staged photo + "Add a caption…" + Send |
| 16 | `ios-16-recording` | `chat:Mom` + `recording` | hold bar with timer + slide to cancel |
| 17 | `ios-17-toggled` | `chat:Mom` + `toggled` | accessibility-toggle recording bar: Cancel · timer · Send |
| 18 | `ios-18-context-menu` † | UI test long-press on the Mom image bubble | system menu with the palette row (all 8 emoji tappable — the §4.13 acceptance check on iOS 18 and 26), Share… / Save to Photos / Copy Image |
| 19 | `ios-19-select-text` | UI test long-press → Select Text | the selectable Select Text sheet with Copy |
| 20 | `ios-20-contacts` | `contacts` | directory (actions, Bots, People) |
| 21 | `ios-21-settings` | `settings` | Settings tab sections (Audio, Notifications, Account, Advanced) |
| 22 | `ios-22-myqr` | `myqr` | Baukode card, Share Link / Share Baukode / Copy Link |
| 23 | `ios-23-addcontact` | `addcontact` | Add Contact sheet |
| 24 | `ios-24-walkie` | `walkie:Mom` | walkie screen, Talk entry proven by #6 |
| 25 | `ios-25-viewer` | `viewer:Mom` | media viewer chrome |
| 26 | `ios-26-offline` | scenario offline, `chats` | red lamp, "Offline" title, toast below the search field |
| 27 | `ios-27-empty` | scenario empty | No Chats Yet |
| 28 | `ios-28-ax5` | `chat:Mom` + AX5 Dynamic Type | wrapped header, 90 % bubbles, stacked keyboard |
| 29 | `ios-29-activity` | `settings` → Connection & Activity | lamp mapping + Activity log |

**iPad** (iPad Pro 13", iOS 26, landscape):

| # | File | Route / flags | Proves |
|---|---|---|---|
| 1 | `ipad-01-split` | `chat:Mom` | sidebar + detail, me-bar, iPad selection tint |
| 2 | `ipad-02-thread-inspector` | `thread:Mom` + inspector thread | inspector column |
| 3 | `ipad-03-info-inspector` | `info:Weather` | Contact Info inspector |
| 4 | `ipad-04-newchat` | `newchat` | ✎ popover directory |
| 5 | `ipad-05-settings` | `settings` | Settings sheet `.form` |
| 6 | `ipad-06-hover` | UI test pointer hover on a bubble, then React | hover bar + quick-reaction popover |
| 7 | `ipad-07-nochat` | no selection | No Chat Selected |

**macOS** (macOS 26, window 1280 × 800):

| # | File | Route / flags | Proves |
|---|---|---|---|
| 1 | `mac-01-main` | `chat:Mom` | sidebar (40-pt rows, me-bar "● Online"), header title + subtitle, bubbles, composer with mic inside |
| 2 | `mac-02-thread` | `thread:Mom` + inspector | thread inspector, ⧉ / ✕ |
| 3 | `mac-03-info` | `info:Mom` | Contact Info inspector |
| 4 | `mac-04-nochat` | no selection | No Chat Selected with ensō |
| 5 | `mac-05-weather` | `chat:Weather` | pinned bar + banner + keyboard grid |
| 6 | `mac-06-hover-react` | UI test hover + click React | hover actions on the bubble + quick-reaction popover |
| 7 | `mac-07-context-menu` | UI test right-click on the image | merged menu incl. palette (all 8 emoji — the §4.13 acceptance check on macOS), Quick Look, Save…, Share… |
| 8 | `mac-08-settings-general` / `-audio` / `-account` / `-advanced` | Settings tabs | regrouped Settings, Connection & Activity log, transfer section with Export Account Code |
| 9 | `mac-09-quicklook` | open the image in Quick Look | native viewer |
| 10 | `mac-10-empty` | scenario empty | No Chat Selected with Add Contact / Share My Contact… / Edit Profile… |
| 11 | `mac-11-offline` | scenario offline | footer "● Reconnecting in 8s", header "Reconnecting in 8s", toast |
| 12 | `mac-12-detached` | Open Thread in New Window | Thread window title "Thread — Mom" |
| 13 | `mac-13-drop` | UI test drag 3 files | drop highlight + "Send 3 items to Mom?" sheet |
| 14 | `mac-14-search` | `search:gra` | filtered sidebar rows |
| 15 | `mac-15-chat-menu` | open the Chat menu | existing shortcuts discoverable (⌘J ⌘K ⌘L ⌘; ⌘R) + Mark as Unread, Pin Chat, Contact Info, Remove Contact… |
| 16 | `mac-16-recording` | `chat:Mom` + `-TaoSDemoComposer recording` | hold recording bar with timer and "Release to send · drag away to cancel" |

**Verification alongside screenshots:**
- `defaults read <bundle id>` before and after a demo run: no `TaoIOSClient*` key may change.
- The macOS `client-state.json` modification time is unchanged.
- The Keychain item `team.oranges.taos.identity/primary` is untouched.
- During development, `assert(!isDemoMode)` sits in `signedRequest` and in the Keychain save path.
