import Combine
import Foundation
import Testing
@testable import TaoS

/// docs/client-ui.md §4.9.2: which messages start folded, and what stays open.
@MainActor
struct TaoLongTextTests {
    private struct Vectors: Decodable {
        struct Case: Decodable {
            let name: String, text: String, columns: Int, joined: Int, joined_long: Bool
        }
        let max_rows: Int, folded_lines: Int, cases: [Case]
    }

    @Test func theSharedVectorsHold() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tao-core/tests/vectors/long_text.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
        #expect(vectors.max_rows == TaoLongText.maxRows && vectors.folded_lines == TaoLongText.foldedLines)
        for item in vectors.cases {
            #expect(TaoLongText.rows(item.text, columns: item.columns) == item.joined, "\(item.name)")
            #expect(TaoLongText.isLong(item.text, columns: item.columns) == item.joined_long, "\(item.name)")
        }
    }

    @Test func aFoldedTextParsesOnlyItsBeginning() {
        let oneLine = String(repeating: "word ", count: 20_000)
        let cut = TaoLongText.beginning(oneLine, columns: 40)
        #expect(cut.count >= 400 && cut.count < 420 && cut.hasSuffix("word"))
        let lines = (1...5_000).map { "- item \($0)" }.joined(separator: "\n")
        #expect(TaoLongText.beginning(lines, columns: 40).split(separator: "\n").count == 11)
        // A link that crosses the cut stays whole.
        let link = String(repeating: "word ", count: 78) + "https://example.com/" + String(repeating: "a", count: 200) + " end " + oneLine
        #expect(TaoLongText.beginning(link, columns: 40).hasSuffix("aaa"))
    }

    @Test func openedMessagesAreRememberedAndOnlyATapMovesTheList() {
        let texts = TaoLongTexts()
        let id = UUID()
        // What the list hears, and whether the message was open when it heard it.
        var heard: [(opens: Bool, wasOpen: Bool)] = []
        let listener = texts.toggles.sink { heard.append(($0.opens, texts.isOpen($0.messageID))) }
        defer { listener.cancel() }
        texts.reveal(id)
        #expect(texts.isOpen(id) && heard.isEmpty)
        texts.toggle(id)
        #expect(!texts.isOpen(id) && heard.last?.opens == false && heard.last?.wasOpen == true)
        texts.toggle(id)
        #expect(texts.isOpen(id) && heard.last?.opens == true && heard.last?.wasOpen == false)
    }

    /// A thread at its end: the opened text is short for a moment, then whole, and is not followed.
    @Test func anOpenedMessageIsNotFollowedToItsEnd() {
        var follow = TaoUIBottomFollow()
        let start = Date()
        func step(_ height: CGFloat, _ time: TimeInterval) -> TaoUIBottomFollow.Step {
            follow.step(contentHeight: height, offsetY: 500, distanceToBottom: height - 1_300, isScrolling: false, now: start.addingTimeInterval(time))
        }
        follow.hold()
        #expect(step(1_300, 0) == .stay)
        follow.pause(until: start.addingTimeInterval(0.5))
        #expect(step(1_200, 0.01) == .stay)
        #expect(step(3_000, 0.05) == .stay)
        #expect(step(3_100, 1) == .stay)
    }
}
