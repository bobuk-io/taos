//
//  TaoPresentationLogic.swift
//  TaoS
//
//  The pure presentation helpers of the macOS target. Its twin is
//  TaoSiOS/TaoIOSPresentationLogic.swift: the same code with the `TaoIOS` prefix, kept identical by
//  `$SP/tools/twin-check.sh`. Only `TaoLargeTextPreview` (the macOS-only large-text fallback) exists
//  here and not there.
//
//  Everything in this file is `nonisolated`, value in / value out, and unit-tested from TaoSTests —
//  which is why none of it lives in a view.
//

import CoreGraphics
import CryptoKit
import Foundation

/// Row membership for a bot keyboard (design-spec §4.8.8). Rows hold equal-width buttons: at most 3
/// per row for text titles, at most 6 when every title in the row is a single grapheme (so ⚀…⚅ fit
/// on one row). A row whose widest title would truncate at equal width is split until it fits, with
/// a minimum of one button per row. At accessibility Dynamic Type sizes every button gets its own row.
nonisolated enum TaoKeyboardRows {
    static let textRowLimit = 3
    static let compactRowLimit = 6

    /// `isTruncated(title, buttonsInRow)` answers whether that title would truncate when the row is
    /// split into that many equal columns; the caller measures, this decides.
    nonisolated static func rows(
        for titles: [String],
        accessibilityLayout: Bool,
        isTruncated: (_ title: String, _ buttonsInRow: Int) -> Bool
    ) -> [Range<Int>] {
        guard !titles.isEmpty else { return [] }
        if accessibilityLayout {
            return titles.indices.map { $0..<($0 + 1) }
        }
        var rows: [Range<Int>] = []
        var start = 0
        while start < titles.count {
            var count = capacity(of: titles, from: start)
            while count > 1, titles[start..<(start + count)].contains(where: { isTruncated($0, count) }) {
                count -= 1
            }
            rows.append(start..<(start + count))
            start += count
        }
        return rows
    }

    /// Six when the next six titles are all single graphemes, otherwise three — capped by what is left.
    nonisolated private static func capacity(of titles: [String], from start: Int) -> Int {
        let remaining = titles.count - start
        let compact = min(compactRowLimit, remaining)
        if titles[start..<(start + compact)].allSatisfy(isSingleGrapheme) {
            return compact
        }
        return min(textRowLimit, remaining)
    }

    nonisolated private static func isSingleGrapheme(_ title: String) -> Bool {
        title.count == 1
    }
}

/// Jumbo emoji (design-spec §4.9): a message of one to three emoji grapheme clusters and nothing
/// else renders without a bubble background at 48 pt (40 on the Mac). Anything else returns nil.
nonisolated enum TaoEmoji {
    static let maximumJumboCount = 3

    nonisolated static func jumboCount(_ text: String) -> Int? {
        // Every bubble asks on every body pass: a long message must be rejected without trimming
        // and copying the whole text first.
        guard text.utf8.count <= 64 * (maximumJumboCount + 1) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let characters = Array(trimmed.prefix(maximumJumboCount + 1))
        guard characters.count <= maximumJumboCount else { return nil }
        guard characters.allSatisfy(isEmoji) else { return nil }
        return characters.count
    }

    /// A single scalar counts only with emoji *presentation* (so "1", "#" and "©" are text); a
    /// multi-scalar cluster counts when any scalar is an emoji (keycaps, flags, ZWJ families).
    nonisolated private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }
        if scalars.count > 1 {
            return scalars.contains { $0.properties.isEmoji }
        }
        return first.properties.isEmojiPresentation
    }
}

/// The chat header status line (design-spec §4.7.2, §4.21). First match wins; a person with nothing
/// to say about the connection has no status line at all, so the name is vertically centred.
nonisolated enum TaoChatStatus: Equatable {
    case offline
    case reconnecting(seconds: Int)
    case updating
    case typing
    /// docs/protocol.md "Account trust": one of the broker's server-trusted bots — the bot words with
    /// 🤖 before them ("🤖 Bot · online"). Never in place of a connection state or typing.
    case serverBot(online: Bool)
    case botOnline
    case bot

    /// `reconnectIn` is only ever non-nil where the client publishes a countdown; elsewhere an
    /// offline client simply reads "Offline".
    nonisolated static func resolve(
        isOnline: Bool,
        isSyncing: Bool,
        reconnectIn: Int?,
        isTyping: Bool,
        isBot: Bool,
        isBotOnline: Bool,
        isServerTrusted: Bool = false
    ) -> TaoChatStatus? {
        if !isOnline {
            if let seconds = reconnectIn {
                return .reconnecting(seconds: seconds)
            }
            return .offline
        }
        if isSyncing {
            return .updating
        }
        if isTyping {
            return .typing
        }
        if isServerTrusted {
            return .serverBot(online: isBotOnline)
        }
        if isBot {
            return isBotOnline ? .botOnline : .bot
        }
        return nil
    }

    /// The connection words of §4.21; nothing else in the app names a connection state.
    var text: String {
        switch self {
        case .offline:
            return String(localized: "Offline", comment: "Chat header status: the client is not connected")
        case .reconnecting(let seconds):
            return String(
                localized: "Reconnecting in \(seconds)s",
                comment: "Chat header status: countdown until the next connection attempt"
            )
        case .updating:
            return String(localized: "Updating…", comment: "Chat header status: the startup sync is running")
        case .typing:
            return String(localized: "typing…", comment: "Chat header status: the other side is typing")
        case .serverBot(let online):
            return TaoServerTrustText.marked((online ? TaoChatStatus.botOnline : TaoChatStatus.bot).text)
        case .botOnline:
            return String(localized: "Bot · online", comment: "Chat header status: a bot that answers right now")
        case .bot:
            return String(localized: "Bot", comment: "Chat header status: a bot")
        }
    }

    /// Only "typing…" is drawn in the accent colour; the rest is secondary text.
    var isAccent: Bool {
        self == .typing
    }
}

/// Deterministic waveform bars for a voice message (design-spec §4.9, §10.8). The same audio always
/// draws the same shape, on both platforms and across launches, without decoding the audio.
nonisolated enum TaoWaveform {
    static let minimumBar = 0.25
    static let hashedPrefix = 65_536

    nonisolated static func bars(seed: Data, count: Int = 30) -> [Double] {
        guard count > 0 else { return [] }
        var digest = Array(SHA256.hash(data: seed.prefix(hashedPrefix)))
        var bars: [Double] = []
        bars.reserveCapacity(count)
        var index = 0
        while bars.count < count {
            if index >= digest.count {
                digest = Array(SHA256.hash(data: Data(digest)))
                index = 0
            }
            bars.append(minimumBar + Double(digest[index]) / 255 * (1 - minimumBar))
            index += 1
        }
        return bars
    }
}

/// The delivery glyph of my own bubbles (design-spec §4.8.4). Pending wins over read, as today, and
/// the words stay "Sending..." / "Sent" / "Read" (M-BUB-03, I-BUB-02 PRESERVE).
nonisolated enum TaoDeliveryState: Equatable {
    case pending
    case sent
    case read

    /// Incoming messages never show a glyph; callers build this only for their own messages, and an
    /// incoming one resolves to `.sent` whatever the other two flags say, so nothing ever claims a
    /// receipt — or an outbound send — that does not exist.
    init(isOutgoing: Bool, isPending: Bool, isRead: Bool) {
        guard isOutgoing else {
            self = .sent
            return
        }
        if isPending {
            self = .pending
        } else if isRead {
            self = .read
        } else {
            self = .sent
        }
    }

    var label: String {
        switch self {
        case .pending:
            return String(localized: "Sending...", comment: "Delivery state of a message being sent")
        case .sent:
            return String(localized: "Sent", comment: "Delivery state of a message that reached the server")
        case .read:
            return String(localized: "Read", comment: "Delivery state of a message the peer has read")
        }
    }
}

/// What the timeline knows about its scroll position (design-spec §4.7.6). Built from a scroll
/// geometry once per change; `Equatable` so the geometry observer only fires on a real change.
nonisolated struct TaoScrollMetrics: Equatable {
    let contentHeight: CGFloat
    let offsetY: CGFloat
    let containerHeight: CGFloat
    let bottomInset: CGFloat

    init(contentHeight: CGFloat, offsetY: CGFloat, containerHeight: CGFloat, bottomInset: CGFloat) {
        self.contentHeight = contentHeight
        self.offsetY = offsetY
        self.containerHeight = containerHeight
        self.bottomInset = bottomInset
    }

    /// Content that fits gives a negative distance, which counts as "at the bottom".
    var distanceToBottom: CGFloat {
        contentHeight + bottomInset - containerHeight - offsetY
    }

    /// Thresholds at the call sites: 96 on the Mac, 64 on iOS (the kept values).
    func isNearBottom(threshold: CGFloat) -> Bool {
        distanceToBottom <= threshold
    }
}

/// The segmented indicator of the pinned-message bar (design-spec §4.7.4): at most four segments,
/// and with more pins than segments the highlighted one shows the pin's proportional position.
nonisolated enum TaoPinnedBarIndicator {
    static let maximumSegments = 4

    nonisolated static func segments(count: Int) -> Int {
        max(0, min(count, maximumSegments))
    }

    nonisolated static func highlighted(index: Int, count: Int) -> Int {
        let total = segments(count: count)
        guard total > 0 else { return 0 }
        let clamped = max(0, min(index, max(0, count - 1)))
        if count <= maximumSegments {
            return min(clamped, total - 1)
        }
        return min(total - 1, clamped * maximumSegments / count)
    }
}

/// The voice-recording state machine (gap G-26, design-spec §4.10), platform-neutral so the two
/// composers cannot drift apart. It owns the race fix: a release or a cancel that arrives while the
/// recorder is still preparing is remembered and applied the moment the recorder starts, so no
/// recording ever keeps running unseen.
nonisolated struct TaoRecordingGate: Equatable {
    /// How the recording was started: by holding the mic (or ⌘R), or by the accessibility toggle.
    enum Mode: Equatable {
        case hold
        case toggled
    }

    enum PendingStop: Equatable {
        case release
        case cancel
    }

    enum Phase: Equatable {
        case idle
        case preparing(mode: Mode, pendingStop: PendingStop?)
        case recording(startedAt: Date, mode: Mode)
    }

    enum Event {
        case press
        case release
        case cancel
        case toggle
        case recorderStarted(Date)
        case recorderFailed
        case appResignedActive
    }

    enum Effect: Equatable {
        case startRecorder
        case stopAndSend
        case stopAndDiscard(tooShort: Bool)
        case showHint(String)
    }

    /// A release less than this after the recorder actually started discards the clip, so a stray
    /// tap never sends an empty voice note.
    static let minimumDuration: TimeInterval = 0.5

    /// Shown in the recording bar after a hold that was too short to send.
    static var tooShortHint: String {
        String(localized: "Hold to record", comment: "Recording bar hint after a tap too short to send")
    }

    private(set) var phase: Phase = .idle

    init() {}

    mutating func handle(_ event: Event, now: Date) -> [Effect] {
        switch (event, phase) {
        case (.press, .idle):
            phase = .preparing(mode: .hold, pendingStop: nil)
            return [.startRecorder]

        case (.toggle, .idle):
            phase = .preparing(mode: .toggled, pendingStop: nil)
            return [.startRecorder]

        // A toggle during preparation keeps the recording alive and makes it a toggled one, even if
        // the finger already lifted (VoiceOver and Voice Control both arrive this way).
        case (.toggle, .preparing):
            phase = .preparing(mode: .toggled, pendingStop: nil)
            return []

        case (.toggle, .recording):
            phase = .idle
            return [.stopAndSend]

        case (.release, .preparing(let mode, let pendingStop)):
            guard mode == .hold, pendingStop == nil else { return [] }
            phase = .preparing(mode: mode, pendingStop: .release)
            return []

        case (.cancel, .preparing(let mode, _)):
            phase = .preparing(mode: mode, pendingStop: .cancel)
            return []

        case (.release, .recording(let startedAt, let mode)):
            guard mode == .hold else { return [] }
            phase = .idle
            if now.timeIntervalSince(startedAt) < TaoRecordingGate.minimumDuration {
                return [.stopAndDiscard(tooShort: true), .showHint(TaoRecordingGate.tooShortHint)]
            }
            return [.stopAndSend]

        case (.cancel, .recording):
            phase = .idle
            return [.stopAndDiscard(tooShort: false)]

        case (.recorderStarted(let startedAt), .preparing(let mode, let pendingStop)):
            switch pendingStop {
            case .release:
                phase = .idle
                return [.stopAndDiscard(tooShort: true), .showHint(TaoRecordingGate.tooShortHint)]
            case .cancel:
                phase = .idle
                return [.stopAndDiscard(tooShort: false)]
            case nil:
                phase = .recording(startedAt: startedAt, mode: mode)
                return []
            }

        case (.recorderFailed, .preparing):
            phase = .idle
            return []

        // Losing the key window (app switch, permission alert) makes a hold unobservable, so it
        // becomes a toggled recording rather than running on with nobody holding it.
        case (.appResignedActive, .preparing(let mode, let pendingStop)):
            guard mode == .hold, pendingStop == nil else { return [] }
            phase = .preparing(mode: .toggled, pendingStop: nil)
            return []

        case (.appResignedActive, .recording(let startedAt, let mode)):
            guard mode == .hold else { return [] }
            phase = .recording(startedAt: startedAt, mode: .toggled)
            return []

        default:
            return []
        }
    }
}

/// Reaction chip order (design-spec §4.13, UX-25): count descending, then the quick-set order, then
/// the emoji itself — so two chips with the same count never swap places between launches.
nonisolated enum TaoReactionOrder {
    nonisolated static func sorted(_ counts: [String: Int], quickSet: [String]) -> [String] {
        let rank = Dictionary(
            quickSet.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        return counts.keys.sorted { lhs, rhs in
            let left = counts[lhs] ?? 0
            let right = counts[rhs] ?? 0
            if left != right {
                return left > right
            }
            let leftRank = rank[lhs] ?? Int.max
            let rightRank = rank[rhs] ?? Int.max
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs < rhs
        }
    }
}

/// Chat list order (gaps G-01, G-04, G-34; design-spec §4.3): chat-pinned contacts most recently
/// pinned first, then contacts with messages by last activity, then the rest by display name. Every
/// contact appears exactly once, and the result is a pure function of its inputs.
nonisolated enum TaoChatListOrder {
    nonisolated static func order(
        ids: [String],
        pinnedNewestFirst: [String],
        lastActivity: [String: Date],
        names: [String: String]
    ) -> [String] {
        let known = Set(ids)
        var pinned: [String] = []
        var placed = Set<String>()
        for id in pinnedNewestFirst where known.contains(id) && !placed.contains(id) {
            pinned.append(id)
            placed.insert(id)
        }
        let rest = ids.filter { !placed.contains($0) }
        let active = rest
            .filter { lastActivity[$0] != nil }
            .sorted { lhs, rhs in
                let left = lastActivity[lhs] ?? .distantPast
                let right = lastActivity[rhs] ?? .distantPast
                if left != right {
                    return left > right
                }
                return isNameOrdered(lhs, before: rhs, names: names)
            }
        let quiet = rest
            .filter { lastActivity[$0] == nil }
            .sorted { isNameOrdered($0, before: $1, names: names) }
        return pinned + active + quiet
    }

    nonisolated private static func isNameOrdered(
        _ lhs: String,
        before rhs: String,
        names: [String: String]
    ) -> Bool {
        let left = names[lhs] ?? lhs
        let right = names[rhs] ?? rhs
        let order = left.localizedStandardCompare(right)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return lhs < rhs
    }
}

/// A preview line is plain text. A markdown answer must not read "## Berlin today" in a chat row, in
/// the pinned bar or in a VoiceOver sentence, so the ATX heading markers of the first line are
/// dropped — and nothing else is rewritten: the text the bubble renders as markdown is untouched
/// (spec §4.3.1 "Button markup is stripped", because the preview already uses the *parsed* text).
///
/// Unified at S1: iOS had this rule in its chat row only, so the two platforms previewed the same
/// seeded message with different words, and both pinned bars showed the raw "## " (requests-ios.md,
/// I1 → S1 item 1).
nonisolated enum TaoPreviewText {
    nonisolated static func plain(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return trimmed }
        var rest = Substring(trimmed)
        while rest.first == "#" { rest = rest.dropFirst() }
        // "#hashtag" is not a heading: ATX headings need the space.
        guard rest.first == " " else { return trimmed }
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The macOS-only large-text fallback (design-spec §4.9, kept `TaoLargeMessageTextLimits`): a very
/// long message shows a preview cut at the last whitespace before the limit, so the cut never lands
/// inside a word. iOS has no fallback, as today, which is why this helper has no twin.
nonisolated enum TaoLargeTextPreview {
    nonisolated static func cut(_ text: String, limit: Int = 4_000) -> String {
        guard limit > 0 else { return "…" }
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        if let breakPoint = head.lastIndex(where: { $0.isWhitespace }) {
            let trimmed = head[head.startIndex..<breakPoint]
            if !trimmed.isEmpty {
                return String(trimmed) + "…"
            }
        }
        return String(head) + "…"
    }
}
