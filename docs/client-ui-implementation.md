# Client UI Implementation Notes

How the redesigned native clients are put together: file layout, the shared design system, the
rules model changes follow, the DEBUG demo mode that drives screenshots, and how the whole thing is
tested. The design itself is in [client-ui.md](client-ui.md); the sync contract with the broker is
in [client.md](client.md).

## Layout

Before the redesign each client was one file (`ContentView.swift`, 8 340 lines; `TaoIOSContentView.swift`,
7 205 lines) holding views, model, data types, wire payloads and snapshots together. They are now split
by screen, with the model in a file of its own.

### Shared (compiled into both apps)

| File | Responsibility |
| --- | --- |
| `TaoS/TaoCore.swift` | protocol, crypto, payloads, causal ordering, parsing of scanned codes, Keychain wrapper, `TaoKeyFingerprint` |
| `TaoS/TaoServerClient.swift` | HTTP client |
| `TaoS/TaoUI.swift` | the design system: colour tokens, avatars, bubble and ensō shapes, grouping, date formatting, metrics, material/glass helpers |

The macOS target compiles `Client/TaoS/TaoS/` through a `PBXFileSystemSynchronizedRootGroup`: a
`.swift` file dropped there is compiled automatically, **and only into macOS**. Never put UIKit code
there — `TaoUI.swift` guards its AppKit/UIKit use with `#if os(macOS)` / `#if os(iOS)`.

The iOS target lists its sources explicitly. **Every new iOS file, and every shared file, needs four
entries in `TaoS.xcodeproj/project.pbxproj`** — `PBXFileReference`, `PBXBuildFile`, the `TaoSiOS`
group, and the `TaoSiOS` Sources build phase — or it silently is not compiled. `TaoUI.swift` is
referenced from the iOS target as `../TaoS/TaoUI.swift`, exactly like `TaoCore.swift`.

### macOS (`Client/TaoS/TaoS/`)

| File | Responsibility |
| --- | --- |
| `TaoSApp.swift` | scenes (main window, Thread window, Settings), app delegate, notification delegate, commands |
| `ContentView.swift` | the main window: split view, inspector host, root sheets, toast host |
| `TaoClientModel.swift` | `TaoClientModel`, data types, wire payloads, snapshots, recorder, transcriber, launch environment, demo seed, probe CLI |
| `TaoClientState.swift` | model-owned value/observable types: sync phase, feedback, activity log, audio playback controller, composer state |
| `TaoPresentationLogic.swift` | pure, `nonisolated`, unit-tested helpers (keyboard rows, chat status, waveform, scroll metrics, recording gate, ordering) |
| `TaoSidebar.swift` · `TaoContactsDirectory.swift` | chat list, me-bar, New Chat directory |
| `TaoChatView.swift` · `TaoContactInfo.swift` | chat detail chrome, pinned bar, bot banner, contact info |
| `TaoTimeline.swift` · `TaoBubble.swift` · `TaoMessageText.swift` · `TaoMessageMedia.swift` | timeline, bubble anatomy, text/markdown, media, files, voice |
| `TaoComposer.swift` · `TaoThreadView.swift` | composer (chat and thread modes), thread panel and detached window |
| `TaoSheets.swift` · `TaoSettingsView.swift` · `TaoCommands.swift` · `TaoKeyboard.swift` · `TaoComponents.swift` | sheets, Settings scene, menu commands, key monitor, leaf views |
| `TaoDemoDirector.swift` | `#if DEBUG` view-side demo routes |

### iOS / iPadOS (`Client/TaoS/TaoSiOS/`)

| File | Responsibility |
| --- | --- |
| `TaoSiOSApp.swift` · `TaoIOSContentView.swift` | app entry, delegates, root screen switch, presenters, toast host |
| `TaoIOSPhoneRoot.swift` · `TaoIOSPadRoot.swift` | iPhone tab bar; iPad split root with me-bar |
| `TaoIOSModel.swift` | `TaoIOSModel`, data types, payloads, snapshots, launch environment, demo seed, self-test runner |
| `TaoIOSState.swift` | sync phase, feedback, activity log, playback controller, composer state, navigation types |
| `TaoIOSPresentationLogic.swift` | twin of `TaoPresentationLogic.swift` |
| `TaoIOSChatsList.swift` · `TaoIOSContactsDirectory.swift` | chats list, Quick Actions contacts directory, New Chat |
| `TaoIOSChatView.swift` · `TaoIOSContactInfo.swift` | chat screen, header, inspector, contact info |
| `TaoIOSTimeline.swift` · `TaoIOSBubble.swift` · `TaoIOSMessageText.swift` · `TaoIOSMessageMedia.swift` · `TaoIOSMediaViewer.swift` | timeline, bubbles, text, media, full-screen viewer |
| `TaoIOSComposer.swift` · `TaoIOSThreadView.swift` · `TaoIOSWalkieTalkie.swift` | composer, threads, push-to-talk |
| `TaoIOSOnboarding.swift` · `TaoIOSSettings.swift` · `TaoIOSSheets.swift` · `TaoIOSQRScanner.swift` · `TaoIOSComponents.swift` | onboarding, settings, sheets, scanner, leaf views |
| `TaoIOSDemoDirector.swift` | `#if DEBUG` view-side demo routes |

### Twins

`TaoPresentationLogic.swift` and `TaoIOSPresentationLogic.swift` hold the same pure logic twice,
once per target prefix, because the two models use different types (`TaoChatMessage` vs
`TaoIOSChatMessage`). They must stay logically identical — change one, mirror the other in the same
commit. Everything platform-neutral enough to share outright belongs in `TaoUI.swift` instead.

## The design system (`TaoUI.swift`)

- `TaoUIColor` — every colour token (accent fill vs accent text, conversation surfaces, bubbles,
  badges, bands). Tokens are dynamic colours built with `Color(taoLight:dark:contrastLight:contrastDark:)`,
  so light, dark and Increase Contrast all resolve from one declaration. Every custom text token
  measures at least 4.5:1 against its ground.
- `TaoUIAvatarPalette`, `TaoUIInitials`, `TaoUIAvatarShape`, `TaoUIAvatar` — the avatar. The palette
  hash is the original iOS one, so existing contacts keep their colours; bots get a rounded square,
  people a circle, and bots may carry a presence dot.
- `TaoUIBubbleShape`, `TaoUIBubbleTail`, `View.taoBubble(…)` — the bubble with its optional tail.
- `TaoUIGrouping`, `TaoUITimelineEntry`, `TaoUIGroupPosition`, `TaoUIDaySection` — message grouping
  and day sections, as pure functions over value types.
- `TaoUIDate` — row timestamps (`14:05` / `Yesterday` / `Mon` / `12 Mar`), day-capsule titles, full
  timestamps for tooltips, and voice durations.
- `TaoUIMetrics` — sizes and spacing, per platform.
- Material and glass helpers (`taoGlass`, `taoTopBar`, `taoBottomBar`, `taoGlassButtonStyle`, …).
  Liquid Glass is used on the control layer only, never on bubbles or banners, and every helper
  carries an iOS 18 fallback so the deployment target stays 18.0. `TaoUIRuntime.forceLegacyChrome`
  (DEBUG, `-TaoSDemoLegacyChrome YES`) forces those fallback branches so they can be screenshotted
  on an iOS 26 simulator.

Pure helpers are `nonisolated` so the test target (which has no default main-actor isolation) can
call them.

## Model additions

The redesign added local state only; no protocol, wire payload or request shape changed. The exact
API per platform is in [client-ui.md](client-ui.md) §7, keyed by gap id. In summary:

| Area | What the model gained |
| --- | --- |
| Chat list | last message and activity per chat, ordering, pinned chats, mark-as-unread, typing (derived from streaming), total unread |
| Chat | unread anchors and separators, thread-reply notices (the timeline banner state), reaction summaries with reactor names, shared media/files/voice, key fingerprint, header status |
| Composer | per-contact composer and thread-composer state (draft, edit, staged attachment), `submitEdit(messageID:text:)`, a pure recording gate |
| Media | temp-file materialisation for Quick Look and sharing, one audio playback controller, voice duration |
| Feedback | sync phase, `report(…)` for user-initiated failures, a 100-entry activity log fed by every `status` write |
| Navigation | macOS: an explicit "no chat selected" state; iOS: model-owned Chats/Saved/Apps/Settings tab, selected chat, paths, inspector and navigation requests (also what notification taps and demo routes use) |
| iOS parity | contact kind (`person` / `bot`), bot presence, profile name and avatar editing |

Four rules that keep this safe, and that any further change must follow:

1. **Every new persisted field is `Optional` or decoded with `decodeIfPresent`.** The snapshots use
   synthesized `Codable`; one missing non-optional key throws `keyNotFound` and the whole startup
   snapshot is discarded — on iOS that means a new device id and an empty roster.
   `TaoSnapshotCompatibilityTests` and the iOS self-test decode pre-redesign fixtures to prove it.
2. **Every new `@Published` value is assigned only when it actually changes.** Unconditional
   assignment republishes the model while the user types, which is what used to drop the iOS
   keyboard.
3. **Fast-changing state lives on its own `ObservableObject`** (playback progress, activity log), so
   it never re-renders a chat.
4. **Drafts are persisted on a debounce** (at most every couple of seconds, plus on chat switch and
   on resign-active/background), never per keystroke.

### Thread-reply notices (the timeline banner)

`threadReplyNoticesByContact: [String: [String: TaoThreadReplyNotice]]` (contact id → the root's
`threadIdentifier` → `count` + `latestReplyID`) backs the "New Replies in a Thread" banner and the
accent dot on the thread link (client-ui.md §4.7.6, §4.8.10, §4.11). Its invariants:

- Written only by `appendMessage` — a live, non-outgoing reply whose root is in the local history,
  while that thread is not being viewed in an active app (the G-09 `isAppActive` rule). History
  replay (`appendOrRetimestampHistoryMessage`) never creates one.
- Cleared per thread by `openThread(for:)` / `openDetachedThread(for:)`, per chat by
  `markChatRead`, wholly by `clearLocalHistory`, and carried through the remove-contact
  undo of `purgeContactLocally` like the unread anchors.
- Consumed by `jumpToThreadNotice(contactID:)`: the freshest notice (by the latest reply's
  timestamp) is removed, its thread opens, and `scrollTargetMessageID` targets the root — the
  timeline's `consumeScrollTarget` scrolls and flashes it.
- Persisted as the Optional `thread_reply_notices_by_contact` (rule 1) and sanitized on load: a
  notice whose contact or root no longer exists, or whose count is not positive, is dropped.
- Every write is equality-gated (rule 2) and the map is observed state, so the banner and the link
  badge repaint without touching `unreadCountsByContact` or the Dock badge.

iOS mirrors the same state and behaviour (`TaoIOSModel` / `TaoIOSTimeline`).

### Threads list (the header button)

`recentThreads(for:)` backs the header's Threads button and popover (client-ui.md §4.7.2). The
ranking is one shared function, `taoRecentThreads` in `TaoCore.swift`, run over the message-list
cache's causal order and memoised in `recentThreadsByContact`, which is dropped exactly when the
list cache is. It is not part of the list cache itself: the chat list builds that for every chat,
and only a chat whose header is on screen should pay for its threads. A pick calls
`jumpToThread(_:)`, which the reply banner's `jumpToThreadNotice` also ends in. On iPhone the
thread is a sheet, so `TaoIOSThreadsButton` opens it from the popover's `onDisappear`, never while
the popover is still being dismissed. `-TaoSDemoStage threads` holds the popover open for a shot.

## Demo mode

A `#if DEBUG` mode that fills the model with a sample family and its bots — five people, five bots,
threads, reactions, pins, a bot banner, inline buttons, a streaming reply, voice notes, photos, a
PDF and a video — with **no network, no Keychain access and no persistence**. It exists so the whole
UI can be seen and screenshotted without a server, and so UI work can be reviewed.

```
-TaoSDemoMode YES                  turn it on (DEBUG builds only)
-TaoSDemoScenario family|bots|empty|offline|onboarding
-TaoSDemoRoute <route>             open a screen directly (alias: -TaoSDemoScreen)
-TaoSDemoChat <name>               shorthand for `chat:<name>`
-TaoSDemoAppearance light|dark     force an appearance
-TaoSDemoComposer idle|typing|staged|editing|recording|toggled
-TaoSDemoStage <stage>             hover bar, drop target, send-items sheet, reaction popover, …
-TaoSDemoInspector info|thread     open the inspector in that mode
-TaoSDemoError "<message>"         raise a toast
-TaoSDemoNotification <name>       replay a notification tap through the delegate path
-TaoSDemoStress YES                stream deltas for a minute (scroll and keyboard stability)
-TaoSDemoOrientation landscape     iPad only
-TaoSDemoLegacyChrome YES          force the iOS 18 fallback branches of every glass helper
```

Routes: `chats`, `contacts`, `newchat`, `newgroup`, `addcontact`, `myqr`, `settings[:destination]`,
`search:<query>`, `chat:<name>`, `thread:<name>`, `info:<name>`, `viewer:<name>`, `walkie:<name>`,
`onboarding:<page>`, `window:thread` (macOS), `gallery[:section]` (the design-system page).

The family scenario also has a group (docs/group-chats.md §6.11, `TaoGroupDemo` in
`TaoGroupChats.swift`): **Family**, which Anna manages — Mom, Dad, Masha, the Assistant as its bot
and Aunt Olga, a guest who is not a contact (her keys sit in the shared pin store). `chat:Family`
with `-TaoSDemoComposer typing` is the timeline with a draft addressed to the bot (the "Assistant
will read this…" line); `info:Family` is Group Info (the Mac's inspector); `-TaoSDemoStage
memberCard` opens Aunt Olga's member card with the safety code's Baukode; `newgroup` is the admin's New
Group sheet, its people the cast's.

An unsupported route or flag prints `TaoS demo: route/flag '<x>' not supported yet` to stderr, so a
screenshot script fails loudly instead of capturing the wrong screen.

## Hermetic launches — why this matters

The macOS app uses the same bundle id as an installed copy, so it shares that app's sandbox
container and the single Keychain identity item. `xcodebuild test` launches the app as its test
host. Without a guard, a dev build or a test run would read and overwrite real data and open a real
session against the broker.

`TaoClientLaunchEnvironment` / `TaoIOSLaunchEnvironment` classify each launch:

- **test host** — `XCTestConfigurationFilePath` (or an explicit `-TaoSTestHost YES` / `TAOS_HERMETIC=1`
  for UI tests, which do not inherit it),
- **demo** — `-TaoSDemoMode YES` in a DEBUG build,
- **standard** — everything else, which behaves exactly as before.

Both hermetic modes decide before any snapshot or Keychain access and then: `loadSnapshot` and
`saveSnapshot` return immediately, `startClientSession` and inbox polling never start, every request
helper throws (with a `URLProtocol` backstop for view-level fetches such as Server Info and markdown
images), notification registration and permission prompts are skipped, and recording, transcription
and account import are refused. A misspelled demo flag fails **closed** — the launch stays hermetic
and empty rather than quietly running against the real identity.

Screenshot builds additionally override the bundle id, so they cannot even reach the real container:

```sh
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoS -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /tmp/taos-demo build \
  CODE_SIGNING_ALLOWED=NO PRODUCT_BUNDLE_IDENTIFIER=org.example.TaoS.uidemo
open -n /tmp/taos-demo/Build/Products/Debug/TaoS.app --args -TaoSDemoMode YES -TaoSDemoRoute chat:Mom
```

iOS runs on a simulator, which is isolated anyway:

```sh
xcrun simctl install <sim> <path>/TaoS.app
xcrun simctl launch <sim> <bundle id> -TaoSDemoMode YES -TaoSDemoRoute chat:Mom
xcrun simctl io <sim> screenshot chat-mom.png
```

Note that plain `xcodebuild build` registers the product with LaunchServices under the real bundle
id, which lets a scratch build claim `taos://` links; `lsregister -u <app>` removes it again.

## Tests

`TaoSTests` (macOS-hosted, Swift Testing) holds roughly 4 000 lines across eight files:

| File | Covers |
| --- | --- |
| `TaoSTests.swift` | payload keys, causal ordering, QR payload parsing (pre-existing) |
| `TaoUIHelpersTests.swift` | dates, grouping, initials, palette, bubble width, fingerprint, banner preferences, metadata visibility, reading offsets; hosted timeline restoration with zero or 30 new arrivals |
| `TaoPresentationLogicTests.swift` | bot keyboard rows, jumbo emoji, chat status, waveform determinism, delivery state, scroll metrics, pinned indicator, the recording gate's state machine, ordering |
| `TaoClientModelTests.swift` | chat order, pins, mark unread, typing sweep, unread anchors, feedback coalescing, notification resolution, badge counts |
| `TaoComposerStateTests.swift` | per-contact isolation of draft/edit/staged state, edit routing, staging rules |
| `TaoBubbleHelpersTests.swift` | bubble footer layout and preview text |
| `TaoDemoOptionsTests.swift` | launch-flag parsing, including the fail-closed cases |
| `TaoSnapshotCompatibilityTests.swift` | pre-redesign snapshot fixtures still decode |

```sh
# macOS unit tests (safe: the test host detects XCTest and runs hermetic)
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoS -configuration Debug \
  -destination 'platform=macOS' test -only-testing:TaoSTests CODE_SIGNING_ALLOWED=NO

# iOS has no test target; a DEBUG self-test runs the same kind of checks in-app
xcrun simctl launch --console-pty <sim> <bundle id> -TaoSSelfTest YES   # prints SELFTEST PASS <n>
```

The iOS self-test covers snapshot decoding, navigation effects, composer isolation, the recording
gate, reaction ordering and the presentation-logic twin, and exits non-zero on failure.

`TaoInspectorPagesTests.swift` hosts `ChatView` in the window's own shape (a `NavigationSplitView`
whose detail is the chat, with Contact Info or Group Info open in its inspector), presses Contact
Info's See All, a Group Info member row and Group Info's See All through the accessibility tree, and
checks that the chat's composer is still in the window, the page sits beside it with Back in the
inspector's header, and Back returns. A `NavigationStack` nested in the Mac inspector hands its
pushes to the split view and fails it. SwiftUI builds its accessibility tree only once an assistive
client asks for one, so the test sets the application's `AXEnhancedUserInterface` for its run.

`TaoRenderWindowTests.swift` covers the timelines' render window (pages by estimated height, growth
at either end, a far jump detaching it) and the floating day capsule.

`TaoHistoryReplayTests.swift` holds the launch's history replay (docs/client.md "History
Hydration") to the envelope-by-envelope ingest: the same mixed history — messages, a self-sync copy,
a stream without its anchor, reactions, reads, an edit, and an IAM, a file grant and a foreign
envelope that must be dropped — has to build the same chat both ways. It also covers the roster's
avatar reuse, the shrink that leaves a fitting JPEG alone, the one-pass base64url decoder and the
plaintext probe. The iOS self-test runs the same replay comparison (`launch-history-replay`).

The reading-position test in `TaoUIHelpersTests.swift` hosts a real timeline and scrolls it with a
synthesized trackpad gesture (`scrollWheel(with:)`, began → changed → ended), the way a reader does.
Moving the clip view directly raced SwiftUI's own record of the offset whenever the main actor was
busy with the other suites, and the next update put the old offset back — a test artifact, not a
timeline bug.

## Scroll trace

`-TaoSScrollTrace YES` (DEBUG builds, both platforms, also with a real account) prints one
`SCROLL t=…` line per timeline event to stdout: every scroll geometry change (offset, content
height, distance to the bottom, the follow state, the held message and where it sits against the
top edge, the rendered range, `BLANK` when no row is on screen — always true of an opening's first
line, before any row has reported its frame), the scroll phases, each window growth, each offset
correction and each scroll to the bottom; on macOS also what every display refresh drew
(`vsync origin=… doc=…`). A jump shows as the held message moving against the edge
without a gesture; a correction that lands late shows as a refresh between the content change and
the new origin. On a simulator the app's stdout lands under the device's data directory
(`…/CoreSimulator/Devices/<udid>/data/tmp/…` for a `--stdout=/tmp/…` path).

## Verification

Each screen was proved with screenshots from demo mode in light and dark, on iPhone, iPad and Mac —
about 200 frames for the finished design, including the empty, offline, loading, error, accessibility
(AX5) and iOS 18 legacy-chrome variants. `-TaoSDemoRoute gallery` renders the design system itself
(tokens, avatars, bubbles, tails, grouping, ensō, glass) as one page, which is the quickest way to
check a token change.

Things screenshots cannot prove, and that need a real signed build on hardware: first launch against
real data, notification taps, the microphone permission prompt, saving and sharing files under the
sandbox, swipe-to-thread on iOS 18, hardware keyboards, Bluetooth audio routing, and a full VoiceOver
sweep.

## Known follow-ups

- **No confirmation before an account transfer QR replaces the device identity** — unchanged from
  before the redesign, and the most valuable next fix.
- Localization: every string is `String(localized:)`-ready, but no String Catalog or translation
  exists yet.
- Deferred by design (each needs protocol or server work): group chats, human typing indicators,
  presence for people, muting, delete-for-everyone, quote-reply, forward, contact rename, a
  failed-send state, contact requests, and per-window state on iPad. See [client-ui.md](client-ui.md) §9.

## Lighter chat presentation (2026-10-18)

`TaoUIBannerPreferences` stores explicitly expanded contact IDs, so both clients start with collapsed summaries. When pins and a banner coexist, the pinned row carries the banner toggle and the full banner is drawn only after expansion. iOS keyboard visibility temporarily suppresses expansion without changing the saved choice.

`TaoUIMessageMetadata` keeps footers at text group boundaries and preserves pending and streaming indicators. Media and jumbo emoji keep their footers. Individual timestamps remain in accessibility labels, macOS tooltips and the iOS Message Details action. Hover actions share one glass surface.

Each model has a session-only `@ObservationIgnored` reading-position map. `TaoUIReadingViewport` receives row frames and scroll geometry without publishing changes. A saved position records the first visible message UUID and its offset below the top inset, or a following-latest marker. Opening prioritizes explicit jumps, then a valid saved position, then first-visit unread/latest positioning. Restoration grows the lazy window, scrolls to the anchor and corrects the point offset with `ScrollPosition`, while suppressing automatic growth-follow. History clearing removes the map; a removed or unavailable message falls back safely. Nothing is added to snapshots or the wire protocol.
