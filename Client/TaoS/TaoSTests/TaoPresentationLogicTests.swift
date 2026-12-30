//
//  TaoPresentationLogicTests.swift
//  TaoSTests
//
//  `TaoS/TaoPresentationLogic.swift` — the pure per-target helpers. Its iOS twin
//  (`TaoSiOS/TaoIOSPresentationLogic.swift`) is the same code with the `TaoIOS` prefix and is held
//  identical by `$SP/tools/twin-check.sh`, so these tests cover both platforms: iOS has no test
//  target, and the twin check is what makes that sound.
//

import CoreGraphics
import Foundation
import Testing
@testable import TaoS

struct TaoPresentationLogicTests {

    // MARK: - Bot keyboard rows (§4.8.8)

    /// Nothing truncates: the row calculator is then purely the 3 / 6 rule.
    private let fits: (String, Int) -> Bool = { _, _ in false }

    @Test func sixSingleGlyphButtonsShareOneRow() {
        let dice = ["⚀", "⚁", "⚂", "⚃", "⚄", "⚅"]

        #expect(TaoKeyboardRows.rows(for: dice, accessibilityLayout: false, isTruncated: fits) == [0..<6])
    }

    @Test func textButtonsGoThreeToARow() {
        let titles = ["Yes", "No", "Maybe"]

        #expect(TaoKeyboardRows.rows(for: titles, accessibilityLayout: false, isTruncated: fits) == [0..<3])
    }

    @Test func sevenTextButtonsFillThreeThreeOne() {
        let titles = ["One", "Two", "Three", "Four", "Five", "Six", "Seven"]

        #expect(TaoKeyboardRows.rows(for: titles, accessibilityLayout: false, isTruncated: fits)
                == [0..<3, 3..<6, 6..<7])
    }

    /// One long title in the run drops the whole row back to the text limit, because a row is only
    /// six wide when *every* title in it is a single grapheme.
    @Test func aMixedRunFallsBackToTheTextLimit() {
        let titles = ["⚀", "⚁", "Roll again", "⚂", "⚃"]

        #expect(TaoKeyboardRows.rows(for: titles, accessibilityLayout: false, isTruncated: fits)
                == [0..<3, 3..<5])
    }

    @Test func sevenDiceAreSixThenOne() {
        let dice = ["⚀", "⚁", "⚂", "⚃", "⚄", "⚅", "🎲"]

        #expect(TaoKeyboardRows.rows(for: dice, accessibilityLayout: false, isTruncated: fits) == [0..<6, 6..<7])
    }

    /// A row is split until nothing truncates — here anything wider than two columns clips.
    @Test func aTruncatingRowIsSplitUntilItFits() {
        let titles = ["Order pizza", "Order sushi", "Order salad", "Order soup"]
        let clipsAboveTwo: (String, Int) -> Bool = { _, buttons in buttons > 2 }

        #expect(TaoKeyboardRows.rows(for: titles, accessibilityLayout: false, isTruncated: clipsAboveTwo)
                == [0..<2, 2..<4])
    }

    /// The minimum is one per row: a title that clips even alone still gets its own row rather than
    /// an empty one (an infinite loop).
    @Test func aTitleThatAlwaysTruncatesStillGetsARow() {
        let titles = ["Something very long indeed", "Another"]
        let alwaysClips: (String, Int) -> Bool = { _, _ in true }

        #expect(TaoKeyboardRows.rows(for: titles, accessibilityLayout: false, isTruncated: alwaysClips)
                == [0..<1, 1..<2])
    }

    @Test func accessibilitySizesPutOneButtonPerRow() {
        let dice = ["⚀", "⚁", "⚂", "⚃", "⚄", "⚅"]

        #expect(TaoKeyboardRows.rows(for: dice, accessibilityLayout: true, isTruncated: fits)
                == [0..<1, 1..<2, 2..<3, 3..<4, 4..<5, 5..<6])
    }

    @Test func noButtonsMeansNoRows() {
        #expect(TaoKeyboardRows.rows(for: [], accessibilityLayout: false, isTruncated: fits).isEmpty)
        #expect(TaoKeyboardRows.rows(for: [], accessibilityLayout: true, isTruncated: fits).isEmpty)
    }

    // MARK: - Jumbo emoji (§4.9)

    @Test func oneToThreeEmojiAreJumbo() {
        #expect(TaoEmoji.jumboCount("👍") == 1)
        #expect(TaoEmoji.jumboCount("👍❤️") == 2)
        #expect(TaoEmoji.jumboCount("👍❤️🎉") == 3)
        // Surrounding whitespace does not disqualify a message.
        #expect(TaoEmoji.jumboCount("  🎉  ") == 1)
        // A ZWJ family and a flag are each one grapheme cluster.
        #expect(TaoEmoji.jumboCount("👩‍👩‍👧‍👦") == 1)
        #expect(TaoEmoji.jumboCount("🇬🇧🇷🇺") == 2)
    }

    @Test func anythingElseIsNotJumbo() {
        #expect(TaoEmoji.jumboCount("👍👍👍👍") == nil)
        #expect(TaoEmoji.jumboCount("👍 nice") == nil)
        #expect(TaoEmoji.jumboCount("nice") == nil)
        #expect(TaoEmoji.jumboCount("") == nil)
        #expect(TaoEmoji.jumboCount("   ") == nil)
        // Digits and punctuation carry emoji properties but not emoji presentation.
        #expect(TaoEmoji.jumboCount("123") == nil)
        #expect(TaoEmoji.jumboCount("#") == nil)
        // A keycap, however, is a real emoji cluster.
        #expect(TaoEmoji.jumboCount("1️⃣") == 1)
    }

    // MARK: - Chat status (§4.7.2)

    @Test func statusResolutionFollowsTheSpecOrder() {
        // 1. offline wins over everything, including typing and syncing.
        #expect(TaoChatStatus.resolve(
            isOnline: false, isSyncing: true, reconnectIn: nil,
            isTyping: true, isBot: true, isBotOnline: true
        ) == .offline)

        // …and shows the countdown where the client publishes one.
        #expect(TaoChatStatus.resolve(
            isOnline: false, isSyncing: false, reconnectIn: 8,
            isTyping: false, isBot: false, isBotOnline: false
        ) == .reconnecting(seconds: 8))

        // 2. syncing wins over typing.
        #expect(TaoChatStatus.resolve(
            isOnline: true, isSyncing: true, reconnectIn: nil,
            isTyping: true, isBot: true, isBotOnline: true
        ) == .updating)

        // 3. typing wins over the bot lines.
        #expect(TaoChatStatus.resolve(
            isOnline: true, isSyncing: false, reconnectIn: nil,
            isTyping: true, isBot: true, isBotOnline: true
        ) == .typing)

        // 4./5. bot presence.
        #expect(TaoChatStatus.resolve(
            isOnline: true, isSyncing: false, reconnectIn: nil,
            isTyping: false, isBot: true, isBotOnline: true
        ) == .botOnline)
        #expect(TaoChatStatus.resolve(
            isOnline: true, isSyncing: false, reconnectIn: nil,
            isTyping: false, isBot: true, isBotOnline: false
        ) == .bot)

        // 6. a person with a healthy connection has no status line at all (G-12 is out of scope).
        #expect(TaoChatStatus.resolve(
            isOnline: true, isSyncing: false, reconnectIn: nil,
            isTyping: false, isBot: false, isBotOnline: true
        ) == nil)
    }

    @Test func statusWordsAreTheConnectionVocabulary() {
        #expect(TaoChatStatus.offline.text == "Offline")
        #expect(TaoChatStatus.reconnecting(seconds: 8).text == "Reconnecting in 8s")
        #expect(TaoChatStatus.updating.text == "Updating…")
        #expect(TaoChatStatus.typing.text == "typing…")
        #expect(TaoChatStatus.botOnline.text == "Bot · online")
        #expect(TaoChatStatus.bot.text == "Bot")
    }

    @Test func onlyTypingIsDrawnInTheAccentColour() {
        #expect(TaoChatStatus.typing.isAccent)
        for status in [TaoChatStatus.offline, .reconnecting(seconds: 3), .updating, .botOnline, .bot] {
            #expect(!status.isAccent)
        }
    }

    // MARK: - Waveform (§4.9)

    @Test func waveformBarsAreDeterministicAndInRange() {
        let seed = Data("a voice message".utf8)
        let first = TaoWaveform.bars(seed: seed)
        let again = TaoWaveform.bars(seed: seed)

        #expect(first == again)
        #expect(first.count == 30)
        #expect(first.allSatisfy { $0 >= 0.25 && $0 <= 1.0 })
        #expect(Set(first).count > 1)
    }

    @Test func differentAudioDrawsADifferentShape() {
        let first = TaoWaveform.bars(seed: Data("one".utf8))
        let second = TaoWaveform.bars(seed: Data("two".utf8))

        #expect(first != second)
    }

    @Test func onlyTheFirstChunkOfAudioIsHashed() {
        // Two clips that share their first 64 KB hash the same, which is the point: the bars are
        // cheap and never decode the audio.
        let head = Data(repeating: 0x42, count: TaoWaveform.hashedPrefix)
        let first = TaoWaveform.bars(seed: head + Data(repeating: 0x01, count: 128))
        let second = TaoWaveform.bars(seed: head + Data(repeating: 0x02, count: 128))

        #expect(first == second)
    }

    @Test func anyBarCountIsFilled() {
        #expect(TaoWaveform.bars(seed: Data(), count: 0).isEmpty)
        #expect(TaoWaveform.bars(seed: Data(), count: 1).count == 1)
        // More bars than one SHA-256 digest provides: the generator re-hashes rather than repeating.
        let long = TaoWaveform.bars(seed: Data("long".utf8), count: 96)
        #expect(long.count == 96)
        #expect(long.allSatisfy { $0 >= 0.25 && $0 <= 1.0 })
        #expect(Array(long.prefix(32)) != Array(long.dropFirst(32).prefix(32)))
    }

    // MARK: - Delivery state (§4.8.4)

    @Test func pendingWinsOverRead() {
        #expect(TaoDeliveryState(isOutgoing: true, isPending: true, isRead: true) == .pending)
        #expect(TaoDeliveryState(isOutgoing: true, isPending: false, isRead: true) == .read)
        #expect(TaoDeliveryState(isOutgoing: true, isPending: false, isRead: false) == .sent)
    }

    @Test func anIncomingMessageNeverClaimsAReceipt() {
        // Every combination of the other two flags: an incoming message has no receipt to show and
        // nothing of ours in flight, so it can only ever read "Sent".
        #expect(TaoDeliveryState(isOutgoing: false, isPending: false, isRead: true) == .sent)
        #expect(TaoDeliveryState(isOutgoing: false, isPending: false, isRead: false) == .sent)
        #expect(TaoDeliveryState(isOutgoing: false, isPending: true, isRead: false) == .sent)
        #expect(TaoDeliveryState(isOutgoing: false, isPending: true, isRead: true) == .sent)
    }

    @Test func deliveryLabelsAreTheKeptWords() {
        #expect(TaoDeliveryState.pending.label == "Sending...")
        #expect(TaoDeliveryState.sent.label == "Sent")
        #expect(TaoDeliveryState.read.label == "Read")
    }

    // MARK: - Scroll metrics (§4.7.6)

    @Test func distanceToBottomCountsTheBottomInset() {
        let metrics = TaoScrollMetrics(
            contentHeight: 2000, offsetY: 1400, containerHeight: 600, bottomInset: 80
        )

        #expect(metrics.distanceToBottom == 80)
        #expect(metrics.isNearBottom(threshold: 96))
        #expect(!metrics.isNearBottom(threshold: 64))
    }

    @Test func contentThatFitsCountsAsAtTheBottom() {
        let metrics = TaoScrollMetrics(
            contentHeight: 200, offsetY: 0, containerHeight: 600, bottomInset: 0
        )

        #expect(metrics.distanceToBottom < 0)
        #expect(metrics.isNearBottom(threshold: 0))
    }

    @Test func scrolledFarUpIsNotNearTheBottom() {
        let metrics = TaoScrollMetrics(
            contentHeight: 5000, offsetY: 100, containerHeight: 600, bottomInset: 0
        )

        #expect(metrics.distanceToBottom == 4300)
        #expect(!metrics.isNearBottom(threshold: 96))
    }

    // MARK: - Pinned-bar indicator (§4.7.4)

    @Test func upToFourPinsGetOneSegmentEach() {
        #expect(TaoPinnedBarIndicator.segments(count: 0) == 0)
        #expect(TaoPinnedBarIndicator.segments(count: 1) == 1)
        #expect(TaoPinnedBarIndicator.segments(count: 4) == 4)
        #expect(TaoPinnedBarIndicator.segments(count: 9) == 4)

        for index in 0..<4 {
            #expect(TaoPinnedBarIndicator.highlighted(index: index, count: 4) == index)
        }
        #expect(TaoPinnedBarIndicator.highlighted(index: 2, count: 3) == 2)
    }

    @Test func moreThanFourPinsShowAProportionalPosition() {
        // 8 pins over 4 segments: two pins per segment.
        #expect(TaoPinnedBarIndicator.highlighted(index: 0, count: 8) == 0)
        #expect(TaoPinnedBarIndicator.highlighted(index: 1, count: 8) == 0)
        #expect(TaoPinnedBarIndicator.highlighted(index: 2, count: 8) == 1)
        #expect(TaoPinnedBarIndicator.highlighted(index: 7, count: 8) == 3)
        #expect(TaoPinnedBarIndicator.highlighted(index: 4, count: 9) == 1)
    }

    @Test func anOutOfRangeIndexIsClamped() {
        #expect(TaoPinnedBarIndicator.highlighted(index: -3, count: 3) == 0)
        #expect(TaoPinnedBarIndicator.highlighted(index: 99, count: 3) == 2)
        #expect(TaoPinnedBarIndicator.highlighted(index: 99, count: 12) == 3)
        #expect(TaoPinnedBarIndicator.highlighted(index: 0, count: 0) == 0)
    }

    // MARK: - Recording gate (G-26, §4.10)

    private static let start = Date(timeIntervalSince1970: 1_773_324_300)

    @Test func aHoldLongEnoughSends() {
        var gate = TaoRecordingGate()

        #expect(gate.handle(.press, now: Self.start) == [.startRecorder])
        #expect(gate.phase == .preparing(mode: .hold, pendingStop: nil))
        #expect(gate.handle(.recorderStarted(Self.start), now: Self.start).isEmpty)
        #expect(gate.phase == .recording(startedAt: Self.start, mode: .hold))
        #expect(gate.handle(.release, now: Self.start.addingTimeInterval(3)) == [.stopAndSend])
        #expect(gate.phase == .idle)
    }

    @Test func aHoldShorterThanHalfASecondIsDiscardedWithAHint() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)
        _ = gate.handle(.recorderStarted(Self.start), now: Self.start)

        let effects = gate.handle(.release, now: Self.start.addingTimeInterval(0.4))

        #expect(effects == [.stopAndDiscard(tooShort: true), .showHint(TaoRecordingGate.tooShortHint)])
        #expect(gate.phase == .idle)
        // Exactly the minimum counts as long enough.
        var second = TaoRecordingGate()
        _ = second.handle(.press, now: Self.start)
        _ = second.handle(.recorderStarted(Self.start), now: Self.start)
        #expect(second.handle(.release, now: Self.start.addingTimeInterval(TaoRecordingGate.minimumDuration))
                == [.stopAndSend])
    }

    /// The race G-26 names: the finger lifts while the recorder is still starting (a permission
    /// prompt, a slow session). Nothing may keep recording unseen.
    @Test func aReleaseDuringPreparationDiscardsAsSoonAsTheRecorderStarts() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)

        #expect(gate.handle(.release, now: Self.start.addingTimeInterval(0.1)).isEmpty)
        #expect(gate.phase == .preparing(mode: .hold, pendingStop: .release))

        let later = Self.start.addingTimeInterval(2)
        #expect(gate.handle(.recorderStarted(later), now: later)
                == [.stopAndDiscard(tooShort: true), .showHint(TaoRecordingGate.tooShortHint)])
        #expect(gate.phase == .idle)
    }

    @Test func aCancelDuringPreparationDiscardsWithoutTheHint() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)
        _ = gate.handle(.cancel, now: Self.start.addingTimeInterval(0.1))

        #expect(gate.phase == .preparing(mode: .hold, pendingStop: .cancel))

        let later = Self.start.addingTimeInterval(2)
        #expect(gate.handle(.recorderStarted(later), now: later) == [.stopAndDiscard(tooShort: false)])
        #expect(gate.phase == .idle)
    }

    @Test func cancellingWhileRecordingThrowsTheClipAway() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)
        _ = gate.handle(.recorderStarted(Self.start), now: Self.start)

        #expect(gate.handle(.cancel, now: Self.start.addingTimeInterval(4)) == [.stopAndDiscard(tooShort: false)])
        #expect(gate.phase == .idle)
    }

    @Test func theAccessibilityToggleStartsAndStops() {
        var gate = TaoRecordingGate()

        #expect(gate.handle(.toggle, now: Self.start) == [.startRecorder])
        #expect(gate.phase == .preparing(mode: .toggled, pendingStop: nil))
        _ = gate.handle(.recorderStarted(Self.start), now: Self.start)
        #expect(gate.phase == .recording(startedAt: Self.start, mode: .toggled))

        // A release is meaningless in the toggled state: only a second toggle (or Send) stops it.
        #expect(gate.handle(.release, now: Self.start.addingTimeInterval(1)).isEmpty)
        #expect(gate.phase == .recording(startedAt: Self.start, mode: .toggled))

        // Even a very short toggled recording sends: the user asked for it explicitly.
        #expect(gate.handle(.toggle, now: Self.start.addingTimeInterval(0.2)) == [.stopAndSend])
        #expect(gate.phase == .idle)
    }

    @Test func aToggleDuringPreparationStaysToggled() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)
        _ = gate.handle(.release, now: Self.start.addingTimeInterval(0.05))

        #expect(gate.handle(.toggle, now: Self.start.addingTimeInterval(0.1)).isEmpty)
        #expect(gate.phase == .preparing(mode: .toggled, pendingStop: nil))

        let later = Self.start.addingTimeInterval(1)
        #expect(gate.handle(.recorderStarted(later), now: later).isEmpty)
        #expect(gate.phase == .recording(startedAt: later, mode: .toggled))
    }

    /// The app loses key while a mic is held (app switch, permission alert): the hold cannot be
    /// observed any more, so it becomes a toggled recording instead of running on unnoticed.
    @Test func resigningActiveTurnsAHoldIntoAToggledRecording() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)
        _ = gate.handle(.recorderStarted(Self.start), now: Self.start)

        #expect(gate.handle(.appResignedActive, now: Self.start.addingTimeInterval(1)).isEmpty)
        #expect(gate.phase == .recording(startedAt: Self.start, mode: .toggled))
        #expect(gate.handle(.release, now: Self.start.addingTimeInterval(2)).isEmpty)
        #expect(gate.handle(.toggle, now: Self.start.addingTimeInterval(3)) == [.stopAndSend])
    }

    @Test func resigningActiveDuringPreparationAlsoToggles() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)

        #expect(gate.handle(.appResignedActive, now: Self.start.addingTimeInterval(0.1)).isEmpty)
        #expect(gate.phase == .preparing(mode: .toggled, pendingStop: nil))
    }

    @Test func aRecorderThatFailsToStartLeavesTheGateIdle() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)

        #expect(gate.handle(.recorderFailed, now: Self.start.addingTimeInterval(0.2)).isEmpty)
        #expect(gate.phase == .idle)
        // And a stray release afterwards does nothing at all.
        #expect(gate.handle(.release, now: Self.start.addingTimeInterval(0.3)).isEmpty)
        #expect(gate.phase == .idle)
    }

    @Test func strayEventsInTheIdleStateDoNothing() {
        var gate = TaoRecordingGate()

        #expect(gate.handle(.release, now: Self.start).isEmpty)
        #expect(gate.handle(.cancel, now: Self.start).isEmpty)
        #expect(gate.handle(.appResignedActive, now: Self.start).isEmpty)
        #expect(gate.handle(.recorderStarted(Self.start), now: Self.start).isEmpty)
        #expect(gate.phase == .idle)
    }

    @Test func aSecondPressWhileRecordingIsIgnored() {
        var gate = TaoRecordingGate()
        _ = gate.handle(.press, now: Self.start)
        _ = gate.handle(.recorderStarted(Self.start), now: Self.start)

        #expect(gate.handle(.press, now: Self.start.addingTimeInterval(1)).isEmpty)
        #expect(gate.phase == .recording(startedAt: Self.start, mode: .hold))
    }

    // MARK: - Reaction order (§4.13)

    private static let quickSet = ["👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏"]

    @Test func chipsAreOrderedByCountThenByTheQuickSet() {
        let counts = ["🎉": 1, "👍": 3, "❤️": 3, "🙏": 2]

        #expect(TaoReactionOrder.sorted(counts, quickSet: Self.quickSet) == ["👍", "❤️", "🙏", "🎉"])
    }

    @Test func emojiOutsideTheQuickSetComeLastAndSortByString() {
        let counts = ["🦄": 2, "🐙": 2, "👍": 2]
        let order = TaoReactionOrder.sorted(counts, quickSet: Self.quickSet)

        #expect(order.first == "👍")
        #expect(Set(order.dropFirst()) == ["🦄", "🐙"])
        #expect(order.dropFirst().sorted() == Array(order.dropFirst()))
    }

    @Test func theOrderIsStableAndTotal() {
        let counts = ["👍": 1, "❤️": 1, "😂": 1, "🎉": 1]
        let first = TaoReactionOrder.sorted(counts, quickSet: Self.quickSet)

        #expect(first == ["👍", "❤️", "😂", "🎉"])
        #expect(TaoReactionOrder.sorted(counts, quickSet: Self.quickSet) == first)
        #expect(TaoReactionOrder.sorted([:], quickSet: Self.quickSet).isEmpty)
        // A malformed quick set (a repeated emoji) must not trap.
        #expect(TaoReactionOrder.sorted(counts, quickSet: ["👍", "👍", "❤️"]).count == 4)
    }

    // MARK: - Chat list order (G-01, G-04, G-34)

    @Test func pinnedChatsComeFirstMostRecentlyPinned() {
        let now = Date(timeIntervalSince1970: 1_773_324_300)
        let order = TaoChatListOrder.order(
            ids: ["mom", "dad", "weather", "pete"],
            pinnedNewestFirst: ["weather", "mom"],
            lastActivity: ["mom": now, "dad": now.addingTimeInterval(-60), "weather": now.addingTimeInterval(-600)],
            names: ["mom": "Mom", "dad": "Dad", "weather": "Weather", "pete": "Uncle Pete"]
        )

        #expect(order == ["weather", "mom", "dad", "pete"])
    }

    @Test func chatsWithMessagesOutrankChatsWithout() {
        let now = Date(timeIntervalSince1970: 1_773_324_300)
        let order = TaoChatListOrder.order(
            ids: ["pete", "translator", "mom", "dad"],
            pinnedNewestFirst: [],
            lastActivity: ["mom": now, "dad": now.addingTimeInterval(-3600)],
            names: ["mom": "Mom", "dad": "Dad", "pete": "Uncle Pete", "translator": "Translator"]
        )

        #expect(order == ["mom", "dad", "translator", "pete"])
    }

    @Test func silentChatsSortByDisplayName() {
        let order = TaoChatListOrder.order(
            ids: ["c", "a", "b"],
            pinnedNewestFirst: [],
            lastActivity: [:],
            names: ["a": "Zoe", "b": "anna", "c": "Émile"]
        )

        // `localizedStandardCompare`: case- and diacritic-aware, so "anna" < "Émile" < "Zoe".
        #expect(order == ["b", "c", "a"])
    }

    @Test func everyContactAppearsExactlyOnce() {
        let now = Date(timeIntervalSince1970: 1_773_324_300)
        let ids = ["mom", "dad", "weather", "pete", "translator"]
        let order = TaoChatListOrder.order(
            ids: ids,
            // A stale pin for a contact that is no longer in the roster must be ignored, and a
            // repeated pin must not duplicate a row.
            pinnedNewestFirst: ["ghost", "weather", "weather"],
            lastActivity: ["mom": now, "weather": now],
            names: [:]
        )

        #expect(order.count == ids.count)
        #expect(Set(order) == Set(ids))
        #expect(order.first == "weather")
    }

    @Test func equalTimestampsFallBackToTheName() {
        let now = Date(timeIntervalSince1970: 1_773_324_300)
        let order = TaoChatListOrder.order(
            ids: ["b", "a"],
            pinnedNewestFirst: [],
            lastActivity: ["a": now, "b": now],
            names: ["a": "Bob", "b": "Alice"]
        )

        #expect(order == ["b", "a"])
    }

    // MARK: - Large-text preview (macOS only, §4.9)

    @Test func aShortTextIsReturnedUnchanged() {
        #expect(TaoLargeTextPreview.cut("short") == "short")
        #expect(TaoLargeTextPreview.cut("") == "")
    }

    @Test func theCutLandsOnWhitespaceNotInsideAWord() {
        let text = String(repeating: "alpha beta ", count: 10)
        let preview = TaoLargeTextPreview.cut(text, limit: 24)

        #expect(preview.hasSuffix("…"))
        #expect(preview.count <= 25)
        #expect(preview == "alpha beta alpha beta…")
    }

    @Test func aTextWithoutWhitespaceIsCutAtTheLimit() {
        let text = String(repeating: "x", count: 100)
        let preview = TaoLargeTextPreview.cut(text, limit: 10)

        #expect(preview == String(repeating: "x", count: 10) + "…")
    }

    @Test func theDefaultLimitIsFourThousandCharacters() {
        let text = String(repeating: "word ", count: 2000)
        let preview = TaoLargeTextPreview.cut(text)

        #expect(preview.count <= 4001)
        #expect(preview.hasSuffix("…"))
        #expect(TaoLargeTextPreview.cut(String(repeating: "w", count: 4000)).count == 4000)
    }

    // MARK: - Preview text (§4.3.1, added at S1)

    /// A chat row, the pinned bar and the bubble's VoiceOver sentence all show plain text: a markdown
    /// answer must not read "## Berlin today" in any of them. Only the first line's ATX markers go.
    @Test func previewTextDropsTheHeadingMarkersOfTheFirstLine() {
        #expect(TaoPreviewText.plain("## Berlin today") == "Berlin today")
        #expect(TaoPreviewText.plain("# One") == "One")
        #expect(TaoPreviewText.plain("###### Six") == "Six")
        #expect(TaoPreviewText.plain("  \n## Berlin today\n\n- Morning") == "Berlin today\n\n- Morning")
    }

    /// Nothing else is rewritten — the text the bubble renders as markdown is untouched.
    @Test func previewTextLeavesEveryOtherShapeAlone() {
        #expect(TaoPreviewText.plain("#hashtag") == "#hashtag")
        #expect(TaoPreviewText.plain("###") == "###")
        #expect(TaoPreviewText.plain("See you at 7 — the tickets are in my bag")
            == "See you at 7 — the tickets are in my bag")
        #expect(TaoPreviewText.plain("**Berlin** 21°C") == "**Berlin** 21°C")
        #expect(TaoPreviewText.plain("a\n## not the first line") == "a\n## not the first line")
        #expect(TaoPreviewText.plain("   ") == "")
    }
}
