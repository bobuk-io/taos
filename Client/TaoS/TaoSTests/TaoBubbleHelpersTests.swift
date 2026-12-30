//
//  TaoBubbleHelpersTests.swift
//  TaoSTests
//
//  The pure helpers the macOS bubble owns (step M3). `TaoPresentationLogic.swift` holds the ones that
//  have an iOS twin; this file holds the macOS-only ones, so the twin check keeps comparing two
//  files that really are identical.
//

import AppKit
import Foundation
import Testing
@testable import TaoS

/// "Copy Code" (design-spec §4.14.2 item 7) needs to know whether a message has a fenced code block
/// at all, and what to put on the pasteboard when it does.
struct TaoFencedCodeTests {

    @Test func aMessageWithoutAFenceHasNoCode() {
        #expect(TaoFencedCode.code(in: "Three things this week: `taos` is not a block") == nil)
        #expect(TaoFencedCode.code(in: "") == nil)
    }

    @Test func theCodeOfOneFenceIsItsBodyWithoutTheFences() {
        let text = """
            Add it to the family calendar with:

            ```
            taos calendar add --from newsletter.pdf \\
                              --remind 1d
            ```

            Anything else?
            """

        #expect(TaoFencedCode.code(in: text) == """
            taos calendar add --from newsletter.pdf \\
                              --remind 1d
            """)
    }

    @Test func aLanguageHintIsPartOfTheFenceAndNotOfTheCode() {
        let text = "```swift\nlet a = 1\n```"

        #expect(TaoFencedCode.code(in: text) == "let a = 1")
    }

    @Test func twoBlocksAreJoinedByABlankLine() {
        let text = "```\nfirst\n```\nprose\n```\nsecond\n```"

        #expect(TaoFencedCode.code(in: text) == "first\n\nsecond")
    }

    @Test func tildeFencesCountToo() {
        #expect(TaoFencedCode.code(in: "~~~\nplain\n~~~") == "plain")
    }

    /// A bot that streams a code block shows an open fence for a while; the user can still copy what
    /// has arrived.
    @Test func anUnterminatedFenceStillYieldsWhatArrived() {
        #expect(TaoFencedCode.code(in: "```\nhalf a line") == "half a line")
    }

    @Test func anEmptyFenceIsNotWorthAMenuItem() {
        #expect(TaoFencedCode.code(in: "```\n```") == nil)
    }
}

/// The hover bar (spec §4.8.7). A gated demo launch is a background app and never sees a pointer,
/// so the rules that make the bar **reachable** — the dwell, the grace period on the way out, and
/// the bar counting as part of the hover region — are proven here rather than in a screenshot.
struct TaoHoverBarLogicTests {

    @Test func hoveringAnEmptyBubbleSchedulesTheDwell() {
        #expect(TaoHoverBarLogic.decide(
            isHovering: true, isShown: false, isReacting: false, isScrolling: false
        ) == .show(after: TaoHoverBarLogic.dwell))
    }

    @Test func aShownBarNeedsNothingWhileTheBubbleIsHovered() {
        #expect(TaoHoverBarLogic.decide(
            isHovering: true, isShown: true, isReacting: false, isScrolling: false
        ) == .none)
    }

    /// The pointer moving from the bubble onto React / Reply in Thread / More: the bar keeps itself
    /// alive (it feeds the same `isHovering`), and even the instant in between is covered by the
    /// grace period rather than hiding at once.
    @Test func leavingBothRegionsHidesOnlyAfterTheGracePeriod() {
        #expect(TaoHoverBarLogic.decide(
            isHovering: false, isShown: true, isReacting: false, isScrolling: false
        ) == .hide(after: TaoHoverBarLogic.grace))
        #expect(TaoHoverBarLogic.grace >= 0.2)
    }

    @Test func nothingIsScheduledWhenTheBarIsAlreadyGone() {
        #expect(TaoHoverBarLogic.decide(
            isHovering: false, isShown: false, isReacting: false, isScrolling: false
        ) == .none)
    }

    @Test func scrollingHidesTheBarAtOnce() {
        #expect(TaoHoverBarLogic.decide(
            isHovering: true, isShown: true, isReacting: false, isScrolling: true
        ) == .hide(after: 0))
        #expect(TaoHoverBarLogic.decide(
            isHovering: false, isShown: false, isReacting: false, isScrolling: true
        ) == .none)
    }

    /// The quick-reaction popover is anchored to the bar's own button: while it is open the bar
    /// stays, wherever the pointer went.
    @Test func anOpenQuickReactionPopoverKeepsItsBar() {
        #expect(TaoHoverBarLogic.decide(
            isHovering: false, isShown: true, isReacting: true, isScrolling: false
        ) == .none)
        #expect(TaoHoverBarLogic.decide(
            isHovering: false, isShown: true, isReacting: true, isScrolling: true
        ) == .none)
    }
}

/// The hover actions on the bubble (§4.8.7): which arrangements a narrow bubble falls back to.
struct TaoBubbleHoverActionsTests {
    typealias Action = TaoBubbleHoverActions.Action

    @Test func theWidestArrangementIsEveryActionWithTheFooter() {
        let all: [Action] = [.react, .reply, .thread, .copy, .more]
        let layouts = TaoBubbleHoverActions.layouts(available: all, hasFooter: true)
        #expect(layouts.first?.actions == all)
        #expect(layouts.first?.footer == true)
    }

    @Test func aNarrowBubbleDropsThreadThenCopyThenReplyAndKeepsTheTimeLongest() {
        let all: [Action] = [.react, .reply, .thread, .copy, .more]
        let layouts = TaoBubbleHoverActions.layouts(available: all, hasFooter: true)
        #expect(layouts.map(\.actions) == [
            all, [.react, .reply, .copy, .more], [.react, .reply, .more], [.react, .more],
            all, [.react, .reply, .copy, .more], [.react, .reply, .more], [.react, .more],
            [.more],
        ])
        #expect(layouts.map(\.footer) == [true, true, true, true, false, false, false, false, false])
    }

    @Test func moreIsInEveryArrangement() {
        for available: [Action] in [[.more], [.copy, .more], [.react, .thread, .more], [.react, .reply, .thread, .copy, .more]] {
            for hasFooter in [true, false] {
                let layouts = TaoBubbleHoverActions.layouts(available: available, hasFooter: hasFooter)
                #expect(!layouts.isEmpty)
                #expect(layouts.allSatisfy { $0.actions.last == .more })
                #expect(layouts.allSatisfy { !$0.footer || hasFooter })
            }
        }
    }
}

/// The width limit of §4.8.1 on the Mac: an outgoing bubble keeps the classic cap, an incoming one
/// (an answer, often with a table) may take the row but a strip on the far side.
struct TaoBubbleWidthTests {

    @Test func anOutgoingBubbleKeepsTheClassicCap() {
        for width in stride(from: CGFloat(200), through: 1600, by: 40) {
            #expect(TaoBubbleWidth.maxWidth(container: width, isOutgoing: true)
                == TaoUIMetrics.bubbleMaxWidth(container: width, accessibilitySize: false))
        }
    }

    @Test func anIncomingBubbleTakesTheRowButItsGutter() {
        let scroller = TaoBubbleWidth.legacyScrollerWidth
        #expect(scroller > 0)
        #expect(TaoBubbleWidth.incomingGutter == 90 + scroller)
        #expect(TaoBubbleWidth.maxWidth(container: 760, isOutgoing: false) == 670 - scroller)
        #expect(TaoBubbleWidth.maxWidth(container: 1360, isOutgoing: false) == 1270 - scroller)
        // The row's 80 pt opposing spacer fits beside the bubble without squeezing it.
        #expect(TaoBubbleWidth.incomingGutter - scroller >= 80)
    }

    @Test func anIncomingBubbleIsNeverNarrowerThanAnOutgoingOneNorWiderThanTheRow() {
        for width in stride(from: CGFloat(200), through: 1600, by: 40) {
            let incoming = TaoBubbleWidth.maxWidth(container: width, isOutgoing: false)
            #expect(incoming >= TaoBubbleWidth.maxWidth(container: width, isOutgoing: true))
            #expect(incoming <= width)
        }
        // A narrow thread column keeps the outgoing rule, which leaves the row its gutter.
        #expect(TaoBubbleWidth.maxWidth(container: 260, isOutgoing: false) == 182)
    }
}

/// The two compile-time constants the acceptance screenshots decide (spec §4.13). They are pinned
/// here so a later step cannot flip them by accident: the palette is what `mac-07-context-menu`
/// must show, and the eight emoji are the kept quick set.
struct TaoReactionMenuStyleTests {

    @Test func thePaletteIsTheShippedReactionMenuStyle() {
        #expect(TaoReactionMenuStyle.current == .palette)
    }

    /// The Mac draws a palette row only from images: each emoji is a coloured picture of itself.
    @Test func everyPaletteEmojiIsAColouredPicture() {
        for emoji in TaoReactionEmoji.choices {
            let image = TaoEmojiMenuImage.image(for: emoji)
            #expect(!image.isTemplate)
            #expect(image.size.width > 0 && image.size.height > 0)
            #expect(image.accessibilityDescription == emoji)
            #expect(TaoEmojiMenuImage.image(for: emoji) === image)
        }
    }

    @Test func theQuickSetIsTheKeptEightInTheKeptOrder() {
        #expect(TaoReactionEmoji.choices == ["👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏"])
    }
}
