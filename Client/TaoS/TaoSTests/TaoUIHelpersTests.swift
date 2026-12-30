//
//  TaoUIHelpersTests.swift
//  TaoSTests
//
//  Shared design-system helpers (`TaoS/TaoUI.swift`) and the key fingerprint in `TaoCore.swift`.
//  Most helpers are nonisolated. The reading-position tests run on the main actor and include
//  a real hosted timeline that is scrolled, destroyed and recreated with and without new arrivals.
//
//  Date tests pin the **bucket** exactly and the formatted text loosely, because the wording comes
//  from ICU and changes with the OS: what this suite guarantees is that the right bucket is chosen
//  in every locale and that the text is non-empty and locale-appropriate.
//

import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import TaoS

struct TaoUIHelpersTests {

    @MainActor @Test(arguments: [CGFloat(860), 900, 1490, 1800])
    func sidebarBudgetLeavesRoomForBothDetailPanes(windowWidth: CGFloat) {
        let sidebar = TaoMacColumnLayout.sidebarMaximum(windowWidth: windowWidth, hasInspector: true)
        #expect(sidebar >= 240 && sidebar <= 380)
        #expect(sidebar + 8 + 1 + 2 * TaoMacColumnLayout.minimumPaneWidth <= windowWidth)
        #expect(TaoMacColumnLayout.sidebarMaximum(windowWidth: windowWidth, hasInspector: false) == 380)
    }

    @Test(arguments: [
        // wanted, detail, inspector
        (360, 1000, 360), (460, 1000, 460), (900, 1000, 520), (100, 1000, 300),
        (520, 700, 400), (360, 600, 300), (360, 480, 240), (360, 0, 0),
    ] as [(CGFloat, CGFloat, CGFloat)])
    func theInspectorNeverLeavesTheDetail(wanted: CGFloat, detail: CGFloat, inspector: CGFloat) {
        #expect(TaoMacColumnLayout.inspectorWidth(wanted: wanted, detailWidth: detail) == inspector)
    }

    @MainActor @Test(arguments: [0, 30])
    func timelineRestoresReadingPositionAfterViewRecreation(arrivingMessages: Int) async throws {
        let model = TaoClientModel()
        let contactID = "reading-fixture"
        model.debugInstallFixture(
            contacts: [.init("Reader", contactID)],
            messages: (0..<120).map { index in
                .init(contactID: contactID, text: "Message \(index)", isOutgoing: index.isMultiple(of: 2), secondsAgo: Double(120 - index) * 60)
            },
            unread: [:]
        )
        model.selectedContactID = contactID
        let contact = try #require(model.contacts.first)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func installTimeline() {
            window.contentView = NSHostingView(rootView: TaoTimeline(
                model: model, contact: contact, messages: model.messages(for: contactID)
            ).environmentObject(TaoPinActivity()))
            window.orderFront(nil)
        }
        func scrollView(in view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        /// A trackpad gesture of `distance` points towards older messages, the way a reader scrolls.
        /// Moving the clip view directly raced SwiftUI's own record of the offset whenever the main
        /// actor was busy with the other suites: its next update put the old offset back.
        func scrollUp(_ scrollView: NSScrollView, by distance: Double) async throws {
            func send(_ delta: Double, phase: Int64) {
                guard let event = CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                    wheel1: Int32(delta.rounded()), wheel2: 0, wheel3: 0
                ) else { return }
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: delta)
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: delta)
                guard let nsEvent = NSEvent(cgEvent: event) else { return }
                scrollView.scrollWheel(with: nsEvent)
            }
            // kCGScrollPhaseBegan, Changed … Changed, Ended.
            send(0, phase: 1)
            for _ in 0..<6 {
                try await Task.sleep(for: .milliseconds(16))
                send(distance / 6, phase: 2)
            }
            try await Task.sleep(for: .milliseconds(16))
            send(0, phase: 4)
        }
        /// Waits up to ten seconds, a frame at a time, for `condition`. Fixed pauses alone were too short
        /// when the machine also built iOS and Android (with every suite running at once):
        /// the gesture then came before the timeline was laid out and nothing moved.
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        func laidOut() -> Bool {
            guard let scroll = scrollView(in: window.contentView), let document = scroll.documentView else { return false }
            return document.frame.height > scroll.contentView.bounds.height
        }
        installTimeline()
        try await settle(laidOut)
        try await Task.sleep(for: .milliseconds(600))
        let first = try #require(scrollView(in: window.contentView))
        for _ in 0..<3 where model.readingPositions[contactID]?.isAtBottom != false {
            try await scrollUp(first, by: 180)
            try await Task.sleep(for: .milliseconds(300))
            try await settle { model.readingPositions[contactID]?.isAtBottom == false }
        }
        let saved = try #require(model.readingPositions[contactID])
        #expect(!saved.isAtBottom)
        #expect(saved.messageID != nil)
        model.selectedContactID = nil
        window.contentView = NSView()
        try await Task.sleep(for: .milliseconds(100))
        for index in 0..<arrivingMessages {
            model.debugReceiveMessage(contactID: contactID, text: "Arrived while away \(index)")
        }
        model.selectedContactID = contactID
        installTimeline()
        try await settle(laidOut)
        try await Task.sleep(for: .milliseconds(600))
        let restored = try #require(scrollView(in: window.contentView))
        // The same message at the same place under the top edge — not the same clip offset: scrolled
        // near the top of what was rendered, the first timeline laid out a page more above it, and
        // the recreated one starts from the newest page again.
        #expect(restored.contentView.bounds.minY >= 0)
        let after = try #require(model.readingPositions[contactID])
        #expect(after.messageID == saved.messageID)
        #expect(abs(after.offset - saved.offset) <= 2)
        #expect(!after.isAtBottom)
        model.clearLocalHistory()
        #expect(model.readingPositions.isEmpty)
    }

    @Test func groupedMetadataKeepsPendingAndStreamingStatesVisible() {
        #expect(!TaoUIMessageMetadata.isVisible(isLast: false, isPending: false, isStreaming: false, isRevealed: false))
        #expect(TaoUIMessageMetadata.isVisible(isLast: true, isPending: false, isStreaming: false, isRevealed: false))
        #expect(TaoUIMessageMetadata.isVisible(isLast: false, isPending: true, isStreaming: false, isRevealed: false))
        #expect(TaoUIMessageMetadata.isVisible(isLast: false, isPending: false, isStreaming: true, isRevealed: false))
    }

    @Test func bannersStartCollapsedAndRememberEachContactsChoice() {
        #expect(TaoUIBannerPreferences.expandedContacts("[]").isEmpty)
        #expect(TaoUIBannerPreferences.expandedContacts("invalid").isEmpty)
        let first = TaoUIBannerPreferences.setting(true, for: "bot-a", in: "[]")
        let both = TaoUIBannerPreferences.setting(true, for: "bot-b", in: first)
        let second = TaoUIBannerPreferences.setting(false, for: "bot-a", in: both)
        #expect(TaoUIBannerPreferences.expandedContacts(second) == ["bot-b"])
    }

    @MainActor @Test func readingPositionTracksPartiallyVisibleMessageAndViewportOffset() throws {
        let viewport = TaoUIReadingViewport()
        let old = UUID(), visible = UUID(), next = UUID()
        viewport.topInset = 44
        viewport.frames = [
            old: CGRect(x: 0, y: -120, width: 200, height: 80),
            visible: CGRect(x: 0, y: 20, width: 200, height: 120),
            next: CGRect(x: 0, y: 150, width: 200, height: 80),
        ]
        let saved = try #require(viewport.position(isAtBottom: false))
        #expect(saved.messageID == visible)
        #expect(saved.offset == -24)
        // The same message was laid out elsewhere after new messages or a render-window change.
        #expect(saved.restoredOffset(contentOffset: 500, messageTop: 100, topInset: 60) == 564)
        let latest = try #require(viewport.position(isAtBottom: true))
        #expect(latest.isAtBottom)
        #expect(latest.messageID == nil)
        viewport.frames.removeAll()
        #expect(viewport.position(isAtBottom: false) == nil)
    }

    // MARK: - Fixtures

    /// A fixed calendar so a test never depends on the machine's time zone.
    private static func calendar(_ locale: Locale) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }

    private static let english = Locale(identifier: "en_US")
    private static let russian = Locale(identifier: "ru_RU")

    /// 12 March 2026, 14:05 UTC — a Thursday.
    private static func moment(
        year: Int = 2026,
        month: Int = 3,
        day: Int = 12,
        hour: Int = 14,
        minute: Int = 5,
        locale: Locale = english
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar(locale).date(from: components)!
    }

    /// The same wall-clock moment in the machine's own time zone, for the two helpers whose spec
    /// signature takes no calendar (`bubbleTime`, `fullTimestamp`) and therefore formats locally.
    private static func localMoment(
        year: Int = 2026,
        month: Int = 3,
        day: Int = 12,
        hour: Int = 14,
        minute: Int = 5
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return Calendar.current.date(from: components)!
    }

    private static func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
    }

    private static func entry(
        _ value: Int,
        outgoing: Bool = false,
        at date: Date,
        breaksGroupAfter: Bool = false
    ) -> TaoUITimelineEntry {
        TaoUITimelineEntry(
            id: id(value),
            isOutgoing: outgoing,
            timestamp: date,
            breaksGroupAfter: breaksGroupAfter
        )
    }

    // MARK: - TaoUIDate buckets

    @Test func bucketsCoverTodayYesterdayWeekdaySameYearAndOlder() {
        let calendar = Self.calendar(Self.english)
        let now = Self.moment()

        #expect(TaoUIDate.bucket(now, now: now, calendar: calendar) == .today)
        #expect(TaoUIDate.bucket(now.addingTimeInterval(-3600), now: now, calendar: calendar) == .today)
        #expect(TaoUIDate.bucket(Self.moment(day: 11), now: now, calendar: calendar) == .yesterday)
        #expect(TaoUIDate.bucket(Self.moment(day: 9), now: now, calendar: calendar) == .weekday)
        // Six days back is still a weekday; seven is a date.
        #expect(TaoUIDate.bucket(Self.moment(day: 6), now: now, calendar: calendar) == .weekday)
        #expect(TaoUIDate.bucket(Self.moment(day: 5), now: now, calendar: calendar) == .sameYear)
        #expect(TaoUIDate.bucket(Self.moment(year: 2024), now: now, calendar: calendar) == .older)
        #expect(TaoUIDate.bucket(Self.moment(day: 11), now: now, calendar: calendar) == .yesterday)
    }

    /// A peer whose clock runs ahead sends a message stamped in the future. It must read as "today",
    /// never as a date in the future.
    @Test func aFutureTimestampReadsAsToday() {
        let calendar = Self.calendar(Self.english)
        let now = Self.moment()
        let skewed = now.addingTimeInterval(90 * 60)

        #expect(TaoUIDate.bucket(skewed, now: now, calendar: calendar) == .today)
        #expect(TaoUIDate.bucket(Self.moment(day: 14), now: now, calendar: calendar) == .today)
    }

    @Test func theSameBucketIsChosenInEveryLocale() {
        let now = Self.moment()
        for locale in [Self.english, Self.russian] {
            let calendar = Self.calendar(locale)
            #expect(TaoUIDate.bucket(now, now: now, calendar: calendar) == .today)
            #expect(TaoUIDate.bucket(Self.moment(day: 11), now: now, calendar: calendar) == .yesterday)
            #expect(TaoUIDate.bucket(Self.moment(day: 9), now: now, calendar: calendar) == .weekday)
            #expect(TaoUIDate.bucket(Self.moment(day: 5), now: now, calendar: calendar) == .sameYear)
            #expect(TaoUIDate.bucket(Self.moment(year: 2024), now: now, calendar: calendar) == .older)
        }
    }

    // MARK: - TaoUIDate text

    @Test func rowTimestampFormatsEachBucket() {
        let calendar = Self.calendar(Self.english)
        let now = Self.moment()

        let today = TaoUIDate.rowTimestamp(now, now: now, calendar: calendar, locale: Self.english)
        #expect(today.contains("14") || today.contains("2"))
        #expect(today.contains("05"))

        let yesterday = TaoUIDate.rowTimestamp(Self.moment(day: 11), now: now, calendar: calendar, locale: Self.english)
        #expect(yesterday == "Yesterday")

        let weekday = TaoUIDate.rowTimestamp(Self.moment(day: 9), now: now, calendar: calendar, locale: Self.english)
        #expect(weekday == "Mon")

        let sameYear = TaoUIDate.rowTimestamp(Self.moment(day: 5), now: now, calendar: calendar, locale: Self.english)
        #expect(sameYear.contains("5"))
        #expect(sameYear.contains("Mar"))
        #expect(!sameYear.contains("2026"))

        let older = TaoUIDate.rowTimestamp(Self.moment(year: 2024), now: now, calendar: calendar, locale: Self.english)
        #expect(older.contains("24"))
        #expect(older.contains("03"))
        #expect(!older.contains("March"))
    }

    @Test func daySeparatorSpellsTheDayOut() {
        let calendar = Self.calendar(Self.english)
        let now = Self.moment()

        #expect(TaoUIDate.daySeparator(now, now: now, calendar: calendar, locale: Self.english) == "Today")
        #expect(TaoUIDate.daySeparator(Self.moment(day: 11), now: now, calendar: calendar, locale: Self.english) == "Yesterday")
        #expect(TaoUIDate.daySeparator(Self.moment(day: 9), now: now, calendar: calendar, locale: Self.english) == "Monday")

        let sameYear = TaoUIDate.daySeparator(Self.moment(day: 3), now: now, calendar: calendar, locale: Self.english)
        #expect(sameYear.contains("March"))
        #expect(!sameYear.contains("2026"))

        let older = TaoUIDate.daySeparator(Self.moment(year: 2024, day: 3), now: now, calendar: calendar, locale: Self.english)
        #expect(older.contains("March"))
        #expect(older.contains("2024"))
    }

    /// Russian is the second shipping language (its catalogue is out of scope for this step), so the
    /// formatter must at least produce Cyrillic month and weekday names and not fall back to English.
    @Test func russianUsesRussianWords() {
        let calendar = Self.calendar(Self.russian)
        let now = Self.moment()

        let weekday = TaoUIDate.daySeparator(Self.moment(day: 9), now: now, calendar: calendar, locale: Self.russian)
        #expect(weekday.range(of: "\\p{Cyrillic}", options: .regularExpression) != nil)

        let sameYear = TaoUIDate.daySeparator(Self.moment(day: 3), now: now, calendar: calendar, locale: Self.russian)
        #expect(sameYear.range(of: "\\p{Cyrillic}", options: .regularExpression) != nil)
        #expect(!sameYear.contains("March"))

        let row = TaoUIDate.rowTimestamp(Self.moment(day: 9), now: now, calendar: calendar, locale: Self.russian)
        #expect(!row.isEmpty)
        #expect(row != "Mon")
    }

    @Test func durationsAreMinutesAndSecondsUntilAnHour() {
        #expect(TaoUIDate.duration(0) == "0:00")
        #expect(TaoUIDate.duration(7) == "0:07")
        #expect(TaoUIDate.duration(67) == "1:07")
        #expect(TaoUIDate.duration(760) == "12:40")
        #expect(TaoUIDate.duration(3723) == "1:02:03")
        // A negative duration can only come from a clock glitch; it must not print a minus sign.
        #expect(TaoUIDate.duration(-5) == "0:00")
    }

    @Test func bubbleTimeIsJustTheClock() {
        let time = TaoUIDate.bubbleTime(Self.localMoment(), locale: Self.english)
        #expect(time.contains("05"))
        #expect(!time.contains("March"))
        #expect(!time.contains("Mar"))
    }

    @Test func fullTimestampNamesTheWeekdayTheMonthAndTheYear() {
        let text = TaoUIDate.fullTimestamp(Self.localMoment(), locale: Self.english)
        #expect(text.contains("Thursday"))
        #expect(text.contains("March"))
        #expect(text.contains("2026"))
        #expect(text.contains("05"))
    }

    // MARK: - Day sections

    @Test func daySectionsAreConsecutiveRuns() {
        let calendar = Self.calendar(Self.english)
        let entries = [
            Self.entry(1, at: Self.moment(day: 10, hour: 9)),
            Self.entry(2, at: Self.moment(day: 10, hour: 18)),
            Self.entry(3, at: Self.moment(day: 11, hour: 8)),
            Self.entry(4, at: Self.moment(day: 12, hour: 14)),
        ]

        let sections = TaoUIGrouping.daySections(entries, calendar: calendar)

        #expect(sections.count == 3)
        #expect(sections[0].range == 0..<2)
        #expect(sections[1].range == 2..<3)
        #expect(sections[2].range == 3..<4)
        #expect(sections[0].day == calendar.startOfDay(for: Self.moment(day: 10)))
    }

    /// A message that arrives with an earlier timestamp than its predecessor (clock skew) stays in
    /// the open section: a new one opens only when `startOfDay` strictly increases.
    @Test func clockSkewNeverOpensASectionBackwards() {
        let calendar = Self.calendar(Self.english)
        let entries = [
            Self.entry(1, at: Self.moment(day: 12, hour: 9)),
            Self.entry(2, at: Self.moment(day: 11, hour: 23)),
            Self.entry(3, at: Self.moment(day: 12, hour: 10)),
            Self.entry(4, at: Self.moment(day: 13, hour: 1)),
        ]

        let sections = TaoUIGrouping.daySections(entries, calendar: calendar)

        #expect(sections.count == 2)
        #expect(sections[0].range == 0..<3)
        #expect(sections[0].day == calendar.startOfDay(for: Self.moment(day: 12)))
        #expect(sections[1].range == 3..<4)
    }

    @Test func noEntriesMeansNoSections() {
        #expect(TaoUIGrouping.daySections([], calendar: Self.calendar(Self.english)).isEmpty)
    }

    // MARK: - Grouping positions

    @Test func groupsBreakAtTheGapBoundary() {
        let calendar = Self.calendar(Self.english)
        let base = Self.moment()
        let entries = [
            Self.entry(1, outgoing: true, at: base),
            // exactly the 300 s limit — still one group
            Self.entry(2, outgoing: true, at: base.addingTimeInterval(TaoUIGrouping.maxGap)),
            // one second past it — a new group
            Self.entry(3, outgoing: true, at: base.addingTimeInterval(TaoUIGrouping.maxGap * 2 + 1)),
        ]

        let positions = TaoUIGrouping.positions(entries, calendar: calendar)

        #expect(positions[Self.id(1)] == TaoUIGroupPosition(isFirst: true, isLast: false))
        #expect(positions[Self.id(2)] == TaoUIGroupPosition(isFirst: false, isLast: true))
        #expect(positions[Self.id(3)] == TaoUIGroupPosition(isFirst: true, isLast: true))
        #expect(positions[Self.id(2)]?.hasTail == true)
        #expect(positions[Self.id(1)]?.hasTail == false)
    }

    @Test func directionDayReactionsAndBandsAllBreakAGroup() {
        let calendar = Self.calendar(Self.english)
        let base = Self.moment(day: 12, hour: 10)
        let entries = [
            Self.entry(1, outgoing: true, at: base),
            // opposite direction
            Self.entry(2, outgoing: false, at: base.addingTimeInterval(10)),
            // same direction, but the previous bubble carries chips / a keyboard / a thread link
            Self.entry(3, outgoing: false, at: base.addingTimeInterval(20), breaksGroupAfter: true),
            Self.entry(4, outgoing: false, at: base.addingTimeInterval(30)),
            // the unread band sits before this one
            Self.entry(5, outgoing: false, at: base.addingTimeInterval(40)),
        ]

        let positions = TaoUIGrouping.positions(entries, breakBefore: [Self.id(5)], calendar: calendar)

        #expect(positions[Self.id(1)] == TaoUIGroupPosition(isFirst: true, isLast: true))
        #expect(positions[Self.id(2)] == TaoUIGroupPosition(isFirst: true, isLast: false))
        #expect(positions[Self.id(3)] == TaoUIGroupPosition(isFirst: false, isLast: true))
        #expect(positions[Self.id(4)] == TaoUIGroupPosition(isFirst: true, isLast: true))
        #expect(positions[Self.id(5)] == TaoUIGroupPosition(isFirst: true, isLast: true))
    }

    @Test func aDayBoundaryBreaksAGroupEvenWithinTheGap() {
        let calendar = Self.calendar(Self.english)
        let entries = [
            Self.entry(1, outgoing: false, at: Self.moment(day: 11, hour: 23, minute: 58)),
            Self.entry(2, outgoing: false, at: Self.moment(day: 12, hour: 0, minute: 1)),
        ]

        let positions = TaoUIGrouping.positions(entries, calendar: calendar)

        #expect(positions[Self.id(1)] == TaoUIGroupPosition(isFirst: true, isLast: true))
        #expect(positions[Self.id(2)] == TaoUIGroupPosition(isFirst: true, isLast: true))
    }

    @Test func aSingleEntryIsItsOwnGroupAndAnEmptyTimelineHasNoPositions() {
        let calendar = Self.calendar(Self.english)
        let only = Self.entry(1, at: Self.moment())

        #expect(TaoUIGrouping.positions([], calendar: calendar).isEmpty)
        #expect(TaoUIGrouping.positions([only], calendar: calendar)[Self.id(1)]
                == TaoUIGroupPosition(isFirst: true, isLast: true))
    }

    // MARK: - Initials and palette

    @Test func initialsTakeTheFirstLetterOfTheFirstTwoWords() {
        #expect(TaoUIInitials.make(displayName: "Grandma Lena", fallback: "ab12") == "GL")
        #expect(TaoUIInitials.make(displayName: "Mom", fallback: "ab12") == "M")
        #expect(TaoUIInitials.make(displayName: "anna maria petrova", fallback: "ab12") == "AM")
        #expect(TaoUIInitials.make(displayName: "  spaced   out  ", fallback: "ab12") == "SO")
        #expect(TaoUIInitials.make(displayName: "мама", fallback: "ab12") == "М")
    }

    @Test func initialsFallBackToTheShortAccount() {
        #expect(TaoUIInitials.make(displayName: "", fallback: "9f3c1d") == "9F")
        #expect(TaoUIInitials.make(displayName: "   ", fallback: "9f3c1d") == "9F")
        #expect(TaoUIInitials.make(displayName: "", fallback: "x") == "X")
        #expect(TaoUIInitials.make(displayName: "", fallback: "") == "")
    }

    /// The palette index must stay bit-for-bit the legacy iOS one, or every existing user's avatar
    /// changes colour (I-LIST-08 PRESERVE). The expectation is computed here the way
    /// `TaoIOSStyle.avatarGradient` computed it.
    @Test func paletteIndexEqualsTheLegacyIOSHash() {
        func legacyIndex(_ seed: String) -> Int {
            let value = seed.unicodeScalars.reduce(UInt32(0)) { partial, scalar in
                partial &* 31 &+ scalar.value
            }
            return Int(value % 6)
        }

        let seeds = [
            "acct-mom-01", "acct-dad-02", "acct-lena-03", "acct-pete-04",
            "acct-masha-05", "acct-weather-06", "", "A", "tao-account-9f3c",
            "9f3c1d2e4b5a6c7d", "Ω-unicode-seed-🙂",
        ]
        for seed in seeds {
            #expect(TaoUIAvatarPalette.index(for: seed) == legacyIndex(seed))
        }

        // Frozen values, so a refactor of the reduce cannot drift together with the test helper.
        #expect(TaoUIAvatarPalette.index(for: "acct-mom-01") == 1)
        #expect(TaoUIAvatarPalette.index(for: "acct-dad-02") == 0)
        #expect(TaoUIAvatarPalette.index(for: "acct-lena-03") == 2)
        #expect(TaoUIAvatarPalette.index(for: "A") == 5)
    }

    @Test func thePaletteHasExactlySixTwoColourGradients() {
        #expect(TaoUIAvatarPalette.gradients.count == 6)
        #expect(TaoUIAvatarPalette.gradients.allSatisfy { $0.count == 2 })
        for seed in ["", "a", "zzzz", "acct-weather-06"] {
            let index = TaoUIAvatarPalette.index(for: seed)
            #expect(index >= 0 && index < TaoUIAvatarPalette.gradients.count)
        }
    }

    // MARK: - Following the end of a thread (§4.11)

    /// The jump button's scroll holds the bottom while the replies there finish their layout, and
    /// then follows only growth.
    @Test func aHeldThreadFollowsUntilItRestsAtTheBottom() {
        var follow = TaoUIBottomFollow()
        follow.hold()
        #expect(follow.step(contentHeight: 3_000, offsetY: 0, distanceToBottom: 2_400, isScrolling: false) == .follow)
        // A long answer measured itself taller: still short of the end, so at once again.
        #expect(follow.step(contentHeight: 5_000, offsetY: 2_400, distanceToBottom: 2_000, isScrolling: false) == .follow)
        #expect(follow.step(contentHeight: 5_000, offsetY: 4_400, distanceToBottom: 0, isScrolling: false) == .stay)
        #expect(follow.isHeld)
        // A late image at the end: followed, at the growth rate.
        #expect(follow.step(contentHeight: 5_200, offsetY: 4_400, distanceToBottom: 0, isScrolling: false) == .followSoon)
    }

    /// Following under a gesture pulled the reader straight back: a gesture, or a mouse wheel moving
    /// the view up with nothing else changing, lets go of the bottom.
    @Test func theReaderMovingTheViewLetsGoOfTheBottom() {
        var follow = TaoUIBottomFollow()
        follow.hold()
        #expect(follow.step(contentHeight: 3_000, offsetY: 2_400, distanceToBottom: 0, isScrolling: false) == .stay)
        #expect(follow.step(contentHeight: 3_200, offsetY: 2_300, distanceToBottom: 300, isScrolling: true) == .stay)
        follow.release()
        #expect(!follow.isHeld)

        var wheel = TaoUIBottomFollow()
        wheel.hold()
        #expect(wheel.step(contentHeight: 3_000, offsetY: 2_400, distanceToBottom: 0, isScrolling: false) == .stay)
        #expect(wheel.step(contentHeight: 3_000, offsetY: 2_300, distanceToBottom: 100, isScrolling: false) == .stay)
        #expect(!wheel.isHeld)
    }

    /// A streaming reply grows under a view resting at the bottom and is followed; read further up,
    /// the same growth leaves the view alone.
    @Test func growthIsFollowedOnlyFromTheBottom() {
        var follow = TaoUIBottomFollow()
        #expect(follow.step(contentHeight: 3_000, offsetY: 2_400, distanceToBottom: 0, isScrolling: false) == .stay)
        #expect(follow.step(contentHeight: 3_100, offsetY: 2_400, distanceToBottom: 100, isScrolling: false) == .followSoon)

        var reading = TaoUIBottomFollow()
        #expect(reading.step(contentHeight: 3_000, offsetY: 1_000, distanceToBottom: 1_400, isScrolling: false) == .stay)
        #expect(reading.step(contentHeight: 3_100, offsetY: 1_000, distanceToBottom: 1_500, isScrolling: false) == .stay)
    }

    @Test func aHeldChaseIsRateLimitedAfterItsBudget() {
        var follow = TaoUIBottomFollow()
        follow.hold()
        for step in 1...TaoUIBottomFollow.maximumChase {
            #expect(follow.step(contentHeight: CGFloat(4_000 + step), offsetY: 0, distanceToBottom: 900, isScrolling: false) == .follow)
        }
        #expect(follow.step(contentHeight: 5_000, offsetY: 0, distanceToBottom: 900, isScrolling: false) == .followSoon)
    }

    // MARK: - Threads list (§4.7.2)

    @Test func aThreadsRowRunsThePreviewsLinesTogether() {
        #expect(TaoUIThreadsList.title("Weather for Sunday\n\n- rain\n- wind  10 m/s") == "Weather for Sunday - rain - wind 10 m/s")
        #expect(TaoUIThreadsList.title("  one line  ") == "one line")
        #expect(TaoUIThreadsList.replySummary(1) == "1 reply")
        #expect(TaoUIThreadsList.replySummary(12) == "12 replies")
    }

    /// The shared ranking with the edge cases the models never reach: a root listed twice keeps its
    /// first row, a reply into a reply's id is an orphan, and a limit of zero lists nothing.
    @Test func recentThreadsKeepTheFirstRootAndSkipOrphans() {
        struct Row { let id: String; let root: String? }
        let rows = [Row(id: "a", root: nil), Row(id: "a", root: nil), Row(id: "r1", root: "a"), Row(id: "r2", root: "r1")]

        let threads = taoRecentThreads(rows, limit: 8, threadRoot: \.root, threadIdentifier: \.id)

        #expect(threads.count == 1)
        #expect(threads.first?.latestReply.id == "r1")
        #expect(threads.first?.replyCount == 1)
        #expect(taoRecentThreads(rows, limit: 0, threadRoot: \.root, threadIdentifier: \.id).isEmpty)
    }

    // MARK: - Metrics

    @Test func bubbleMaxWidthFollowsThePlatformRule() {
        // These tests run on the macOS host, so the macOS branch is the one under test:
        // min(width × 0.70, 560), with no accessibility exception (macOS has no Dynamic Type).
        #expect(TaoUIMetrics.bubbleMaxWidth(container: 600, accessibilitySize: false) == 420)
        #expect(TaoUIMetrics.bubbleMaxWidth(container: 1200, accessibilitySize: false) == 560)
        #expect(TaoUIMetrics.bubbleMaxWidth(container: 600, accessibilitySize: true) == 420)
        #expect(TaoUIMetrics.bubbleMaxWidth(container: 1200, accessibilitySize: true) == 560)
        // The cap only ever narrows the bubble.
        for width in stride(from: CGFloat(320), through: 1600, by: 40) {
            #expect(TaoUIMetrics.bubbleMaxWidth(container: width, accessibilitySize: false) <= width)
        }
    }

    @Test func theMetricTableMatchesTheSpecOnThisPlatform() {
        #expect(TaoUIMetrics.space == [2, 4, 6, 8, 10, 12, 16, 20, 24, 32])
        #expect(TaoUIMetrics.groupSpacing == 2)
        #expect(TaoUIMetrics.betweenGroups == 10)
        #expect(TaoUIMetrics.bannerMaxViewportFraction == 0.30)
        #expect(TaoUIMetrics.bubbleRadius == 16)
        #expect(TaoUIMetrics.bubbleTail == CGSize(width: 6, height: 9))
        #expect(TaoUIMetrics.rowAvatar == 40)
        #expect(TaoUIMetrics.headerAvatar == 24)
        #expect(TaoUIMetrics.infoAvatar == 72)
        #expect(TaoUIMetrics.directoryAvatar == 32)
        #expect(TaoUIMetrics.minHitTarget == 28)
        #expect(TaoUIMetrics.dayCapsuleHeight == 24)
    }

    /// Spec §2.1 writes the hairline width into the token rows themselves ("black @ 30 % / white
    /// @ 35 %, **1 pt**" for `incomingStroke`, "+ 1 pt" for `bannerStroke` and `codeBackground`), so
    /// Increase Contrast must change the width as well as the colour. `TaoUIBubbleSurface` reads
    /// `\.colorSchemeContrast` and passes it here; the environment value is get-only, so this is the
    /// unit-testable half and `shots/0c/ios-00-gallery-bubbles-ic-*.png` is the rendered half.
    @Test func increaseContrastDoublesEveryHairline() {
        #expect(TaoUIMetrics.hairline(.standard) == 0.5)
        #expect(TaoUIMetrics.hairline(.increased) == 1)
    }

    // MARK: - Bubble shape

    @Test func theTailAddsAreaOutsideTheBodyAndOnlyOnTheTailSide() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 60)
        let plain = TaoUIBubbleShape(tail: .none).path(in: rect)
        let trailing = TaoUIBubbleShape(tail: .trailing).path(in: rect)
        let leading = TaoUIBubbleShape(tail: .leading).path(in: rect)

        #expect(plain.boundingRect.maxX <= rect.maxX + 0.01)
        #expect(trailing.boundingRect.maxX > rect.maxX)
        #expect(trailing.boundingRect.minX >= rect.minX - 0.01)
        #expect(leading.boundingRect.minX < rect.minX)
        #expect(leading.boundingRect.maxX <= rect.maxX + 0.01)
        #expect(!plain.isEmpty)
    }

    @Test func insettingShrinksTheShape() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 60)
        let full = TaoUIBubbleShape(tail: .none).path(in: rect).boundingRect
        let inset = TaoUIBubbleShape(tail: .none).inset(by: 4).path(in: rect).boundingRect

        #expect(inset.width < full.width)
        #expect(inset.height < full.height)
        // A degenerate inset must not produce a path at all rather than an inverted one.
        #expect(TaoUIBubbleShape(tail: .trailing).inset(by: 100).path(in: rect).isEmpty)
    }

    /// A media bubble is clipped, not filled, so the tail — a sub-path outside the content's own
    /// frame — is only painted because `TaoUIMediaTailBleed` makes the content spill into it
    /// (spec §2.5, "image edge to edge, tail included"). Rendering is the only way to see that: the
    /// bug it guards against (a hollow, merely stroked notch) is invisible to a geometry assertion.
    @MainActor
    @Test func aMediaBubbleFillsItsTail() throws {
        let size = CGSize(width: 120, height: 80)
        let pad: CGFloat = 16
        let view = Color.blue
            .taoBubble(isOutgoing: false, tail: .leading, isMediaOnly: true)
            .frame(width: size.width, height: size.height)
            .padding(pad)
            .background(Color.white)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage, "ImageRenderer produced no bitmap")
        let bitmap = try #require(Self.bitmap(image), "the bitmap could not be read back")

        // Points that are inside the bubble outline but outside its body rectangle — i.e. the tail —
        // and at least 1 pt away from the outline, so anti-aliasing cannot decide the test.
        let path = TaoUIBubbleShape(tail: .leading).path(in: CGRect(origin: .zero, size: size))
        let body = CGRect(origin: .zero, size: size)
        var tailSamples: [CGPoint] = []
        for x in stride(from: -TaoUIMetrics.bubbleTail.width, through: -0.5, by: 0.5) {
            for y in stride(from: size.height - TaoUIMetrics.bubbleTail.height, through: size.height, by: 0.5) {
                let point = CGPoint(x: x, y: y)
                guard !body.contains(point) else { continue }
                let deepInside = [(-1.0, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, 1.0), (0.0, 0.0)]
                    .allSatisfy { path.contains(CGPoint(x: point.x + $0.0, y: point.y + $0.1)) }
                if deepInside { tailSamples.append(point) }
            }
        }
        #expect(tailSamples.count >= 4, "the tail is too small to sample — the shape changed")

        // Blue is the media; white is the page behind the bubble. Before the fix every tail pixel was
        // the page.
        for point in tailSamples {
            let pixel = bitmap.colour(atX: Int((pad + point.x).rounded()), y: Int((pad + point.y).rounded()))
            #expect(pixel.red < 0.5, "tail pixel at \(point) is not media (r=\(pixel.red), b=\(pixel.blue))")
            #expect(pixel.blue > 0.5, "tail pixel at \(point) is not media (r=\(pixel.red), b=\(pixel.blue))")
        }

        // Control: a point clearly outside the outline is still the page, which proves the sampling
        // maps bubble coordinates onto the bitmap the way the assertions above assume.
        let outside = bitmap.colour(atX: Int((pad - TaoUIMetrics.bubbleTail.width - 4).rounded()),
                                    y: Int((pad + size.height - 2).rounded()))
        #expect(outside.red > 0.8 && outside.blue > 0.8)
    }

    @Test func theEnsoIsAnOpenArcWithA25DegreeGapAtTheUpperRight() throws {
        let path = TaoUIEnsoShape().path(in: CGRect(x: 0, y: 0, width: 120, height: 120))
        #expect(!path.isEmpty)

        // §2.9: the stroke is centred on the arc, so the arc radius is half the diameter less half of
        // the 9 % line width.
        let centre = CGPoint(x: 60, y: 60)
        let radius = 60 - 120 * 0.09

        // The arc runs the long way round (335°), so it still reaches all four extremes of its circle.
        // A 25° arc — the gap alone — would sit entirely in the upper-right quadrant.
        let box = path.boundingRect
        #expect(box.minX <= centre.x - radius + 0.5)
        #expect(box.maxX >= centre.x + radius - 0.5)
        #expect(box.minY <= centre.y - radius + 0.5)
        #expect(box.maxY >= centre.y + radius - 0.5)
        // Upper bound with slack for Bézier control points, in case `boundingRect` includes them.
        #expect(box.width <= 2 * radius * 1.15)
        #expect(box.height <= 2 * radius * 1.15)

        // The two ends: `-32.5°` and `302.5°`, a 25° gap centred on 315°. SwiftUI's y grows downward,
        // so a negative angle points up and both ends land in the upper right.
        var first: CGPoint?
        var last: CGPoint?
        path.forEach { element in
            let point: CGPoint?
            switch element {
            case .move(let to): point = to
            case .line(let to): point = to
            case .quadCurve(let to, _): point = to
            case .curve(let to, _, _): point = to
            case .closeSubpath: point = nil
            }
            guard let point else { return }
            if first == nil { first = point }
            last = point
        }
        let start = try #require(first)
        let end = try #require(last)

        func angle(_ point: CGPoint) -> CGFloat {
            let degrees = atan2(point.y - centre.y, point.x - centre.x) * 180 / .pi
            return degrees < 0 ? degrees + 360 : degrees
        }
        #expect(abs(hypot(start.x - centre.x, start.y - centre.y) - radius) < 0.5)
        #expect(abs(hypot(end.x - centre.x, end.y - centre.y) - radius) < 0.5)
        #expect(abs(angle(start) - 327.5) < 0.5)
        #expect(abs(angle(end) - 302.5) < 0.5)
        #expect(abs((angle(start) - angle(end)) - 25) < 0.5)
        // Upper right, in both senses: to the right of the centre and above it.
        #expect(start.x > centre.x && start.y < centre.y)
        #expect(end.x > centre.x && end.y < centre.y)
    }

    // MARK: - Bitmap read-back (the one rendering test above)

    private struct Bitmap {
        let width: Int
        let height: Int
        let pixels: [UInt8]

        /// sRGB components in 0…1 at a top-left origin, clamped to the bitmap.
        func colour(atX x: Int, y: Int) -> (red: Double, green: Double, blue: Double) {
            let column = min(max(0, x), width - 1)
            let row = min(max(0, y), height - 1)
            let offset = (row * width + column) * 4
            return (Double(pixels[offset]) / 255, Double(pixels[offset + 1]) / 255, Double(pixels[offset + 2]) / 255)
        }
    }

    private static func bitmap(_ image: CGImage) -> Bitmap? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: info
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let base = context.data else { return nil }
        let bytes = base.bindMemory(to: UInt8.self, capacity: width * height * 4)
        return Bitmap(width: width, height: height, pixels: Array(UnsafeBufferPointer(start: bytes, count: width * height * 4)))
    }

    // MARK: - TaoKeyFingerprint (TaoCore)

    /// Fixed vector. The raw "key" is the 32 bytes 0x00…0x1F; the expectation was produced once with
    ///
    ///     python3 -c "import sys;sys.stdout.buffer.write(bytes(range(32)))" > key.bin
    ///     shasum -a 256 key.bin
    ///     # 630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd
    ///
    /// and then cut to the first 16 bytes, uppercased and grouped four by four.
    @Test func keyFingerprintMatchesTheFixedVector() {
        let key = Data((0..<32).map { UInt8($0) })

        #expect(TaoKeyFingerprint.format(key) == "630D CD29 66C4 3366\n9112 5448 BBB2 5B4F")
    }

    @Test func keyFingerprintIsAlwaysEightGroupsOfFourOnTwoLines() {
        for size in [0, 1, 31, 32, 65, 512] {
            let fingerprint = TaoKeyFingerprint.format(Data(repeating: 0x5A, count: size))
            let lines = fingerprint.split(separator: "\n", omittingEmptySubsequences: false)

            #expect(lines.count == 2)
            for line in lines {
                let groups = line.split(separator: " ")
                #expect(groups.count == 4)
                #expect(groups.allSatisfy { $0.count == 4 })
                #expect(groups.allSatisfy { $0.allSatisfy { "0123456789ABCDEF".contains($0) } })
            }
        }
    }

    @Test func differentKeysGiveDifferentFingerprints() {
        let first = TaoKeyFingerprint.format(Data(repeating: 0x01, count: 32))
        let second = TaoKeyFingerprint.format(Data(repeating: 0x02, count: 32))

        #expect(first != second)
        #expect(TaoKeyFingerprint.format(Data(repeating: 0x01, count: 32)) == first)
    }
}
