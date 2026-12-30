//
//  TaoIOSMessageText.swift
//  TaoSiOS
//
//  Message text (Textual markdown), the bubble markdown styles of design-spec §4.9, the Select Text
//  sheet of §4.14.1, markdown images and the hermetic Textual loaders.
//
//  Split out of TaoIOSContentView.swift (mechanical split, redesign step 0a-3); step I3 added the
//  bubble styles, the fenced-code reader behind "Copy Code" and the Select Text sheet.
//

import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import PhotosUI
import Speech
import SwiftUI
import Textual
import UIKit
import UniformTypeIdentifiers
import UserNotifications

struct TaoIOSMessageText: View {
    let text: String
    /// Ink bubble or paper bubble: the code background and the link colour differ (spec §2.1).
    var isOutgoing = false
    /// Which bubble this text belongs to, so an inline image can open the viewer as a **single item**
    /// (spec §4.9) and its "Show in Chat" knows where it lives. Nil outside a chat.
    var contactID: String?
    var messageID: UUID?
    /// Step F: the message menu's Copy Image / Save to Photos / Share… need the loaded bytes of an
    /// inline image, which only this view has. Called with the attachment when the message's **only**
    /// image is an inline one, and with nil when the part is torn down (§4.14 image-items rule). The
    /// twin of `MessageText.onInlineImageLoaded` on the Mac.
    var onInlineImageLoaded: ((TaoIOSImageAttachment?) -> Void)?

    /// §4.20: the viewer belongs to the surface, not to a row inside a lazy stack (step I4 replaced
    /// the per-row preview sheet with it).
    @Environment(\.taoIOSMedia) private var media
    /// Opens every link but a copy chip's (`TaoIOSCopyChips`), which this text copies instead.
    @Environment(\.openURL) private var openURL
    @State private var copyConfirmed = false

    /// True when exactly one inline image exists, which is the only case in which its bytes may
    /// stand in for "the message's image" (§4.14). Derived from parts the caller already has: the
    /// parser runs **once** per body pass, not once per reader of it (final audit — `ForEach` and
    /// the `.onChange` below each used to re-scan up to 24 000 bytes of markdown).
    private static func hasSingleInlineImage(_ parts: [TaoIOSMarkdownContentPart]) -> Bool {
        parts.reduce(0) { count, part in
            if case .image = part.kind { return count + 1 }
            return count
        } == 1
    }

    var body: some View {
        let parts = TaoIOSMarkdownImageParser.parts(in: text)
        let singleInlineImage = Self.hasSingleInlineImage(parts)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(parts) { part in
                switch part.kind {
                case .markdown(let markdown):
                    if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        StructuredText(
                            TaoIOSCopyChips.markdown(markdown),
                            parser: TaoIOSBubbleMarkdownParser(isOutgoing: isOutgoing)
                        )
                            // I-CONTENT-01 PRESERVE: inline selection stays on, and must keep
                            // coexisting with the long-press menu and the double-tap.
                            .textual.textSelection(.enabled)
                            .modifier(TaoIOSGuardedMarkdownLoaders())
                    }
                case .image(let reference):
                    TaoIOSMarkdownMessageImage(
                        reference: reference,
                        onLoaded: { attachment in
                            guard singleInlineImage else { return }
                            onInlineImageLoaded?(attachment)
                        }
                    ) { attachment in
                        media.openViewer(TaoIOSMediaViewerTarget(
                            contactID: contactID,
                            // The owning message is known, so Show in Chat and Reply in Thread work
                            // (spec §4.20 lists them with no inline exception) — but §4.9 opens an
                            // inline image as a **single item**, which is what `pagesOverChat: false`
                            // says. Two separate facts, two separate fields (I4 review round 1).
                            messageID: messageID,
                            pagesOverChat: false,
                            attachment: attachment,
                            sourceURL: reference.shareURL,
                            sourceID: inlineSourceID(for: reference)
                        ))
                    }
                }
            }
        }
        .modifier(TaoIOSBubbleMarkdown(isOutgoing: isOutgoing))
        .environment(\.openURL, OpenURLAction { url in
            guard let value = TaoIOSCopyChips.value(of: url) else {
                openURL(url)
                return .handled
            }
            UIPasteboard.general.string = value
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            copyConfirmed = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                copyConfirmed = false
            }
            return .handled
        })
        .overlay(alignment: .topTrailing) {
            if copyConfirmed {
                Text(String(localized: "Copied ✓", comment: "Confirmation after copying"))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.thinMaterial, in: Capsule())
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: copyConfirmed)
        // The image-items rule needs to know when a message **stops** having exactly one inline
        // image (a streaming answer that gains a second one, or loses this one). This is the only
        // honest place to say so: reporting it from the image part's `onDisappear` writes `@State`
        // on the owning bubble while a lazy row is being torn down, and the resulting
        // invalidate → relayout → disappear churn cancelled the part's own `.task` over and over,
        // so the picture never finished loading at all (found in step F's matrix:
        // `ios-07-chat-weather` was a permanent skeleton).
        .onChange(of: singleInlineImage) { _, isSingle in
            if !isSingle { onInlineImageLoaded?(nil) }
        }
    }

    /// The zoom source of one inline image: the message plus the image's own address, so two images
    /// in the same answer do not share a transition source.
    private func inlineSourceID(for reference: TaoIOSMarkdownImageReference) -> String {
        "\(messageID?.uuidString ?? "inline")#\(reference.source.hashValue)"
    }
}

// MARK: - Copy chips (spec §4.9)

/// ``Double backticks`` mark a value to copy — a code, a command, an address, several lines: red and
/// monospaced, and a tap copies exactly what is between them, line breaks included. One or three
/// backticks stay ordinary code. A chip may span lines and even paragraphs, so it is rewritten before
/// Textual parses the message: into a link to `taos-copy:` that carries the value, its text escaped
/// and broken where the value's lines are. `TaoIOSBubbleMarkdownParser` draws it; the message's
/// `openURL` copies it. The twin of Android's `TaoCopyChips`.
enum TaoIOSCopyChips {
    static let scheme = "taos-copy"
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// The value a chip's link carries, or nil for any other link.
    static func value(of url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        return String(url.absoluteString.dropFirst(scheme.count + 1)).removingPercentEncoding
    }

    /// `source` with every chip outside fenced code rewritten as its link.
    static func markdown(_ source: String) -> String {
        let text = source.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.contains("``") else { return text }
        let chars = Array(text)
        let inFence = fencedCode(chars)
        var out = ""
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if inFence[index] || char != "`" {
                if char == "\\", !inFence[index], index + 1 < chars.count {
                    out.append(char); out.append(chars[index + 1]); index += 2; continue
                }
                out.append(char); index += 1; continue
            }
            var run = 0
            while index + run < chars.count, chars[index + run] == "`" { run += 1 }
            guard let close = closing(chars, inFence, run: run, from: index + run) else {
                out += String(repeating: "`", count: run); index += run; continue
            }
            let value = String(chars[(index + run)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            if run == 2, !value.isEmpty {
                // A chip of several lines stands on lines of its own, as it does on Android, where a
                // paragraph keeps its line breaks; here a single break would read as a space.
                let block = value.contains("\n")
                let opensParagraph = out.trimmingCharacters(in: .whitespaces).isEmpty || out.hasSuffix("\n\n")
                if block, !opensParagraph { out += "\u{2028}" }
                out += "[\(linkText(value))](\(scheme):\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""))"
                let rest = chars[(close + run)...].prefix(2)
                if block, rest.first == "\n", rest.dropFirst().first.map({ $0 != "\n" }) ?? false { out += "\u{2028}" }
            } else {
                out += String(chars[index..<(close + run)])
            }
            index = close + run
        }
        return out
    }

    /// Which characters sit on the lines of a fenced code block (fences included).
    private static func fencedCode(_ chars: [Character]) -> [Bool] {
        var inFence = [Bool](repeating: false, count: chars.count)
        var marker: String?
        var start = 0
        while start <= chars.count {
            let end = chars[start...].firstIndex(of: "\n") ?? chars.count
            let line = String(chars[start..<end])
            let indent = line.prefix(while: { $0 == " " })
            let body = line.dropFirst(indent.count)
            let opening: String? = marker == nil && indent.count <= 3
                ? ["```", "~~~"].first(where: { body.hasPrefix($0) }).map { fence in String(body.prefix(while: { $0 == fence.first })) }
                : nil
            if opening != nil || marker != nil {
                for position in start..<end { inFence[position] = true }
            }
            if let opening {
                marker = opening
            } else if let current = marker, body.hasPrefix(current) {
                marker = nil
            }
            start = end + 1
        }
        return inFence
    }

    /// Where a run of exactly `run` backticks closes the span whose text starts at `from`: never
    /// across a fence, and only a chip across a blank line.
    private static func closing(_ chars: [Character], _ inFence: [Bool], run: Int, from: Int) -> Int? {
        var index = from
        while index < chars.count {
            if inFence[index] { return nil }
            if run != 2, chars[index] == "\n", index + 1 < chars.count, chars[index + 1] == "\n" { return nil }
            guard chars[index] == "`" else { index += 1; continue }
            var length = 0
            while index + length < chars.count, chars[index + length] == "`" { length += 1 }
            if length == run { return index }
            index += length
        }
        return nil
    }

    /// The chip's text as Markdown link text on one Markdown line: punctuation escaped, a line's
    /// leading spaces kept as no-break spaces, its lines joined by LINE SEPARATOR, which Text breaks
    /// at (a hard break inside link text is dropped by the parser), an empty one holding a no-break
    /// space.
    private static func linkText(_ value: String) -> String {
        value.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var out = ""
            var leading = true
            for char in line {
                if leading, char == " " { out.append("\u{00A0}"); continue }
                leading = false
                if char.isASCII, char.isPunctuation || char.isSymbol { out.append("\\") }
                out.append(char)
            }
            return out.isEmpty ? "\u{00A0}" : out
        }.joined(separator: "\u{2028}")
    }
}

/// Textual's Markdown, then the bubble's links painted here rather than by `InlineStyle.link`, which
/// would paint the copy chips too: a chip is code in `copyChip` red, any other link the bubble's link
/// colour, underlined.
struct TaoIOSBubbleMarkdownParser: MarkupParser {
    let isOutgoing: Bool

    func attributedString(for input: String) throws -> AttributedString {
        let parsed = try AttributedStringMarkdownParser.markdown(baseURL: nil).attributedString(for: input)
        var output = parsed
        for run in parsed.runs {
            guard let link = run.link else { continue }
            if link.scheme == TaoIOSCopyChips.scheme {
                output[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? []).union(.code)
                output[run.range].foregroundColor = TaoUIColor.copyChip(outgoing: isOutgoing)
            } else {
                output[run.range].foregroundColor = isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText
                output[run.range].underlineStyle = Text.LineStyle.single
            }
        }
        return output
    }
}

// MARK: - Bubble markdown (spec §4.9)

/// The markdown look inside a bubble: the body text style (so Dynamic Type scales it), headings
/// scaled down so a bot's `#` heading cannot shout, code and tables on `codeBackground` scrolling
/// horizontally instead of forcing the bubble wide. The twin of `TaoBubbleMarkdown`, whose one
/// difference is the Mac's fixed 14 pt (spec §6.1).
struct TaoIOSBubbleMarkdown: ViewModifier {
    let isOutgoing: Bool

    func body(content: Content) -> some View {
        content
            .font(.body)
            .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText)
            .textual.inlineStyle(inlineStyle)
            .textual.headingStyle(TaoIOSBubbleHeadingStyle())
            .textual.codeBlockStyle(TaoIOSBubbleCodeBlockStyle(isOutgoing: isOutgoing))
            .textual.blockQuoteStyle(TaoIOSBubbleBlockQuoteStyle())
            .textual.tableStyle(TaoIOSBubbleTableStyle(isOutgoing: isOutgoing))
            .textual.tableCellStyle(TaoIOSBubbleTableCellStyle())
    }

    private var inlineStyle: InlineStyle {
        InlineStyle()
            .code(.monospaced, .fontScale(0.94), .backgroundColor(TaoUIColor.codeBackground(outgoing: isOutgoing)))
            .strong(.fontWeight(.semibold))
            .emphasis(.italic)
            // Links are painted by `TaoIOSBubbleMarkdownParser`, so the copy chips can stay red.
            .link()
    }
}

/// h1 `.title3.semibold`, h2 `.headline`, h3+ `.subheadline.semibold` (spec §4.9).
struct TaoIOSBubbleHeadingStyle: StructuredText.HeadingStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font(for: configuration.headingLevel))
            .textual.blockSpacing(.fontScaled(top: 1.0, bottom: 0.4))
    }

    private func font(for level: Int) -> Font {
        switch level {
        case 1:
            return .title3.weight(.semibold)
        case 2:
            return .headline
        default:
            return .subheadline.weight(.semibold)
        }
    }
}

/// Fenced code: `codeBackground`, radius 8, `.callout.monospaced()`, scrolling horizontally inside
/// the bubble (`Overflow`, which Textual requires instead of a bare horizontal `ScrollView` so text
/// selection keeps working).
struct TaoIOSBubbleCodeBlockStyle: StructuredText.CodeBlockStyle {
    let isOutgoing: Bool

    func makeBody(configuration: Configuration) -> some View {
        Overflow {
            configuration.label
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, TaoUIMetrics.space[3])
                .padding(.horizontal, TaoUIMetrics.space[4])
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TaoUIColor.codeBackground(outgoing: isOutgoing))
        )
        .textual.blockSpacing(.fontScaled(top: 0.6, bottom: 0.4))
    }
}

/// A 3 pt `accentText` @ 60 % bar, no background box (spec §4.9).
struct TaoIOSBubbleBlockQuoteStyle: StructuredText.BlockQuoteStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.leading, TaoUIMetrics.space[4])
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(TaoUIColor.accentText.opacity(0.6))
                    .frame(width: 3)
            }
    }
}

/// A table cell: semibold in the header row, otherwise regular. The header's `codeBackground` band is
/// **not** painted here — see `TaoIOSBubbleTableStyle`.
struct TaoIOSBubbleTableCellStyle: StructuredText.TableCellStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(configuration.row == 0 ? .semibold : .regular)
            .textual.padding(.fontScaled(0.5))
    }
}

/// The table of a bubble: Textual's horizontal-overflow behaviour (§4.9 "inside a horizontal
/// `ScrollView`") with the header row on `codeBackground`.
///
/// The band is painted from the **table layout**, not from the header cells. Textual lays a table out
/// in a `Grid` whose column widths come from the widest cell of each column, and a header cell is
/// placed at `.gridColumnAlignment(…)` hugging its own text — so a per-cell background broke the grey
/// stripe into one detached patch per column wherever a header word was shorter than the body cells
/// under it (I3 review round 1). Giving the header cells `maxWidth: .infinity` does join the band, but
/// it also makes every column flexible: the `Grid` then splits the width evenly and wraps cells that
/// used to fit on one line. `tableBackground` fills `rowBounds(0)` behind the whole row and leaves
/// column sizing exactly as it was.
///
/// Everything else is `StructuredText.OverflowTableStyle` verbatim (that style is bundled, and a
/// bundled style cannot be wrapped), including its grid-line colour, so only the header band changed.
struct TaoIOSBubbleTableStyle: StructuredText.TableStyle {
    let isOutgoing: Bool

    private static let borderWidth: CGFloat = 1
    private static let relativeWidth: CGFloat = 1.5
    /// Textual's own `DynamicColor.grayTertiary`, which is internal to the package.
    private static let gridLine = Color(taoLight: 0xF0F0_F0FF, dark: 0x4242_42FF)

    func makeBody(configuration: Configuration) -> some View {
        Overflow { state in
            let maxWidth = state.containerWidth.map { $0 * Self.relativeWidth }
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: maxWidth, alignment: .leading)
                .textual.tableBackground { layout in
                    Canvas { context, _ in
                        guard layout.numberOfRows > 0, layout.numberOfColumns > 0 else { return }
                        context.fill(
                            Path(layout.rowBounds(0).integral),
                            with: .style(TaoUIColor.codeBackground(outgoing: isOutgoing))
                        )
                    }
                }
                .textual.tableOverlay { layout in
                    Canvas { context, _ in
                        for divider in layout.dividers() {
                            context.fill(Path(divider), with: .style(Self.gridLine))
                        }
                    }
                }
                .padding(Self.borderWidth)
        }
        .textual.tableCellSpacing(horizontal: Self.borderWidth, vertical: Self.borderWidth)
        .textual.blockSpacing(.fontScaled(top: 1.6, bottom: 1.6))
    }
}

/// The fenced code blocks of a message, for the "Copy Code" menu item (§4.14.1 item 7).
///
/// Deliberately simple: the parser is line-based and only looks for ``` / ~~~ fences, which is what
/// the message renderer shows as a code block. The twin of `TaoFencedCode`.
enum TaoIOSFencedCode {
    /// The bubble's context menu asks for this on **every** body pass, so the scan is memoised per
    /// text like the markdown parse is (G-37).
    private static let memo: NSCache<NSNumber, NSString> = {
        let cache = NSCache<NSNumber, NSString>()
        cache.countLimit = 600
        return cache
    }()
    private static let noCode = "\u{0}" as NSString

    static func code(in text: String) -> String? {
        let key = NSNumber(value: text.hashValue)
        if let cached = memo.object(forKey: key) {
            return cached == noCode ? nil : cached as String
        }
        let scanned = scan(text)
        memo.setObject((scanned as NSString?) ?? noCode, forKey: key)
        return scanned
    }

    /// Every fenced block of the message, joined by blank lines — nil when there is none.
    private static func scan(_ text: String) -> String? {
        var blocks: [String] = []
        var current: [String] = []
        var fence: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if trimmed.hasPrefix(open) {
                    blocks.append(current.joined(separator: "\n"))
                    current = []
                    fence = nil
                } else {
                    current.append(line)
                }
            } else if trimmed.hasPrefix("```") {
                fence = "```"
            } else if trimmed.hasPrefix("~~~") {
                fence = "~~~"
            }
        }
        // An unterminated fence still holds code the user asked to copy.
        if fence != nil, !current.isEmpty {
            blocks.append(current.joined(separator: "\n"))
        }
        let joined = blocks.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return joined.isEmpty ? nil : joined
    }
}

// MARK: - Select Text (§4.14.1 item 3)

/// What the Select Text sheet shows. `Identifiable` so the timeline can host one `.sheet(item:)`
/// rather than a sheet per row.
struct TaoIOSSelectTextTarget: Identifiable {
    let id = UUID()
    let text: String
}

/// The whole message, selectable, with **Copy** — the second door for long messages that inline
/// selection inside a scrolling bubble makes awkward (spec §4.8.6).
struct TaoIOSSelectTextSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var didCopy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.body)
                    .foregroundStyle(TaoUIColor.incomingText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(TaoUIMetrics.space[6])
            }
            .background(TaoUIColor.chatBackground)
            .navigationTitle(Text(String(
                localized: "Select Text",
                comment: "Message context menu item that opens the selectable full text"
            )))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // A word, not a glyph: §5.4's must-show line for `ios-19-select-text` is
                    // "selectable full text + Copy". iOS 26's toolbar button style wins over a
                    // `Label`'s `.labelStyle(.titleAndIcon)` and renders `doc.on.doc` alone, so this
                    // is a text-only button — the same shape as "Done" on the trailing side.
                    Button(didCopy
                        ? String(localized: "Copied ✓", comment: "Confirmation after copying")
                        : String(localized: "Copy", comment: "Message context menu item")
                    ) {
                        UIPasteboard.general.string = text
                        didCopy = true
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done", comment: "Closes the Select Text sheet")) {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

/// The twin of the Mac's `MarkdownMessageImage`: a `data:` picture decodes on render; a
/// remote one shows "Show image · <host>" and is fetched only on a tap, through
/// `TaoLinkPreviewFetcher.image`, or opens in the browser when link previews are off.
struct TaoIOSMarkdownMessageImage: View {
    @Environment(\.taoScope) private var scope
    let reference: TaoIOSMarkdownImageReference
    /// Reports the loaded bytes to the row, for the message menu's image items (§4.14).
    var onLoaded: ((TaoIOSImageAttachment?) -> Void)?
    let open: (TaoIOSImageAttachment) -> Void
    @State private var loadState = TaoIOSMarkdownImageLoadState.idle
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            switch loadState {
            case .awaitingTap(let host):
                Button(action: tapped) {
                    Label(TaoMarkdownImagePolicy.showLabel(host: host), systemImage: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TaoMarkdownImagePolicy.showLabel(host: host))
            case .idle, .loading:
                // §4.9: a 200 × 140 radius-12 skeleton on `codeBackground` while it loads.
                ProgressView()
                    .frame(width: 200, height: 140)
                    .background(TaoUIColor.codeBackground(outgoing: false))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            case .loaded(let attachment):
                TaoIOSInlineMarkdownImage(attachment: attachment) {
                    open(attachment)
                }
                // The kept a11y wording: "Open <alt or filename>" (I-CONTENT-02 PRESERVE).
                .accessibilityLabel("Open \(reference.accessibilityName)")
            case .failed:
                Label("Image unavailable", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .task(id: reference.source) {
            await load()
        }
    }

    @MainActor
    private func load() async {
        switch TaoMarkdownImagePolicy.of(reference.source) {
        case .inline:
            loadState = .loading
            do {
                let attachment = try await reference.loadAttachment()
                loadState = .loaded(attachment)
                onLoaded?(attachment)
            } catch {
                loadState = .failed
                onLoaded?(nil)
            }
        case .onTap(let host):
            // Tapped earlier in this run: shown again without another fetch.
            if let attachment = reference.tappedAttachment(in: scope.tappedImages) {
                loadState = .loaded(attachment)
                onLoaded?(attachment)
            } else {
                loadState = .awaitingTap(host)
                onLoaded?(nil)
            }
        case .unsupported:
            loadState = .failed
            onLoaded?(nil)
        }
    }

    private func tapped() {
        switch TaoMarkdownImagePolicy.tap(
            linkPreviews: scope.settings.linkPreviews,
            hermetic: TaoIOSLaunchEnvironment.isHermetic
        ) {
        case .openInBrowser:
            if let url = reference.shareURL { openURL(url) }
        case .unavailable:
            loadState = .failed
        case .fetch:
            loadState = .loading
            Task { @MainActor in
                if let attachment = await reference.loadRemoteAttachment(keeping: scope.tappedImages) {
                    loadState = .loaded(attachment)
                    onLoaded?(attachment)
                } else {
                    loadState = .failed
                    onLoaded?(nil)
                }
            }
        }
    }
}

enum TaoIOSMarkdownImageLoadState {
    case idle
    /// A remote image waiting for a tap; the host it would come from.
    case awaitingTap(String)
    case loading
    case loaded(TaoIOSImageAttachment)
    case failed
}

/// Textual never fetches an image, on any launch. `TaoIOSMarkdownImageParser` splits out
/// inline images — a remote one waits for a tap — but a reference-style image (or one with brackets
/// in its alt text) reaches `StructuredText`, whose stock loaders download with their own
/// URLSession on render. Swapped for the inline images' rule: `data:` decodes in process, anything
/// else is not loaded.
struct TaoIOSGuardedMarkdownLoaders: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textual.imageAttachmentLoader(TaoIOSOfflineAttachmentLoader(fallback: .image()))
            .textual.emojiAttachmentLoader(TaoIOSOfflineAttachmentLoader(fallback: .emoji()))
    }
}

/// Hands `data:` URLs to Textual's stock loader, which decodes them in process without a socket,
/// and refuses every other URL, so none reaches the network.
nonisolated struct TaoIOSOfflineAttachmentLoader<Fallback: AttachmentLoader>: AttachmentLoader {
    let fallback: Fallback

    func attachment(
        for url: URL,
        text: String,
        environment: ColorEnvironmentValues
    ) async throws -> Fallback.Attachment {
        guard url.scheme?.lowercased() == "data" else {
            throw URLError(.unsupportedURL)
        }
        return try await fallback.attachment(for: url, text: text, environment: environment)
    }
}

struct TaoIOSMarkdownContentPart: Identifiable {
    enum Kind {
        case markdown(String)
        case image(TaoIOSMarkdownImageReference)
    }

    let id: Int
    let kind: Kind
}

struct TaoIOSMarkdownImageReference: Hashable {
    var altText: String
    var source: String

    var accessibilityName: String {
        altText.nilIfEmpty ?? filename
    }

    var filename: String {
        if source.lowercased().hasPrefix("data:") {
            return filenameFromAltText()
        }
        if let url = URL(string: source),
           let name = url.lastPathComponent.removingPercentEncoding?.nilIfEmpty ?? url.lastPathComponent.nilIfEmpty {
            return name
        }
        return filenameFromAltText()
    }

    var mimeType: String {
        if let dataMimeType {
            return dataMimeType
        }
        if let url = URL(string: source),
           let ext = url.pathExtension.nilIfEmpty,
           let type = UTType(filenameExtension: ext),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "image"
    }

    var shareURL: URL? {
        guard let url = URL(string: source),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// A `data:` image, decoded in process. A remote one is never loaded here: it waits for
    /// a tap and comes through `loadRemoteAttachment()`.
    func loadAttachment() async throws -> TaoIOSImageAttachment {
        let data = try await imageData()
        guard UIImage(data: data) != nil else {
            throw TaoIOSMarkdownImageError.invalidImage
        }
        return TaoIOSImageAttachment(filename: filename, mimeType: mimeType, data: data)
    }

    /// The tapped remote image, through the guarded fetcher (public `https` only, re-encoded), kept
    /// for the rest of the run. Nil when it is refused or is not a picture.
    @MainActor
    func loadRemoteAttachment(keeping tapped: TaoTappedImageMemory) async -> TaoIOSImageAttachment? {
        guard case .onTap = TaoMarkdownImagePolicy.of(source),
              !TaoIOSLaunchEnvironment.isHermetic,
              let image = await TaoLinkPreviewFetcher.image(source) else { return nil }
        tapped.store(image, for: source)
        return tappedAttachment(in: tapped)
    }

    /// The remote image if it was tapped earlier in this run.
    @MainActor
    func tappedAttachment(in tapped: TaoTappedImageMemory) -> TaoIOSImageAttachment? {
        guard let image = tapped.image(for: source) else { return nil }
        return TaoIOSImageAttachment(filename: filename, mimeType: image.mimeType, data: image.data)
    }

    private var dataMimeType: String? {
        guard source.lowercased().hasPrefix("data:"),
              let comma = source.firstIndex(of: ",") else { return nil }
        let metadata = String(source[source.index(source.startIndex, offsetBy: 5)..<comma])
        let mime = metadata
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .nilIfEmpty
        return mime
    }

    private func imageData() async throws -> Data {
        // Only a `data:` image is read without a tap; nothing here ever reaches the network.
        guard source.lowercased().hasPrefix("data:") else { throw TaoIOSMarkdownImageError.invalidURL }
        return try dataURLImageData()
    }

    private func dataURLImageData() throws -> Data {
        guard let comma = source.firstIndex(of: ",") else {
            throw TaoIOSMarkdownImageError.invalidURL
        }
        let metadata = source[..<comma].lowercased()
        let payload = String(source[source.index(after: comma)...])
        guard metadata.contains(";base64"),
              let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]) else {
            throw TaoIOSMarkdownImageError.invalidImage
        }
        return data
    }

    private func filenameFromAltText() -> String {
        let base = altText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty?
            .components(separatedBy: CharacterSet(charactersIn: "/\\:"))
            .joined(separator: "-")
            ?? "markdown-image"
        let ext: String
        switch mimeType.lowercased() {
        case "image/png":
            ext = "png"
        case "image/jpeg", "image/jpg":
            ext = "jpg"
        case "image/gif":
            ext = "gif"
        case "image/webp":
            ext = "webp"
        case "image/heic":
            ext = "heic"
        default:
            ext = "img"
        }
        return base.contains(".") ? base : "\(base).\(ext)"
    }
}

enum TaoIOSMarkdownImageError: Error {
    case invalidURL
    case invalidImage
    case invalidResponse
}

enum TaoIOSMarkdownImageParser {
    static func parts(in source: String) -> [TaoIOSMarkdownContentPart] {
        var parts: [TaoIOSMarkdownContentPart] = []
        var searchStart = source.startIndex
        var textStart = source.startIndex
        var nextID = 0

        while let marker = source.range(of: "![", range: searchStart..<source.endIndex) {
            if isEscaped(marker.lowerBound, in: source) {
                searchStart = marker.upperBound
                continue
            }
            guard let altEnd = closingBracket(in: source, from: marker.upperBound),
                  let openParen = source.index(altEnd, offsetBy: 1, limitedBy: source.endIndex),
                  openParen < source.endIndex,
                  source[openParen] == "(",
                  let closeParen = closingParen(in: source, from: source.index(after: openParen)),
                  let imageSource = imageSource(from: String(source[source.index(after: openParen)..<closeParen])) else {
                searchStart = marker.upperBound
                continue
            }

            appendMarkdown(String(source[textStart..<marker.lowerBound]), to: &parts, nextID: &nextID)
            parts.append(
                TaoIOSMarkdownContentPart(
                    id: nextID,
                    kind: .image(
                        TaoIOSMarkdownImageReference(
                            altText: String(source[marker.upperBound..<altEnd]),
                            source: imageSource
                        )
                    )
                )
            )
            nextID += 1
            textStart = source.index(after: closeParen)
            searchStart = textStart
        }

        appendMarkdown(String(source[textStart..<source.endIndex]), to: &parts, nextID: &nextID)
        return parts.isEmpty ? [TaoIOSMarkdownContentPart(id: 0, kind: .markdown(source))] : parts
    }

    private static func appendMarkdown(
        _ markdown: String,
        to parts: inout [TaoIOSMarkdownContentPart],
        nextID: inout Int
    ) {
        guard !markdown.isEmpty else { return }
        parts.append(TaoIOSMarkdownContentPart(id: nextID, kind: .markdown(markdown)))
        nextID += 1
    }

    private static func closingBracket(in source: String, from start: String.Index) -> String.Index? {
        var index = start
        while index < source.endIndex {
            if source[index] == "]", !isEscaped(index, in: source) {
                return index
            }
            index = source.index(after: index)
        }
        return nil
    }

    private static func closingParen(in source: String, from start: String.Index) -> String.Index? {
        var index = start
        var depth = 0
        while index < source.endIndex {
            let character = source[index]
            if character == "\\" {
                guard let next = source.index(index, offsetBy: 1, limitedBy: source.endIndex),
                      next < source.endIndex else { return nil }
                index = source.index(after: next)
                continue
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                if depth == 0 {
                    return index
                }
                depth -= 1
            }
            index = source.index(after: index)
        }
        return nil
    }

    private static func imageSource(from destination: String) -> String? {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("<"), let close = trimmed.firstIndex(of: ">") {
            return String(trimmed[trimmed.index(after: trimmed.startIndex)..<close]).nilIfEmpty
        }
        return trimmed
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init)?
            .nilIfEmpty
    }

    private static func isEscaped(_ index: String.Index, in source: String) -> Bool {
        var cursor = index
        var slashCount = 0
        while cursor > source.startIndex {
            cursor = source.index(before: cursor)
            guard source[cursor] == "\\" else { break }
            slashCount += 1
        }
        return slashCount % 2 == 1
    }
}


// MARK: - Message text size (Settings › Chats)

/// The chats' text size on iOS: "System" follows Dynamic Type; any other choice pins the bubbles to
/// that size, and only the bubbles — the rest of the app keeps the system setting.
enum TaoIOSMessageTextSize {
    /// `@AppStorage` key; 0 = System, otherwise `options[value - 1]`. Per device.
    static let key = "taos.messageTextSize"
    static let options: [DynamicTypeSize] = [
        .xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge,
        .accessibility1, .accessibility2, .accessibility3,
    ]

    static func size(for value: Int) -> DynamicTypeSize? {
        options.indices.contains(value - 1) ? options[value - 1] : nil
    }

    static func label(for value: Int) -> String {
        guard let size = size(for: value) else {
            return String(localized: "System", comment: "Message text size: follow the system text size")
        }
        switch size {
        case .xSmall: return String(localized: "Extra Small", comment: "Message text size")
        case .small: return String(localized: "Small", comment: "Message text size")
        case .medium: return String(localized: "Medium", comment: "Message text size")
        case .large: return String(localized: "Default", comment: "Message text size: the iOS default")
        case .xLarge: return String(localized: "Large", comment: "Message text size")
        case .xxLarge: return String(localized: "Extra Large", comment: "Message text size")
        case .xxxLarge: return String(localized: "Huge", comment: "Message text size")
        case .accessibility1: return String(localized: "Larger Accessibility 1", comment: "Message text size")
        case .accessibility2: return String(localized: "Larger Accessibility 2", comment: "Message text size")
        default: return String(localized: "Larger Accessibility 3", comment: "Message text size")
        }
    }
}

/// Applied to each bubble row (not inside it): the row reads `dynamicTypeSize` for its footer
/// layout, and a modifier on the row itself is what sets the environment it reads.
struct TaoIOSMessageTextSizeModifier: ViewModifier {
    @AppStorage(TaoIOSMessageTextSize.key) private var value = 0

    func body(content: Content) -> some View {
        if let size = TaoIOSMessageTextSize.size(for: value) {
            content.dynamicTypeSize(size)
        } else {
            content
        }
    }
}
