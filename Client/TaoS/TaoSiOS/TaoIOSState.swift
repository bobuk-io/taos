//
//  TaoIOSState.swift
//  TaoSiOS
//
//  Model-owned value and observable types that need no private access to `TaoIOSModel`
//  (plan §1.3): the navigation state of G-29, the contact kind of G-13 and the feedback /
//  sync-phase / activity-log types of G-17. The twin of `TaoS/TaoClientState.swift`, with the
//  `TaoIOS` prefix; it is not part of the twin check, because the two platforms own different
//  navigation models (the Mac's single `selectedContactID` versus this file's tab + paths).
//
//  Composer states (G-05) join this file with step I5; the reaction summary (G-36) arrived with step
//  I3 and the one audio playback controller (G-25) with step I4.
//

import AVFoundation
import Combine
import Foundation
import SwiftUI

// MARK: - Redesign G-05 — composer state per chat and per thread root (design-spec §4.10, §7.2)

/// Everything one chat's composer holds: the draft, the edit in progress and the staged attachment.
/// Keyed by contact id in `TaoIOSModel.composerStates`, which is why switching chats — or opening the
/// camera, the walkie cover, the media viewer or the scanner — can never move one chat's draft into
/// another (spec §7.2 G-05 "no stash/swap"; Appendix A #17).
///
/// The twin of `TaoComposerState`, minus the Mac's `stagedAudio`: iOS has no way to stage a recording
/// (a voice note is sent the moment the mic is released). The tray holds up to
/// `TaoAttachmentLimit.perMessage` photos and files, all sent as **one** message (docs/protocol.md
/// "Several attachments").
/// One entry of the composer's tray (§4.10 ③): a photo, or a file — a converted video included.
struct TaoIOSStagedAttachment: Identifiable, Equatable {
    let id: UUID
    let image: TaoIOSImageAttachment?
    let file: TaoIOSFileAttachment?

    static func image(_ image: TaoIOSImageAttachment) -> TaoIOSStagedAttachment {
        TaoIOSStagedAttachment(id: UUID(), image: image, file: nil)
    }

    static func file(_ file: TaoIOSFileAttachment) -> TaoIOSStagedAttachment {
        TaoIOSStagedAttachment(id: UUID(), image: nil, file: file)
    }
}

extension Array where Element == TaoIOSStagedAttachment {
    /// The tray's photos in tray order: the first is the message's `image`, the rest its `extraImages`.
    var images: [TaoIOSImageAttachment] { compactMap(\.image) }
    /// The tray's files in tray order: the first is the message's `file`, the rest its `extraFiles`.
    var files: [TaoIOSFileAttachment] { compactMap(\.file) }
}

struct TaoIOSComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    /// The edited message's text as the accessory shows it (§4.10 ④), resolved **once** by
    /// `beginEdit`. Reading it back from the message on every body pass cost a linear scan over
    /// every cached message of every chat — plus a markdown re-parse, because the copies held in
    /// `messagesByContact` carry no presentation cache — on every keystroke (final audit).
    var editingOriginalText: String?
    /// What the field held before `beginEdit` took it over; `cancelEdit` puts it back (§4.10).
    var preEditText: String?
    /// The tray, in the order things were added (§4.10 ③).
    var staged: [TaoIOSStagedAttachment] = []
    /// The message the next send quotes: the reply bar (docs/client.md "Replies"). Kept with the
    /// draft while the app runs; ✕, Esc and Edit drop it.
    var replyTo: TaoReplyReference?

    var isEditing: Bool { editingMessageID != nil }

    var hasStagedAttachment: Bool {
        !staged.isEmpty
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Nothing worth remembering — the model drops the whole entry rather than keeping an empty one,
    /// so `composerStates` is exactly the set of chats that actually hold something.
    var isEmpty: Bool {
        text.isEmpty && editingMessageID == nil && preEditText == nil && !hasStagedAttachment && replyTo == nil
    }
}

/// A thread's composer (spec §4.11): text and an edit, never an attachment — iOS threads take none,
/// which is also why the UIKit bridge's paste closure is nil there (§4.10 edit 3).
struct TaoIOSThreadComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    /// The accessory's line, resolved once by `beginEdit` — see `TaoIOSComposerState`.
    var editingOriginalText: String?
    var preEditText: String?
    /// As `TaoIOSComposerState.replyTo`: a quote inside this thread.
    var replyTo: TaoReplyReference?

    var isEditing: Bool { editingMessageID != nil }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isEmpty: Bool {
        text.isEmpty && editingMessageID == nil && preEditText == nil && replyTo == nil
    }
}

// MARK: - Redesign G-29 — model-owned navigation (design-spec §3.6, §7.2)

/// The four iPhone destinations. Contacts remain reachable from New Chat / Quick Actions; iPad and
/// Mac keep their split-view/sidebar navigation. The selected destination remains model-owned.
enum TaoIOSTab: String, Hashable, Sendable, CaseIterable {
    case chats
    case savedMessages
    case apps
    case settings
}

/// Which shared-item list "See All" opens (spec §4.15; the pages arrive in step I2).
enum TaoIOSSharedItemsKind: Hashable, Sendable {
    case media
    case files
    case voice
}

/// Where a Contact Info page was opened from — it decides the third action button of §4.15
/// ("Mark Unread" from a chat, "Message" from the Contacts directory).
///
/// `nonisolated` (the target defaults to `MainActor`) because the DEBUG `TaoIOSDemoRoute` is a
/// `nonisolated` value type and carries this origin for `info:<name>:directory`; a main-actor
/// `Equatable` conformance inside it is a Swift 6 error. A plain value enum has nothing to isolate.
nonisolated enum TaoIOSContactInfoOrigin: Hashable, Sendable {
    case chat
    case directory
}

/// A page pushed on top of a chat (the Chats tab) or on top of the Contacts directory.
enum TaoIOSChatRoute: Hashable, Sendable {
    case contactInfo(contactID: String, origin: TaoIOSContactInfoOrigin)
    case sharedItems(contactID: String, kind: TaoIOSSharedItemsKind)
}

/// The iPad inspector column: one mode at a time (spec §3.4).
enum TaoIOSInspectorMode: Hashable, Sendable {
    case info
    case thread
}

/// Every page of Settings (spec §4.16.1). Step I1 builds the minimal set the day-one rooms need
/// (`myQRCode`, `account`, `serverInfo`, `connection`); I6 adds the rest.
enum TaoIOSSettingsDestination: Hashable, Sendable {
    case profile
    case myQRCode
    case account
    case keyFingerprint
    case transfer
    case useExistingAccount
    case serverInfo
    case connection
    case storage
    /// §4.22.5 / §4.22.4: Settings › Privacy & Security › Devices and › Blocked.
    case devices
    case blocked
    /// docs/group-chats.md §6.4: the admin's every group.
    case groups
    /// docs/client-ui.md §2.10: the theme grid.
    case appearance
    /// docs/client-ui.md §2.10 "Custom colours".
    case customColours

    /// The spellings `-TaoSDemoRoute settings:<x>` accepts, and the parser behind them (plan
    /// Appendix A). Kept next to the cases so a new page cannot be added without a demo route.
    /// `nonisolated` because the DEBUG route parser and the `settings-destinations` self-test read
    /// them from a synchronous nonisolated context — without it both sites raise a Swift 6 isolation
    /// warning (fix round 1). A `Set<String>` of literals and a pure switch need no actor.
    nonisolated static let demoNames: Set<String> = [
        "profile", "myqr", "myqrcode", "account", "keyfingerprint", "fingerprint",
        "transfer", "useexisting", "useexistingaccount", "serverinfo", "server",
        "connection", "activity", "storage", "devices", "blocked", "groups", "appearance", "theme",
        "customcolours", "customcolors", "colours",
    ]

    nonisolated static func demoDestination(_ raw: String) -> TaoIOSSettingsDestination? {
        switch raw.lowercased() {
        case "profile": return .profile
        case "myqr", "myqrcode": return .myQRCode
        case "account": return .account
        case "keyfingerprint", "fingerprint": return .keyFingerprint
        case "transfer": return .transfer
        case "useexisting", "useexistingaccount": return .useExistingAccount
        case "serverinfo", "server": return .serverInfo
        case "connection", "activity": return .connection
        case "storage": return .storage
        case "devices": return .devices
        case "blocked": return .blocked
        case "groups": return .groups
        case "appearance", "theme": return .appearance
        case "customcolours", "customcolors", "colours": return .customColours
        default: return nil
        }
    }
}

/// The one entry point for programmatic navigation (spec §3.6): notification taps, `taos://`
/// links, search results, the Contacts tab, Add Contact success and DEBUG demo routes all go
/// through `TaoIOSModel.navigate(to:)`.
///
/// `settings(nil)` means the Settings root. Spec §7.2 writes the case with a non-optional
/// destination and §3.6 then asks for "root = []", which needs a way to say "no destination";
/// the `settings` demo route and the iPad me-bar ⚙ both want exactly that.
enum TaoIOSNavigationTarget: Equatable, Sendable {
    case chats
    case chat(contactID: String, messageID: UUID?)
    case thread(contactID: String, rootID: UUID)
    case contactInfo(contactID: String)
    case settings(TaoIOSSettingsDestination?)
}

/// Published once per `navigate(to:)`. Every window's root observes it and dismisses its covers
/// and sheets, so a notification tap never lands behind a sheet (spec §3.6). The id makes two
/// navigations to the same target two distinct events.
struct TaoIOSNavigationEvent: Equatable, Sendable {
    let id: Int
    let target: TaoIOSNavigationTarget
}

/// The root's sheet router (spec §3.6: sheets are **view** state, one `@State` per window).
enum TaoIOSSheet: String, Identifiable, Hashable {
    case newChat
    case addContact
    case shareContact
    case settings

    var id: String { rawValue }
}

// MARK: - Onboarding pages (design-spec §4.1)

/// The three pages of `screen == .keys`. Deliberately **view** state, not model state: §4.1 says
/// onboarding "adds no model states or persisted onboarding steps". Page ④ is `screen == .bundle`
/// and therefore has no case here.
nonisolated enum TaoIOSOnboardingPage: Hashable, Sendable, CaseIterable {
    case welcome
    case moveAccount
    /// ①a Invitation: the code for a broker that registers only by invitation (docs/client.md
    /// "Registration by invitation"), before the account is made or when the broker refused it.
    case invite
    case profile

    /// Which of the three dots is filled (§4.1: "a11y Step 2 of 3"). ④ shares the third dot with
    /// ③'s successor, so the dots read Account · Profile · People.
    var dotIndex: Int {
        switch self {
        case .welcome, .moveAccount, .invite: return 0
        case .profile: return 1
        }
    }
}

// MARK: - Redesign G-14 — own profile (design-spec §4.16.1, §4.1 ③, §7.2)

/// What Save should do with the avatar (spec §7.2 G-14). Three cases rather than an
/// `Optional<Data>?`, because "leave it alone" and "remove it" are different intents and a nested
/// optional cannot say which one a nil means.
nonisolated enum TaoIOSProfileAvatarChange: Equatable, Sendable {
    case keep
    case set(data: Data, mimeType: String)
    /// A video avatar (docs/protocol.md "Video avatars"): its first frame as a JPEG still and the
    /// loop itself, already in `TaoAvatarVideoCache` under this reference.
    case setVideo(still: Data, video: TaoAvatarVideoReference)
    case remove
}

/// What came of a contact link or code, so that a form can show a refusal next to its field.
nonisolated enum TaoIOSBundleImport: Equatable, Sendable {
    /// The ids of the contacts it brought; empty when every one of them was here already.
    case imported([String])
    /// Nothing was added, with the reason in the reader's words.
    case failed(String)
}

/// What a profile save actually did, so the surface that raised it can tell "nothing was written,
/// stay open" from "written locally; the server half failed and the next sync retries it" (fix
/// round 3). Without it both editors dismissed on every outcome, which threw away a staged photo on
/// a refusal and erased the failure line on an onboarding page.
nonisolated enum TaoIOSProfileSaveOutcome: Equatable, Sendable {
    /// Stored locally and, where there was anyone to tell, shared.
    case saved
    /// Stored locally; the PUT / IAM fan-out failed with this message and the next sync retries it.
    case savedNotShared(String)
    /// Nothing was written: the name was empty or the photo was refused.
    case rejected(String)

    /// Whether the local write happened. A surface that only commits may leave on `true`; a wizard
    /// page may advance on `true` — but neither may swallow `failureMessage`.
    var didCommit: Bool {
        if case .rejected = self { return false }
        return true
    }

    var failureMessage: String? {
        switch self {
        case .saved: return nil
        case let .savedNotShared(message), let .rejected(message): return message
        }
    }
}

/// The one validation failure that is ours rather than the image loader's. Size and decodability
/// already have `TaoClientError` cases, and the MIME check reuses `invalidImage`.
nonisolated enum TaoIOSProfileError: LocalizedError {
    case emptyName

    var errorDescription: String? {
        switch self {
        case .emptyName:
            return String(
                localized: "Enter a name first.",
                comment: "Reason a profile could not be saved"
            )
        }
    }
}

// MARK: - Redesign G-13 — contact kind

/// Whether a contact is a person or a bot (gap G-13). Stored as an Optional on `TaoIOSContact`,
/// because a `keyNotFound` would fail the whole startup snapshot decode (spec §7.1 rule 2).
#if DEBUG
/// TEMPORARY measurement harness (2026-09 performance investigation). Off unless the launch
/// argument `-TaoSPerfLog YES` is passed, so an ordinary DEBUG run behaves exactly as before.
/// Counters are aggregated and printed at most once a second: printing per call would itself
/// dominate what it measures.
nonisolated final class TaoIOSPerf: @unchecked Sendable {
    static let shared = TaoIOSPerf()
    static let isEnabled = UserDefaults.standard.bool(forKey: "TaoSPerfLog")
    static let processStart = Date()

    private struct Counter {
        var count = 0
        var seconds: Double = 0
        var bytes = 0
    }

    private let lock = NSLock()
    private var counters: [String: Counter] = [:]
    private var lastFlush = Date()

    private init() {
        guard Self.isEnabled else { return }
        // A tick of its own, so the last batch is printed even when nothing else is recorded.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.flush()
        }
    }

    func flush() {
        lock.lock()
        let flushed = counters
        counters.removeAll(keepingCapacity: true)
        lastFlush = Date()
        lock.unlock()
        report(flushed)
    }

    private func report(_ flushed: [String: Counter]) {
        guard !flushed.isEmpty else { return }
        let line = flushed
            .sorted { $0.value.seconds > $1.value.seconds }
            .map { name, counter in
                var text = "\(name) n=\(counter.count)"
                if counter.seconds > 0 { text += " \(Int(counter.seconds * 1000))ms" }
                if counter.bytes > 0 { text += " \(counter.bytes / 1024)KB" }
                return text
            }
            .joined(separator: " | ")
        let elapsed = Date().timeIntervalSince(Self.processStart)
        print(String(format: "PERF t=%.1fs %@", elapsed, line))
        fflush(stdout)
    }

    func record(_ name: String, seconds: Double = 0, bytes: Int = 0) {
        guard Self.isEnabled else { return }
        lock.lock()
        var counter = counters[name] ?? Counter()
        counter.count += 1
        counter.seconds += seconds
        counter.bytes += bytes
        counters[name] = counter
        let due = Date().timeIntervalSince(lastFlush) >= 1
        let flushed = due ? counters : [:]
        if due {
            counters.removeAll(keepingCapacity: true)
            lastFlush = Date()
        }
        lock.unlock()

        guard due else { return }
        report(flushed)
    }

    @discardableResult
    func measure<T>(_ name: String, bytes: Int = 0, _ body: () throws -> T) rethrows -> T {
        guard Self.isEnabled else { return try body() }
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try body()
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        record(name, seconds: seconds, bytes: bytes)
        return value
    }
}
#endif

enum TaoIOSContactKind: String, Codable, Sendable {
    case person
    case bot
}

// MARK: - Redesign G-17 — sync phase, feedback, activity log

/// How far the startup sync has got (spec §7.2 G-17). Set next to the literal phase strings, and
/// read by the connection UI together with `isClientOnline` (spec §4.21).
enum TaoIOSSyncPhase: Equatable, Sendable {
    case starting
    case syncingContacts
    case syncingHistory
    case preparingNotifications
    case ready

    /// Everything before `.ready` reads as "Updating…" in the lamp, the title and the header.
    var isSyncing: Bool { self != .ready }
}

/// One toast (spec §4.21). `message` is the catalogue string (also written to `status` and the
/// Activity log); `displayText` is the shorter wording the user sees, used only by the
/// pull-to-refresh results ("No new messages." → "Up to date").
struct TaoIOSFeedback: Identifiable, Equatable, Sendable {
    enum Kind: Sendable {
        case error
        case success
        case info
    }

    /// The fixed set of toast actions. macOS's `.openPrivacySettings` has no iOS counterpart
    /// (the microphone prompt there goes to the app's own Settings page), so this target carries
    /// the two iOS ones only.
    enum Action: Sendable, Equatable {
        case openSettings
        case openNotificationSettings
    }

    let id: UUID
    let kind: Kind
    let message: String
    let displayText: String?
    /// When set, only that chat's surface shows the toast; lists and Settings show unscoped
    /// feedback (spec §4.21 "Scoping").
    let contactID: String?
    let action: Action?
    let date: Date

    var text: String { displayText ?? message }
}

/// The Activity log of spec §4.21: a ring buffer of the last 100 `status` (and "Push: …") lines,
/// newest first, shown in Settings › Connection & Activity with **Copy All**.
///
/// It is a separate `ObservableObject` on purpose (spec §7.1 rule 4): every status line would
/// otherwise republish the whole model, and only one page observes the log.
@MainActor
final class TaoIOSActivityLog: ObservableObject {
    struct Entry: Identifiable, Sendable {
        let id: UUID
        let date: Date
        let text: String
    }

    static let capacity = 100

    @Published private(set) var entries: [Entry] = []

    /// Records repeats too (spec §4.21): "Inbox failed: …" twice in a row is two lines, because
    /// the point of the log is what actually happened and when.
    func append(_ text: String) {
        guard !text.isEmpty else { return }
        entries.insert(Entry(id: UUID(), date: Date(), text: text), at: 0)
        if entries.count > Self.capacity {
            entries.removeLast(entries.count - Self.capacity)
        }
    }

    /// "Copy All": newest first, one `HH:mm:ss  text` line each.
    func joined() -> String {
        entries
            .map { "\($0.date.formatted(date: .omitted, time: .standard))  \($0.text)" }
            .joined(separator: "\n")
    }
}

// MARK: - Redesign G-36 — who reacted

/// One reaction chip's worth of truth (design-spec §7.2 G-36): which emoji, how many accounts used
/// it, who they are and whether I am one of them. The model builds these with `reactionSummary(for:)`
/// so no view ever walks `reactions` — a `[String: Set<String>]` whose iteration order is not stable.
///
/// `reactorNames` is display order, not storage order: **"You" first** (the chip is about my own
/// state), then the contact's display name, then any account id the roster cannot name, shortened.
/// The twin of `TaoReactionSummary`.
struct TaoIOSReactionSummary: Identifiable, Equatable, Sendable {
    var id: String { emoji }
    let emoji: String
    let count: Int
    let reactorNames: [String]
    let includesMe: Bool

    init(emoji: String, count: Int, reactorNames: [String], includesMe: Bool) {
        self.emoji = emoji
        self.count = count
        self.reactorNames = reactorNames
        self.includesMe = includesMe
    }

    /// "You and Mom" / "You, Mom and Dad" — the list every reaction string is built from, so the
    /// chip's VoiceOver label and the who-reacted menu never word it differently.
    var joinedNames: String {
        ListFormatter.localizedString(byJoining: reactorNames)
    }
}

// MARK: - Redesign G-25 — one audio player at a time (design-spec §4.12, §7.2)

/// Every sound the app plays goes through this one object, which is owned by the model and observed
/// only by the views that draw a voice row. That is the point of it being a separate
/// `ObservableObject` (spec §7.1 rule 4): `currentTime` ticks at 10 Hz while a voice note plays, and
/// if it lived on `TaoIOSModel` every tick would re-render the chat list, the timeline and the
/// composer's text view — the keyboard-stability bug of backlog #24/#30 in a new place.
///
/// **Changed on iOS** (spec §4.12): before this step every `TaoIOSMessageAudio` row owned a private
/// `AVAudioPlayer`, so two voice notes could play at once and a note kept playing after its chat was
/// closed, with no way to stop it. Now starting any playback stops the current one, and a row's
/// `onDisappear` calls `stopIfPlaying(messageID:surface:)`.
@MainActor
final class TaoIOSAudioPlaybackController: ObservableObject {
    /// Which view of a message started the sound. One note can be on screen **twice** at once on
    /// iPad — the timeline and the inspector's Contact Info preview / Shared Items "Voice" page — and
    /// §4.12's rule is that playback stops when *its* row goes away, not when any copy of it does
    /// (I4 review round 3).
    enum Surface: Equatable {
        /// A bubble in a chat timeline (or a thread's).
        case timeline
        /// A voice row inside Contact Info — its preview list or its Shared Items page.
        case info
    }

    /// What started the sound, so `stopIfPlaying` can stop a bubble's own playback and leave the
    /// walkie's auto-play alone.
    enum Source: Equatable {
        case bubble(UUID, Surface)
        case autoPlay
    }

    @Published private(set) var currentMessageID: UUID?
    @Published private(set) var currentContactID: String?
    @Published private(set) var source: Source?
    @Published private(set) var isPlaying = false
    /// 10 Hz while playing — on **this** object only.
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0

    /// Set by the model: stop the text-to-speech synthesizer and apply the §4.12 audio-session rule
    /// before anything plays.
    var onWillPlay: (() -> Void)?
    /// Set by the model: a decode or start failure becomes a `status` line, as it always has
    /// (I-AUD-01 PRESERVE — playback failures are silent in the UI).
    var onFailure: ((any Error) -> Void)?

    private var player: (any TaoAudioPlayer)?
    private var progress: Task<Void, Never>?
    private static let tick: TimeInterval = 0.1

    /// Bubble playback: play, pause, or take over from whatever is playing now.
    ///
    /// The pause/resume branch asks only *which note* is playing, so the second copy of a note on an
    /// iPad pauses the sound the first copy started instead of restarting it; ownership — which row
    /// may stop it on `onDisappear` — stays with the surface that pressed play.
    func toggle(messageID: UUID, contactID: String, surface: Surface, data: Data) {
        guard isCurrent(messageID), player != nil else {
            start(
                data: data,
                source: .bubble(messageID, surface),
                messageID: messageID,
                contactID: contactID
            )
            return
        }
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    /// The iOS walkie-talkie's auto-play (I-AUD-04) and, on macOS, incoming auto-play.
    func playAutomatically(data: Data, contactID: String) {
        start(data: data, source: .autoPlay, messageID: nil, contactID: contactID)
    }

    func pause() {
        player?.pause()
        stopTicking()
        if isPlaying { isPlaying = false }
    }

    func stop() {
        stopTicking()
        player?.stop()
        player = nil
        if isPlaying { isPlaying = false }
        if currentMessageID != nil { currentMessageID = nil }
        if currentContactID != nil { currentContactID = nil }
        if source != nil { source = nil }
        if currentTime != 0 { currentTime = 0 }
        if duration != 0 { duration = 0 }
    }

    /// A voice row's `onDisappear`: stops only playback **this** row started, so scrolling away from
    /// a note or leaving the chat stops it while the walkie's auto-play keeps going (spec §4.12) —
    /// and while the *other* copy of the same note, in the iPad inspector beside it, cannot stop a
    /// note the timeline is playing (I4 review round 3).
    func stopIfPlaying(messageID: UUID, surface: Surface) {
        guard source == .bubble(messageID, surface) else { return }
        stop()
    }

    /// Whether this note is the one that owns the player right now (playing **or** paused).
    /// Deliberately blind to the surface: both copies of a note on an iPad draw the same progress,
    /// and either play button pauses the one sound.
    func isCurrent(_ messageID: UUID) -> Bool {
        if case .bubble(let id, _) = source { return id == messageID }
        return false
    }

    private func start(data: Data, source newSource: Source, messageID: UUID?, contactID: String) {
        onWillPlay?()
        // Starting anything stops what was playing: exactly one player exists (G-25).
        stop()
        do {
            let player = try TaoAudioPlayers.make(data: data)
            player.prepareToPlay()
            guard player.play() else { throw TaoIOSPlaybackError.couldNotStart }
            self.player = player
            // Assigned only when they differ (spec §7.1 rule 3). `stop()` above has just cleared
            // them, so most of these do differ — but the rule is the rule, and auto-play twice in a
            // row really does leave `currentMessageID` nil both times.
            if source != newSource { source = newSource }
            if currentMessageID != messageID { currentMessageID = messageID }
            if currentContactID != contactID { currentContactID = contactID }
            if duration != player.duration { duration = player.duration }
            if currentTime != 0 { currentTime = 0 }
            if !isPlaying { isPlaying = true }
            startTicking()
        } catch {
            onFailure?(error)
            stop()
        }
    }

    private func resume() {
        guard let player else { return }
        onWillPlay?()
        guard player.play() else {
            onFailure?(TaoIOSPlaybackError.couldNotStart)
            stop()
            return
        }
        if !isPlaying { isPlaying = true }
        startTicking()
    }

    /// The progress clock. It also notices the natural end of a note, because `AVAudioPlayer`'s
    /// delegate would have to be an `NSObject` on another isolation domain for one boolean.
    private func startTicking() {
        progress?.cancel()
        progress = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.tick * 1_000_000_000))
                guard !Task.isCancelled, let self, let player = self.player else { return }
                if player.isPlaying {
                    if self.currentTime != player.currentTime { self.currentTime = player.currentTime }
                } else if self.isPlaying {
                    // Reached the end: back to the start, as the pre-redesign rows did (I-AUD-01).
                    self.stop()
                    return
                }
            }
        }
    }

    private func stopTicking() {
        progress?.cancel()
        progress = nil
    }
}

enum TaoIOSPlaybackError: LocalizedError {
    case couldNotStart

    var errorDescription: String? {
        switch self {
        case .couldNotStart:
            return String(
                localized: "The audio could not be played.",
                comment: "Reason of an audio playback failure"
            )
        }
    }
}

/// The duration of a voice note (spec §7.2 G-25). New attachments carry it in `duration`, computed
/// once when they are created or ingested; attachments cached before this step have none, so it is
/// measured once per process and kept **here**, in a non-persisted dictionary, rather than written
/// back into the snapshot.
///
/// `of(_:)` is a **lookup, never a decode**: it is read from a chat row's preview and from the voice
/// meter, both of them view bodies, and `AVAudioPlayer(data:)` is a real decode (plan §5.2 item 10).
/// The measuring happens in `warm(_:)`, off the main actor, driven by the model when messages land.
@MainActor
enum TaoIOSAudioDuration {
    private static let capacity = 128
    private static var measured: [String: TimeInterval] = [:]

    /// Filename, byte count and the first and last eight bytes: O(1), stable for the life of the
    /// process, and — unlike the plain name-plus-length it replaces — it also tells apart two
    /// received notes that share the default filename "audio" *and* a byte count, which would
    /// otherwise have shared one measured duration and one waveform shape (I4 review round 2).
    /// A content hash (`TaoIOSModel.contentHashPrefix`) would be stronger still, but `of(_:)` is
    /// read from a view body ten times a second while a note plays, and SHA-256 over the bytes on
    /// every pass is exactly what this cache exists to avoid.
    ///
    /// `TaoIOSWaveformBars` keys on the same function, so the two caches never disagree about which
    /// note they are describing.
    static func key(of audio: TaoIOSAudioAttachment) -> String {
        let data = audio.data
        let head = data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let tail = data.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return "\(audio.filename)#\(data.count)#\(head)#\(tail)"
    }

    /// The note's length, or nil while it is neither carried nor measured yet — the meter then shows
    /// no digits and a chat row reads the plain word "Voice message" until `warm` has filled it in.
    static func of(_ audio: TaoIOSAudioAttachment) -> TimeInterval? {
        if let duration = audio.duration, duration > 0 { return duration }
        guard let cached = measured[key(of: audio)] else { return nil }
        return cached > 0 ? cached : nil
    }

    /// Measures every note that carries no `duration` and has not been measured yet, in one detached
    /// pass. Returns true when something new landed, so the caller can ask its surface to re-read.
    static func warm(_ notes: [TaoIOSAudioAttachment]) async -> Bool {
        var pending: [String: Data] = [:]
        for note in notes where note.duration == nil || note.duration == 0 {
            let key = key(of: note)
            guard measured[key] == nil, pending[key] == nil else { continue }
            pending[key] = note.data
        }
        guard !pending.isEmpty else { return false }
        // The Mac twin's bound (`TaoWaveformCache.capacity`): past it the memo starts over rather
        // than growing for the life of the process. A rebuild is one decode, off the main actor.
        if measured.count + pending.count > Self.capacity {
            measured.removeAll(keepingCapacity: true)
        }
        // Claim the keys before suspending, so two overlapping passes never decode the same bytes.
        for key in pending.keys { measured[key] = 0 }
        let values = await Task.detached(priority: .utility) { () -> [String: TimeInterval] in
            pending.mapValues { (try? AVAudioPlayer(data: $0))?.duration ?? 0 }
        }.value
        var didMeasure = false
        for (key, value) in values where value > 0 {
            measured[key] = value
            didMeasure = true
        }
        return didMeasure
    }
}
