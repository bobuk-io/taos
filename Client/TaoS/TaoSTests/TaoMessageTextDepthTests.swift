//
//  TaoMessageTextDepthTests.swift
//  TaoSTests
//
//  docs/client-ui.md §4.9: no message a contact can send may overflow the main thread's stack. The
//  iPhone's twin is the self-test's `message-text-depth`.
//

import AppKit
import SwiftUI
import Testing
import Textual
@testable import TaoS

@MainActor
struct TaoMessageTextDepthTests {

    /// Each one overflowed the Mac's 8 MB stack before the vendored Textual (Vendor/textual).
    @Test(arguments: [
        (0..<8000).map { "line \($0)" }.joined(separator: "\n"),
        String(repeating: "*a* ", count: 5000),
        String(repeating: ">", count: 3000) + " deep",
        (0..<150).map { String(repeating: "  ", count: $0) + "- item" }.joined(separator: "\n"),
    ])
    func aTextOfManyPartsOrLevelsIsDrawn(_ text: String) {
        #expect(height(of: text) > 20)
    }

    /// The cap on nesting leaves what people write alone.
    @Test func ordinaryNestingStillIndents() {
        let nested = (0..<8).map { String(repeating: "  ", count: $0) + "- item" }.joined(separator: "\n")
        let flat = (0..<8).map { _ in "- item" }.joined(separator: "\n")
        #expect(height(of: nested) >= height(of: flat))
    }

    private func height(of text: String) -> CGFloat {
        let host = NSHostingView(rootView: StructuredText(markdown: text).textual.textSelection(.enabled).frame(width: 300))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let height = host.fittingSize.height
        window.close()
        return height
    }
}
