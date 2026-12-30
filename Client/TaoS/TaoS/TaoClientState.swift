//
//  TaoClientState.swift
//  TaoS
//
//  Model-owned value and observable types that need no private access to `TaoClientModel`
//  (design-spec §7.2, plan §1.2). They live outside `TaoClientModel.swift` so the model file stays
//  the place where behaviour lives, and so the types can be read by the views and the tests without
//  reading 7 000 lines.
//
//  Step M1 adds the three G-17 types (sync phase, feedback, activity log); M3 the reaction summary;
//  M4 the one audio player (G-25); M5 the per-chat composer states (G-05).
//

import AVFoundation
import Combine
import Foundation
import SwiftUI

// MARK: - G-17 sync phase

/// Where the startup sync has got to (design-spec §4.21). It is set next to the literal phase
/// strings of `runStartupSync()`, so the words in the Activity log and the state the UI reads can
/// never drift apart. The connection UI combines it with `isClientOnline` and
/// `clientReconnectDelaySeconds`: an offline client reads "Offline" / "Reconnecting in Ns"
/// whatever phase it is in.
enum TaoSyncPhase: Equatable, Sendable {
    case starting
    case syncingContacts
    case syncingHistory
    case preparingNotifications
    case ready

    /// True for every phase before `.ready` — the orange "Updating…" state of §4.21.
    var isSyncing: Bool {
        self != .ready
    }
}

// MARK: - G-17 feedback (toasts)

/// One piece of feedback for something the user just did (design-spec §4.21, §7.2 G-17). The model
/// publishes at most one at a time; the view hosts it as a toast on the topmost surface.
///
/// `message` is always the catalogue string (it is what `status` and the Activity log record);
/// `displayText` is the friendlier wording a toast shows instead, used only by the pull-to-refresh
/// results ("No new messages." → "Up to date").
struct TaoFeedback: Identifiable, Equatable, Sendable {
    enum Kind: Sendable {
        case error
        case success
        case info
    }

    /// The fixed set of toast actions (§4.21). There is deliberately no "Try Again": retries live in
    /// the screens that own them.
    enum Action: Sendable, Equatable {
        /// iOS only — the app's own Settings page.
        case openSettings
        /// macOS only — the microphone pane of Privacy & Security (§4.10).
        case openPrivacySettings
        case openNotificationSettings
    }

    let id: UUID
    let kind: Kind
    let message: String
    let displayText: String?
    /// Scoping (§4.21): a chat surface shows feedback for its own contact and unscoped feedback;
    /// lists and Settings show unscoped feedback only.
    let contactID: String?
    let action: Action?
    let date: Date

    init(
        id: UUID = UUID(),
        kind: Kind,
        message: String,
        displayText: String? = nil,
        contactID: String? = nil,
        action: Action? = nil,
        date: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.message = message
        self.displayText = displayText
        self.contactID = contactID
        self.action = action
        self.date = date
    }

    /// What the toast shows.
    var text: String {
        displayText ?? message
    }

    /// How long the toast stays up (§4.21). VoiceOver keeps errors until they are dismissed; that
    /// rule lives in the host, which is the place that knows whether VoiceOver is running.
    var autoDismissDelay: TimeInterval {
        kind == .error ? 6 : 2.5
    }

    /// Identical messages within this window are coalesced into the toast that is already up.
    static let coalescingWindow: TimeInterval = 60
}

// MARK: - G-17 activity log

/// The last 100 status lines with timestamps, newest first (design-spec §4.21). It is a **separate**
/// `ObservableObject` owned by the model, so appending a line does not fire the model's
/// `objectWillChange` and cannot re-render the chat while the user types (spec §7.1 rule 4).
///
/// Repeated identical strings are recorded too: the log is the diagnostic surface, and "Inbox
/// failed: …" ten times in a row is the information.
@MainActor
final class TaoActivityLog: ObservableObject {
    struct Entry: Identifiable, Sendable {
        let id: UUID
        let date: Date
        let text: String

        init(id: UUID = UUID(), date: Date = Date(), text: String) {
            self.id = id
            self.date = date
            self.text = text
        }
    }

    /// The ring's size; older entries fall off the end.
    static let capacity = 100

    @Published private(set) var entries: [Entry] = []

    init() {}

    /// Appends one line. Empty strings are ignored — `status` starts out empty and is cleared in a
    /// few places, and a blank row carries nothing.
    func append(_ text: String) {
        guard !text.isEmpty else { return }
        entries.insert(Entry(text: text), at: 0)
        if entries.count > Self.capacity {
            entries.removeLast(entries.count - Self.capacity)
        }
    }

    /// "Copy All" (§4.16.2 / §4.16.1 Connection & Activity): one line per entry, newest first.
    func joined() -> String {
        entries
            .map { "\($0.date.formatted(date: .numeric, time: .standard))  \($0.text)" }
            .joined(separator: "\n")
    }
}

// MARK: - G-36 who reacted

/// One reaction chip's worth of truth (design-spec §7.2 G-36): which emoji, how many accounts used
/// it, who they are and whether I am one of them. The model builds these with `reactionSummary(for:)`
/// so no view ever walks `reactions` — a `[String: Set<String>]` whose iteration order is not stable.
///
/// `reactorNames` is display order, not storage order: **"You" first** (the chip is about my own
/// state), then the contact's display name, then any account id the roster cannot name, shortened.
struct TaoReactionSummary: Identifiable, Equatable, Sendable {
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
    /// tooltip, the VoiceOver label and the who-reacted menu never word it differently.
    var joinedNames: String {
        ListFormatter.localizedString(byJoining: reactorNames)
    }
}

// MARK: - G-05 composer state

/// A movie waiting for its composer's conversion to finish (§4.10 ③): where it is, and what removes
/// the copy it came in once it has been read.
struct TaoQueuedVideo {
    let url: URL
    let cleanup: (@Sendable () -> Void)?
}

/// One entry of a composer's tray (§4.10 ③): a photo, or a file — a converted video included.
struct TaoStagedAttachment: Identifiable, Equatable {
    let id: UUID
    let image: TaoImageAttachment?
    let file: TaoFileAttachment?

    static func image(_ image: TaoImageAttachment) -> TaoStagedAttachment {
        TaoStagedAttachment(id: UUID(), image: image, file: nil)
    }

    static func file(_ file: TaoFileAttachment) -> TaoStagedAttachment {
        TaoStagedAttachment(id: UUID(), image: nil, file: file)
    }
}

extension Array where Element == TaoStagedAttachment {
    /// The tray's photos, in tray order: the first is the message's `image`, the rest its
    /// `extraImages`.
    var images: [TaoImageAttachment] { compactMap(\.image) }
    /// The tray's files, in tray order: the first is the message's `file`, the rest its `extraFiles`.
    var files: [TaoFileAttachment] { compactMap(\.file) }
}

/// Everything one chat's composer is holding (design-spec §7.2 G-05): the unsent text, the edit in
/// progress with the draft it interrupted, and the staged attachments. Stored **per contact id** in
/// `TaoClientModel.composerStates`, so switching chats never carries one chat's words, edit or
/// attachment into another (UX-28) — and never has to stash and swap anything either.
///
/// The tray holds up to `TaoAttachmentLimit.perMessage` photos and files, all sent as **one**
/// message (docs/protocol.md "Several attachments"); `stagedAudio` is the slot a recorded-but-not-sent
/// note would use — unreachable today, kept because it still counts toward "can send".
struct TaoComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    /// The edited message's text as the accessory shows it (§4.10 ④), resolved **once** by
    /// `beginEdit`. Reading it back from the message on every body pass cost a linear scan over
    /// every cached message of every chat on every keystroke (M5 fix round 1).
    var editingOriginalText: String?
    /// What the field held before `beginEdit` took it over; `cancelEdit` puts it back (§4.10).
    var preEditText: String?
    /// The tray, in the order things were added (§4.10 ③).
    var staged: [TaoStagedAttachment] = []
    var stagedAudio: TaoAudioAttachment?
    /// The message the next send quotes: the reply bar (docs/client.md "Replies"). Kept with the
    /// draft while the app runs; ✕, Esc and Edit drop it.
    var replyTo: TaoReplyReference?

    var isEditing: Bool { editingMessageID != nil }

    var hasStagedAttachment: Bool {
        !staged.isEmpty || stagedAudio != nil
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Nothing worth remembering — the model drops the whole entry rather than keeping an empty one,
    /// so `composerStates` stays the set of chats that actually hold something.
    var isEmpty: Bool {
        text.isEmpty && editingMessageID == nil && preEditText == nil && !hasStagedAttachment && replyTo == nil
    }
}

/// The same thing for one **thread**, keyed by the root's local id (design-spec §7.2 G-05, §4.11).
/// Memory only: a thread draft survives closing, reopening, switching chats and detaching the
/// window while the app runs, and is gone at relaunch.
struct TaoThreadComposerState: Equatable {
    var text = ""
    var editingMessageID: UUID?
    /// As `TaoComposerState.editingOriginalText`.
    var editingOriginalText: String?
    var preEditText: String?
    /// As `TaoComposerState.staged`.
    var staged: [TaoStagedAttachment] = []
    /// As `TaoComposerState.replyTo`: a quote inside this thread.
    var replyTo: TaoReplyReference?

    var isEditing: Bool { editingMessageID != nil }

    var hasStagedAttachment: Bool {
        !staged.isEmpty
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isEmpty: Bool {
        text.isEmpty && editingMessageID == nil && preEditText == nil && !hasStagedAttachment && replyTo == nil
    }
}

// MARK: - G-25 one player at a time

/// The app's **single** audio player (design-spec §4.12, §7.2 G-25). The model owns one; starting any
/// playback stops the one before it, wherever it came from — a voice bubble, Contact Info › Voice, or
/// the Mac's incoming auto-play (M-AUD-05).
///
/// It is a separate `ObservableObject` on purpose (spec §7.1 rule 4): `currentTime` ticks ten times a
/// second while a voice note plays, and only the one row that shows the elapsed time observes this
/// object. The main model never republishes, so nothing else in the window re-renders — the bug the
/// old per-bubble `TimelineView(.animation)` waveform had, which redrew every frame even when paused
/// (UX-73, M-AUD-03 **Changed**).
///
/// The 100 ms poll that notices the end of a file is the kept `MessageAudio` mechanism (M-AUD-01
/// PRESERVE), now in one place instead of once per bubble; `currentDevice` is still the Settings
/// speaker (macOS-only routing, kept).
@MainActor
final class TaoAudioPlaybackController: ObservableObject {
    /// Who asked for the current playback. A voice row only stops what **it** started (§4.12).
    enum Source: Equatable, Sendable {
        case bubble(UUID)
        case autoPlay
    }

    @Published private(set) var currentMessageID: UUID?
    @Published private(set) var currentContactID: String?
    @Published private(set) var source: Source?
    @Published private(set) var isPlaying = false
    /// Ten times a second while playing — on **this** object only.
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0

    /// macOS: `selectedAudioOutputDeviceID`, the Settings speaker (kept routing). The model keeps it
    /// up to date; a nil value means the system default.
    var outputDeviceID: String?
    /// iOS hooks its speech synthesizer here (spec §7.2 G-25). Unused on macOS, kept so the two
    /// controllers stay the same shape.
    var onWillPlay: (() -> Void)?

    /// How often the elapsed time is published (spec §7.2 G-25).
    static let tickInterval: TimeInterval = 0.1

    private var player: (any TaoAudioPlayer)?
    private var ticker: Task<Void, Never>?

    init() {}

    /// Play / pause the voice note of one bubble. Anything else playing stops first, so there is
    /// never more than one player (**Changed** on iOS from "several at once"; the Mac already
    /// behaved this way per bubble).
    ///
    /// The pause branch asks *which note* is playing, not who started it: the bubble of a note that
    /// arrived and auto-played shows the pause button like any other, and pressing it pauses the
    /// sound instead of starting the same note over from the top. Ownership — `source` — stays
    /// `.autoPlay`, so the row scrolling away still does not stop it (§4.12).
    func toggle(messageID: UUID, contactID: String, data: Data) {
        if currentMessageID == messageID, let player {
            if player.isPlaying {
                pause()
            } else {
                resume(player)
            }
            return
        }
        start(data: data, source: .bubble(messageID), messageID: messageID, contactID: contactID)
    }

    /// Incoming auto-play (macOS, M-AUD-05 — kept behaviour, now routed through the one player) and
    /// the iOS walkie's auto-play.
    ///
    /// `messageID` names the note's own bubble, so the row shows the pause button and the progress
    /// while the arrival plays and its button pauses it (§4.12 "Stop"). It is optional because the
    /// iOS walkie has no bubble on screen.
    ///
    /// It returns the error rather than swallowing it — **added** to the spec §7.2 G-25 signature —
    /// because the pre-redesign auto-play wrote `status = "Incoming audio playback failed: …"` and
    /// spec §7.1 rule 6 keeps every existing `status` line. Bubble playback still swallows its
    /// errors (M-AUD-01 PRESERVE), which is why this is a return value and not a hook on the
    /// controller.
    @discardableResult
    func playAutomatically(data: Data, contactID: String, messageID: UUID? = nil) -> (any Error)? {
        start(data: data, source: .autoPlay, messageID: messageID, contactID: contactID)
    }

    /// Whether an **arrival** is sounding right now — what the Stop bar above the timeline and the
    /// Esc key act on (§4.12 "Stop"). A note a bubble started, or an auto-play the bubble paused,
    /// is not it.
    var isAutoPlaying: Bool {
        source == .autoPlay && isPlaying
    }

    /// The Stop of incoming auto-play (§4.12 "Stop"). Playback a bubble started is left alone: it has
    /// its own pause button, and Esc pressed for something else must not take a note away.
    func stopAutoPlay() {
        guard source == .autoPlay else { return }
        stop()
    }

    func pause() {
        guard let player, player.isPlaying else { return }
        player.pause()
        stopTicker()
        setCurrentTime(player.currentTime)
        setPlaying(false)
    }

    /// Stops and forgets the player. The position is not kept: the next `toggle` starts from zero,
    /// which is what a finished voice note does too.
    func stop() {
        stopTicker()
        player?.stop()
        player = nil
        setPlaying(false)
        if currentTime != 0 { currentTime = 0 }
        if duration != 0 { duration = 0 }
        if currentMessageID != nil { currentMessageID = nil }
        if currentContactID != nil { currentContactID = nil }
        if source != nil { source = nil }
    }

    /// A voice row's `.onDisappear`: scrolling away or switching chats stops **that row's** playback
    /// and nothing else (§4.12, M-AUD-01 PRESERVE). Auto-play is deliberately untouched — an arrival
    /// plays in whatever chat is open, and its own bubble scrolling past must not cut it off; the
    /// Stop bar, Esc and the bubble's pause button are its controls (§4.12 "Stop").
    func stopIfPlaying(messageID: UUID) {
        guard source == .bubble(messageID) else { return }
        stop()
    }

    /// How far into `messageID` playback is, or nil when this message is not the one playing. The
    /// voice row shows the elapsed time while it plays and the full duration otherwise — for a note
    /// that auto-played on arrival as much as for one the row started.
    func elapsed(for messageID: UUID) -> TimeInterval? {
        guard currentMessageID == messageID else { return nil }
        return currentTime
    }

    func isPlaying(messageID: UUID) -> Bool {
        currentMessageID == messageID && isPlaying
    }

    // MARK: Internals

    @discardableResult
    private func start(data: Data, source newSource: Source, messageID: UUID?, contactID: String) -> (any Error)? {
        stop()
        onWillPlay?()
        do {
            let newPlayer = try TaoAudioPlayers.make(data: data)
            newPlayer.currentDevice = outputDeviceID
            newPlayer.prepareToPlay()
            guard newPlayer.play() else { return nil }
            player = newPlayer
            // Spec §7.1 rule 3: every `@Published` is assigned only when it differs — the same shape
            // the iOS twin uses. `stop()` above has just cleared them, so most of these do differ;
            // the iOS walkie's auto-plays really do leave `currentMessageID` nil every time, and
            // `currentTime` is already 0.
            if source != newSource { source = newSource }
            if currentMessageID != messageID { currentMessageID = messageID }
            if currentContactID != contactID { currentContactID = contactID }
            if duration != newPlayer.duration { duration = newPlayer.duration }
            if currentTime != 0 { currentTime = 0 }
            setPlaying(true)
            startTicker(newPlayer)
            return nil
        } catch {
            // Kept: a file that will not open is silent, not an error toast (M-AUD-01 PRESERVE).
            // The caller decides whether it has a diagnostic to write.
            stop()
            return error
        }
    }

    private func resume(_ player: any TaoAudioPlayer) {
        guard player.play() else { return }
        setPlaying(true)
        startTicker(player)
    }

    private func startTicker(_ playing: any TaoAudioPlayer) {
        stopTicker()
        ticker = Task { [weak self, weak playing] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(TaoAudioPlaybackController.tickInterval * 1_000_000_000))
                guard !Task.isCancelled, let self, let playing else { return }
                // The identity guard of the kept poll: a player that was replaced must not be able to
                // stop its successor.
                guard self.player === playing else { return }
                if playing.isPlaying {
                    self.setCurrentTime(playing.currentTime)
                } else {
                    self.stop()
                    return
                }
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    /// Spec §7.1 rule 3: every `@Published` is assigned only when it differs. The ticker runs at
    /// 10 Hz, so this is also what keeps a paused player from republishing the same second.
    private func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
    }

    private func setCurrentTime(_ time: TimeInterval) {
        guard currentTime != time else { return }
        currentTime = time
    }
}
