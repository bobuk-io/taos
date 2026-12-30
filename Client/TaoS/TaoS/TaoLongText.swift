//
//  TaoLongText.swift
//  TaoS
//
//  Long messages start folded: five lines and Show More (docs/client-ui.md §4.9.2). Shared by the
//  Mac and the iPhone.
//

import Combine
import Foundation
import Observation
import SwiftUI

/// Which texts are long, and how much of one a folded bubble parses. An estimate on purpose: a row
/// knows its height before it is drawn. Shared vectors: tao-core/tests/vectors/long_text.json.
nonisolated enum TaoLongText {
    static let maxRows = 10
    static let foldedLines = 5

    /// How many characters fit one line of a bubble whose text may be `width` wide.
    static func columns(width: CGFloat, fontSize: CGFloat) -> Int {
        max(1, Int(width / (fontSize / 2)))
    }

    static func isLong(_ text: String, columns: Int) -> Bool {
        scan(text, columns: columns, limit: maxRows).rows > maxRows
    }

    static func rows(_ text: String, columns: Int) -> Int {
        scan(text, columns: columns, limit: .max).rows
    }

    /// The part of a long text that a folded bubble draws: more than its five lines can show, cut
    /// between two words.
    static func beginning(_ text: String, columns: Int) -> String {
        let end = scan(text, columns: columns, limit: maxRows).end
        var cut = String(text[..<end])
        let most = maxRows * columns
        if cut.count > most {
            let from = cut.index(cut.startIndex, offsetBy: most)
            // A word is never cut, so a link in it stays a link — unless it is no word at all.
            let to = cut[from...].prefix(4_000).firstIndex(where: \.isWhitespace) ?? from
            cut = String(cut[..<to])
        }
        return cut
    }

    /// Counts rows until there are more than `limit`; `end` is where the counting stopped. The lines
    /// of a paragraph are joined, as Textual draws them.
    private static func scan(_ text: String, columns: Int, limit: Int) -> (rows: Int, end: String.Index) {
        var rows = 0
        var paragraph = 0
        var fence: String?
        func height(_ length: Int) -> Int { (length + columns - 1) / columns }
        var start = text.startIndex
        while start < text.endIndex {
            // "\r\n" is one Character, so `isNewline` covers it.
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let line = text[start..<end]
            let length = line.utf16.count
            let body = line.drop(while: { $0 == " " || $0 == "\t" })
            let mark = body.hasPrefix("```") ? "```" : body.hasPrefix("~~~") ? "~~~" : nil
            if body.allSatisfy(\.isWhitespace) {
                rows += height(paragraph)
                paragraph = 0
            } else if fence != nil || mark != nil {
                rows += height(paragraph) + height(length)
                paragraph = 0
                if fence == nil { fence = mark } else if fence == mark { fence = nil }
            } else {
                if startsBlock(body) {
                    rows += height(paragraph)
                    paragraph = 0
                }
                paragraph += (paragraph > 0 ? 1 : 0) + length
                if line.hasSuffix("  ") || line.hasSuffix("\\") {
                    rows += height(paragraph)
                    paragraph = 0
                }
            }
            start = end < text.endIndex ? text.index(after: end) : end
            if rows + height(paragraph) > limit { break }
        }
        return (rows + height(paragraph), start)
    }

    /// A list item, a heading, a quote or a table row.
    private static func startsBlock(_ line: Substring) -> Bool {
        guard let first = line.first else { return false }
        if "#>|".contains(first) { return true }
        if "-*+".contains(first) { return line.dropFirst().first == " " }
        let number = line.prefix(while: { $0.isASCII && $0.isNumber })
        guard !number.isEmpty, number.count <= 9 else { return false }
        let rest = line.dropFirst(number.count)
        return (rest.first == "." || rest.first == ")") && rest.dropFirst().first == " "
    }
}

/// An account's long messages that are open, by message id, while the app runs.
@MainActor
@Observable
final class TaoLongTexts {
    struct Toggle: Equatable {
        let messageID: UUID
        let opens: Bool
    }

    private var open: Set<UUID> = []
    /// A tap on Show More or Show Less, sent **before** the message changes its height: the list on
    /// screen has to stop following its bottom by then.
    @ObservationIgnored let toggles = PassthroughSubject<Toggle, Never>()

    func isOpen(_ messageID: UUID) -> Bool { open.contains(messageID) }

    /// Opens without a tap: a jump to the message, or a message written while it is watched.
    func reveal(_ messageID: UUID) {
        if !open.contains(messageID) { open.insert(messageID) }
    }

    func toggle(_ messageID: UUID) {
        let opens = !open.contains(messageID)
        toggles.send(Toggle(messageID: messageID, opens: opens))
        if opens { open.insert(messageID) } else { open.remove(messageID) }
    }

    static func title(isOpen: Bool) -> String {
        isOpen
            ? String(localized: "Show Less", comment: "Folds a long message back to its first lines")
            : String(localized: "Show More", comment: "Opens a long message that shows its first lines")
    }
}

/// A long message being opened. Textual builds the new text a pass later than it drops the old one, so
/// the content is short for a moment: the list seemed to be at its end and then followed it. While this
/// is set the list follows nothing and keeps the message's first line at its `place` in the viewport.
final class TaoScrollOpening {
    let messageID: UUID
    let place: CGFloat

    init(messageID: UUID, place: CGFloat) {
        self.messageID = messageID
        self.place = place
    }
}

/// The text of a long message with its button: folded to five lines that fade into the bubble, or open.
struct TaoLongTextView<Content: View>: View {
    @Environment(\.taoScope) private var scope
    let messageID: UUID
    let isOpen: Bool
    let isOutgoing: Bool
    let fontSize: CGFloat
    let lineHeight: CGFloat
    @ViewBuilder let content: Content

    /// Five lines and the four gaps between them, as Textual spaces a paragraph.
    private var foldedHeight: CGFloat {
        let lines = CGFloat(TaoLongText.foldedLines)
        return (lines * lineHeight + (lines - 1) * fontSize * 0.23).rounded(.up)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isOpen {
                content
            } else {
                content
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: foldedHeight, alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
                    .clipped()
                    // `clipped` hides what is below the fold, but its links would still take taps.
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        let ground = isOutgoing ? TaoUIColor.outgoingBubble : TaoUIColor.incomingBubble
                        LinearGradient(colors: [ground.opacity(0), ground], startPoint: .top, endPoint: .bottom)
                            .frame(height: lineHeight * 1.5)
                            .allowsHitTesting(false)
                    }
            }

            Button {
                scope.longTexts.toggle(messageID)
            } label: {
                HStack(spacing: TaoUIMetrics.space[1]) {
                    Text(TaoLongTexts.title(isOpen: isOpen))
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .imageScale(.small)
                }
                .font(.system(size: fontSize * 0.88, weight: .semibold))
                .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText)
                .frame(minHeight: TaoUIMetrics.minHitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
