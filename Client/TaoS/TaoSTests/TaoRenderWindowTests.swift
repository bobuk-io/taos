//
//  TaoRenderWindowTests.swift
//  TaoSTests
//
//  The timelines' render window (`TaoUIRenderWindow`) and floating day capsule (`TaoUIFloatingDay`),
//  both in `TaoS/TaoUI.swift`: pages sized by estimated height, growth at either end, the jump that
//  detaches the window around a far target, and which day floats over the top edge.
//

import CoreGraphics
import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoRenderWindowTests {
    private struct Row: Identifiable {
        let id = UUID()
        let height: CGFloat
    }

    private static func rows(_ heights: [CGFloat]) -> [Row] {
        heights.map { Row(height: $0) }
    }

    private static let height: (Row) -> CGFloat = { $0.height }

    @Test func firstPageFillsAboutAPageFromTheEnd() {
        let messages = Self.rows(Array(repeating: 400, count: 40))
        let window = TaoUIRenderWindow(messages, height: Self.height)
        let range = window.range(in: messages, height: Self.height)
        #expect(range.upperBound == 40)
        // 3 200 pt of 400 pt rows is eight of them.
        #expect(range.count == 8)
        #expect(window.reachesLatest(in: messages))
    }

    @Test func oneHugeMessageIsAPageOnItsOwn() {
        let messages = Self.rows([100, 100, 9_000])
        let window = TaoUIRenderWindow(messages, height: Self.height)
        #expect(window.range(in: messages, height: Self.height) == 2..<3)
    }

    @Test func shortMessagesFillAPageUpToTheCap() {
        let messages = Self.rows(Array(repeating: 20, count: 500))
        let window = TaoUIRenderWindow(messages, height: Self.height)
        #expect(window.range(in: messages, height: Self.height).count == TaoUIRenderWindow.maximumPage)
    }

    @Test func messagesArrivingAtTheEndNeverPushARowOutAtTheTop() {
        var messages = Self.rows(Array(repeating: 400, count: 40))
        let window = TaoUIRenderWindow(messages, height: Self.height)
        let first = window.range(in: messages, height: Self.height).lowerBound
        messages.append(contentsOf: Self.rows([400, 400, 400]))
        let range = window.range(in: messages, height: Self.height)
        #expect(range.lowerBound == first)
        #expect(range.upperBound == 43)
    }

    @Test func growingUpAddsAPageAboveAndResetDropsIt() {
        let messages = Self.rows(Array(repeating: 400, count: 40))
        var window = TaoUIRenderWindow(messages, height: Self.height)
        do { let changed = window.growUp(messages, height: Self.height); #expect(changed) }
        #expect(window.range(in: messages, height: Self.height) == 24..<40)
        do { let changed = window.reset(messages, height: Self.height); #expect(changed) }
        #expect(window.range(in: messages, height: Self.height) == 32..<40)
        do { let changed = window.reset(messages, height: Self.height); #expect(!changed) }
    }

    @Test func growingUpStopsAtTheFirstMessage() {
        let messages = Self.rows(Array(repeating: 400, count: 10))
        var window = TaoUIRenderWindow(messages, height: Self.height)
        do { let changed = window.growUp(messages, height: Self.height); #expect(changed) }
        #expect(window.range(in: messages, height: Self.height) == 0..<10)
        do { let changed = window.growUp(messages, height: Self.height); #expect(!changed) }
    }

    @Test func aTargetALittleAboveGrowsTheWindow() throws {
        let messages = Self.rows(Array(repeating: 400, count: 40))
        var window = TaoUIRenderWindow(messages, height: Self.height)
        let target = messages[28].id
        do { let changed = window.ensureIncludes(target, in: messages, height: Self.height); #expect(changed) }
        let range = window.range(in: messages, height: Self.height)
        #expect(range.contains(28))
        #expect(range.upperBound == 40)
        #expect(window.reachesLatest(in: messages))
        do { let changed = window.ensureIncludes(target, in: messages, height: Self.height); #expect(!changed) }
    }

    @Test func aFarTargetDetachesTheWindowAndScrollingDownReattachesIt() {
        let messages = Self.rows(Array(repeating: 400, count: 200))
        var window = TaoUIRenderWindow(messages, height: Self.height)
        do { let changed = window.ensureIncludes(messages[20].id, in: messages, height: Self.height); #expect(changed) }
        var range = window.range(in: messages, height: Self.height)
        #expect(range.contains(20))
        // A page above the target and a page below it, not everything down to the end.
        #expect(range.count <= 2 * 8 + 1)
        #expect(!window.reachesLatest(in: messages))
        while window.growDown(messages, height: Self.height) {}
        range = window.range(in: messages, height: Self.height)
        #expect(range.upperBound == 200)
        #expect(window.reachesLatest(in: messages))
        #expect(window.lastID == nil)
    }

    @Test func aMissingFirstMessageFallsBackToTheNewestPage() {
        var messages = Self.rows(Array(repeating: 400, count: 40))
        let window = TaoUIRenderWindow(messages, height: Self.height)
        let first = window.range(in: messages, height: Self.height).lowerBound
        messages.remove(at: first)
        #expect(window.range(in: messages, height: Self.height) == 31..<39)
    }

    @Test func textHeightCountsWrappedLinesAndParagraphs() {
        #expect(TaoUIRenderWindow.estimatedTextHeight("", charactersPerLine: 32, lineHeight: 22) == 0)
        #expect(TaoUIRenderWindow.estimatedTextHeight("short", charactersPerLine: 32, lineHeight: 22) == 22)
        let long = String(repeating: "a", count: 65)
        #expect(TaoUIRenderWindow.estimatedTextHeight(long, charactersPerLine: 32, lineHeight: 22) == 66)
        #expect(TaoUIRenderWindow.estimatedTextHeight("one\n\nthree", charactersPerLine: 32, lineHeight: 22) == 66)
        // Cyrillic counts characters, not UTF-8 bytes.
        let cyrillic = String(repeating: "ж", count: 32)
        #expect(TaoUIRenderWindow.estimatedTextHeight(cyrillic, charactersPerLine: 32, lineHeight: 22) == 22)
    }

    @Test func floatingDayAppearsOnlyOnceTheInlineCapsuleHasScrolledAway() {
        let monday = Date(timeIntervalSince1970: 1_800_000_000)
        let tuesday = monday.addingTimeInterval(86_400)
        let capsules = [
            monday: CGRect(x: 0, y: 0, width: 300, height: 44),
            tuesday: CGRect(x: 0, y: 2_000, width: 300, height: 44),
        ]
        // The Monday capsule is on screen: nothing floats.
        #expect(TaoUIFloatingDay.day(capsules: capsules, edge: 0, capsuleHeight: 44) == nil)
        #expect(TaoUIFloatingDay.day(capsules: capsules, edge: 20, capsuleHeight: 44) == nil)
        // Scrolled past it: Monday floats.
        #expect(TaoUIFloatingDay.day(capsules: capsules, edge: 500, capsuleHeight: 44) == monday)
        // Tuesday's own capsule is about to take the edge: neither floats.
        #expect(TaoUIFloatingDay.day(capsules: capsules, edge: 1_980, capsuleHeight: 44) == nil)
        // Past Tuesday's capsule: Tuesday floats.
        #expect(TaoUIFloatingDay.day(capsules: capsules, edge: 2_100, capsuleHeight: 44) == tuesday)
        #expect(TaoUIFloatingDay.day(capsules: [:], edge: 2_100, capsuleHeight: 44) == nil)
    }
}
