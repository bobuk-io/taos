//
//  TaoMessageText.swift
//  TaoS
//
//  Message text (Textual markdown), large-text fallback, markdown images and the hermetic Textual loaders.
//  Split out of ContentView.swift (mechanical split, redesign step 0a-3).
//

import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreImage.CIFilterBuiltins
import CoreText
import PhotosUI
import Speech
import SwiftUI
import Textual
import UniformTypeIdentifiers
import UserNotifications

struct MessageText: View {
    let text: String
    /// Ink bubble or paper bubble: the code background and the link colour differ (spec §2.1).
    var isOutgoing = false
    /// The bubble folds this text itself (§4.9.2), so a large one is drawn open, without its preview.
    var opensLargeText = false
    /// The anchor a click-and-hold on an inline image points its share picker at (§4.14.2 item 13).
    var shareAnchor: TaoSharingAnchorBox?
    /// M4: the message menu's Copy Image needs the loaded bytes of an inline image, which only this
    /// view has. Called with the attachment when the message's **only** image is an inline one, and
    /// with nil when the part is torn down (§4.14 image-items rule).
    var onInlineImageLoaded: ((TaoImageAttachment?) -> Void)?
    @Environment(\.taoQuickLook) private var quickLook
    @Environment(\.taoYouTubePlayerHosted) private var playerHosted

    /// True when exactly one inline image exists, which is the only case in which its bytes may
    /// stand in for "the message's image" (§4.14). Derived from parts the caller already has: the
    /// parser runs **once** per body pass, not once per reader of it (final audit — `ForEach` and
    /// the `.onChange` below each used to re-scan up to 24 000 bytes of markdown).
    private static func hasSingleInlineImage(_ parts: [TaoMarkdownContentPart]) -> Bool {
        parts.reduce(0) { count, part in
            if case .image = part.kind { return count + 1 }
            return count
        } == 1
    }

    var body: some View {
        Group {
            if shouldUsePlainTextRenderer {
                LargePlainMessageText(text: text, isOutgoing: isOutgoing, isAlwaysOpen: opensLargeText)
            } else {
                formattedMarkdownBody
            }
        }
        // The scheme filter sits on the text itself, so every window that shows a message —
        // the detached Thread window too, which has no root filter of its own — opens only safe
        // links outside, and `taos://` ones through the app's own handling.
        .environment(\.openURL, OpenURLAction { url in
            TaoYouTubePresenter.shared.handle(url, playerHosted: playerHosted)
        })
    }

    private var shouldUsePlainTextRenderer: Bool {
        text.utf8.count > TaoLargeMessageTextLimits.formattedMarkdownMaxBytes
            || lineBreakCountExceedsFormattedLimit
    }

    private var lineBreakCountExceedsFormattedLimit: Bool {
        var count = 0
        for byte in text.utf8 where byte == 10 {
            count += 1
            if count > TaoLargeMessageTextLimits.formattedMarkdownMaxLineBreaks {
                return true
            }
        }
        return false
    }

    private var formattedMarkdownBody: some View {
        let parts = TaoMarkdownImageParser.parts(in: text)
        let singleInlineImage = Self.hasSingleInlineImage(parts)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(parts) { part in
                switch part.kind {
                case .markdown(let markdown):
                    if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        StructuredText(markdown: markdown)
                            .textual.textSelection(.enabled)
                            .modifier(TaoGuardedTextualAttachmentLoaders())
                    }
                case .image(let reference):
                    MarkdownMessageImage(
                        reference: reference,
                        shareAnchor: shareAnchor,
                        // M-CONTENT-03 **Changed** (G-24): the tap opens Quick Look instead of the
                        // preview sheet. A single item — an inline image belongs to no attachment
                        // list, so there is nothing to page through (§4.20).
                        open: { attachment in quickLook(.image(attachment)) },
                        onLoaded: { attachment in
                            guard singleInlineImage else { return }
                            onInlineImageLoaded?(attachment)
                        }
                    )
                }
            }
        }
        .modifier(TaoBubbleMarkdown(isOutgoing: isOutgoing))
        // The image-items rule needs to know when a message **stops** having exactly one inline
        // image (a streaming answer that gains a second one, or loses this one). This is the only
        // honest place to say so: reporting it from the image part's `onDisappear` writes `@State`
        // on the owning bubble while a lazy row is being torn down, and on iOS the resulting
        // invalidate → relayout → disappear churn cancelled the part's own `.task` over and over,
        // so the picture never finished loading at all (found in step F's matrix). The Mac never
        // showed the symptom, but it carried the same shape; both twins now clear on the parse.
        .onChange(of: singleInlineImage) { _, isSingle in
            if !isSingle { onInlineImageLoaded?(nil) }
        }
    }
}

// MARK: - Bubble markdown (spec §4.9)

extension EnvironmentValues {
    /// The message text size of every bubble in a window, from Settings › General › Chats.
    @Entry var taoMessageFontSize: CGFloat = TaoBubbleMarkdown.defaultFontSize
}

/// Reads the stored message text size once per window root and hands it down the environment, so a
/// change in Settings reaches every open chat and thread at once.
struct TaoMessageFontSizeReader: ViewModifier {
    @AppStorage(TaoBubbleMarkdown.fontSizeKey) private var size = Double(TaoBubbleMarkdown.defaultFontSize)

    func body(content: Content) -> some View {
        content.environment(\.taoMessageFontSize, TaoBubbleMarkdown.clamped(size))
    }
}

/// The markdown look inside a bubble: message text is a fixed **14 pt** on the Mac (§6.1), headings
/// are scaled down so a bot's `#` heading cannot shout, code and tables sit on `codeBackground` and
/// scroll horizontally instead of forcing the bubble wide.
struct TaoBubbleMarkdown: ViewModifier {
    let isOutgoing: Bool
    @Environment(\.taoMessageFontSize) private var fontSize

    /// The Mac's default message text size (§6.1); Settings › General › Chats can change it.
    static let defaultFontSize: CGFloat = 14
    /// `@AppStorage` key of the chosen size, in points. Per device, like the other view preferences.
    static let fontSizeKey = "taos.messageFontSize"
    static let fontSizeOptions: [CGFloat] = [12, 13, 14, 15, 16, 18, 20, 22]

    static func clamped(_ size: Double) -> CGFloat {
        min(max(CGFloat(size), fontSizeOptions.first!), fontSizeOptions.last!)
    }

    func body(content: Content) -> some View {
        content
            .font(.system(size: fontSize))
            .textual.inlineStyle(inlineStyle)
            .textual.headingStyle(TaoBubbleHeadingStyle(fontSize: fontSize))
            .textual.codeBlockStyle(TaoBubbleCodeBlockStyle(isOutgoing: isOutgoing))
            .textual.blockQuoteStyle(TaoBubbleBlockQuoteStyle())
            .textual.tableStyle(TaoBubbleTableStyle(isOutgoing: isOutgoing))
            .textual.tableCellStyle(TaoBubbleTableCellStyle())
    }

    private var inlineStyle: InlineStyle {
        InlineStyle()
            .code(.monospaced, .fontScale(0.94), .backgroundColor(TaoUIColor.codeBackground(outgoing: isOutgoing)))
            .strong(.fontWeight(.semibold))
            .emphasis(.italic)
            .link(.foregroundColor(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText), .underlineStyle(.single))
    }
}

/// h1 `.title3.semibold`, h2 `.headline`, h3+ `.subheadline.semibold` (spec §4.9) — relative to the
/// bubble's 14 pt, so a heading stays a heading without becoming a poster.
struct TaoBubbleHeadingStyle: StructuredText.HeadingStyle {
    var fontSize = TaoBubbleMarkdown.defaultFontSize

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font(for: configuration.headingLevel))
            .textual.blockSpacing(.fontScaled(top: 1.0, bottom: 0.4))
    }

    private func font(for level: Int) -> Font {
        switch level {
        case 1:
            return .system(size: fontSize * 1.3, weight: .semibold)
        case 2:
            return .system(size: fontSize * 1.12, weight: .semibold)
        default:
            return .system(size: fontSize, weight: .semibold)
        }
    }
}

/// Fenced code: `codeBackground`, radius 8, `.callout.monospaced()`, scrolling horizontally inside
/// the bubble (`Overflow`, which Textual requires instead of a bare horizontal `ScrollView` so text
/// selection keeps working).
struct TaoBubbleCodeBlockStyle: StructuredText.CodeBlockStyle {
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
struct TaoBubbleBlockQuoteStyle: StructuredText.BlockQuoteStyle {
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
/// **not** painted here — see `TaoBubbleTableStyle`.
struct TaoBubbleTableCellStyle: StructuredText.TableCellStyle {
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
/// under it (I3 review round 1; the Mac had the identical shape and this is its S1 mirror). Giving the
/// header cells `maxWidth: .infinity` does join the band, but it also makes every column flexible: the
/// `Grid` then splits the width evenly and wraps cells that used to fit on one line. `tableBackground`
/// fills `rowBounds(0)` behind the whole row and leaves column sizing exactly as it was.
///
/// Everything else is `StructuredText.OverflowTableStyle` verbatim (that style is bundled, and a
/// bundled style cannot be wrapped), including its grid-line colour, so only the header band changed.
struct TaoBubbleTableStyle: StructuredText.TableStyle {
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

/// The fenced code blocks of a message, for the "Copy Code" menu item (§4.14.2 item 7).
///
/// Deliberately simple: the parser is line-based and only looks for ``` / ~~~ fences, which is what
/// the message renderer shows as a code block.
enum TaoFencedCode {
    /// Every fenced block of the message, joined by blank lines — nil when there is none.
    static func code(in text: String) -> String? {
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

enum TaoLargeMessageTextLimits {
    static let formattedMarkdownMaxBytes = 24_000
    static let formattedMarkdownMaxLineBreaks = 240
    static let collapsedPreviewCharacters = 4_000
}

/// The Mac's large-message fallback (M-CONTENT-04, spec §4.9): a huge bot answer would stall the
/// markdown renderer, so it shows a plain preview with a fade and three accent buttons. The preview
/// is now cut at the last whitespace (`TaoLargeTextPreview`), so it never ends mid-word.
struct LargePlainMessageText: View {
    @Environment(\.taoMessageFontSize) private var fontSize
    let text: String
    var isOutgoing = false
    /// The bubble has its own Show Less (§4.9.2).
    var isAlwaysOpen = false
    @State private var isExpanded = false

    /// The height of the fade into the bubble colour at the foot of the preview.
    private static let fadeHeight: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
            if isExpanded || isAlwaysOpen {
                LargePlainTextView(text: text)
                    .frame(minHeight: 180, idealHeight: 320, maxHeight: 520)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                    }
            } else {
                Text(collapsedPreview)
                    .font(.system(size: fontSize))
                    .textSelection(.enabled)
                    .overlay(alignment: .bottom) { fade }
            }

            HStack(spacing: TaoUIMetrics.space[4]) {
                if !isAlwaysOpen {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        Label(
                            isExpanded
                                ? String(localized: "Collapse", comment: "Large-text fallback button")
                                : String(localized: "Show Full Text", comment: "Large-text fallback button"),
                            systemImage: isExpanded ? "chevron.up" : "chevron.down"
                        )
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }

                Button {
                    copyFullText()
                } label: {
                    Label("Copy Text", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            .font(.caption)
            .foregroundStyle(TaoUIColor.accentText)
        }
    }

    /// The bottom of the preview fades into the bubble it sits on, so the cut reads as "there is
    /// more" rather than as the end of the message.
    @ViewBuilder
    private var fade: some View {
        LinearGradient(
            colors: [
                bubbleColor.opacity(0),
                bubbleColor,
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: Self.fadeHeight)
        .allowsHitTesting(false)
    }

    private var bubbleColor: Color {
        isOutgoing ? TaoUIColor.outgoingBubble : TaoUIColor.incomingBubble
    }

    private var collapsedPreview: String {
        TaoLargeTextPreview.cut(text, limit: TaoLargeMessageTextLimits.collapsedPreviewCharacters)
    }

    private func copyFullText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct LargePlainTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              textView.string != text else { return }
        textView.string = text
    }
}

/// An image written into the markdown (`![alt](…)`). Its states are the ones of §4.9: a
/// 200 × 140 radius-12 skeleton while it loads, the kept "Image unavailable" label when it fails, and
/// the picture itself at the bubble's full width, up to `imageMaxDrawnEdge`, once it is there — plus,
/// for a remote one, "Show image · <host>" until it is tapped (`TaoMarkdownImagePolicy`): a
/// `data:` picture decodes on render, a remote one is fetched only on a tap, through
/// `TaoLinkPreviewFetcher.image`, or opens in the browser when link previews are off.
struct MarkdownMessageImage: View {
    @Environment(\.taoScope) private var scope
    let reference: TaoMarkdownImageReference
    var shareAnchor: TaoSharingAnchorBox?
    let open: (TaoImageAttachment) -> Void
    /// Reports the loaded bytes to the row, for the message menu's Copy Image (§4.14).
    var onLoaded: ((TaoImageAttachment?) -> Void)?
    @State private var loadState = TaoMarkdownImageLoadState.idle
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
                        .background(TaoUIColor.codeBackground(outgoing: false))
                        .clipShape(RoundedRectangle(cornerRadius: TaoMediaMetrics.inlineImageRadius, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(reference.source)
                .accessibilityLabel(TaoMarkdownImagePolicy.showLabel(host: host))
            case .idle, .loading:
                ProgressView()
                    .frame(
                        width: TaoMediaMetrics.inlineImageSkeleton.width,
                        height: TaoMediaMetrics.inlineImageSkeleton.height
                    )
                    .background(TaoUIColor.codeBackground(outgoing: false))
                    .clipShape(RoundedRectangle(cornerRadius: TaoMediaMetrics.inlineImageRadius, style: .continuous))
            case .loaded(let attachment):
                InteractiveMessageImage(
                    attachment: attachment,
                    sourceURL: reference.shareURL,
                    // §4.9: a loaded inline image runs the full width of the bubble — up to the edge
                    // it is decoded to, since an incoming bubble can be far wider (§4.8.1).
                    fit: CGSize(width: TaoMediaMetrics.imageMaxDrawnEdge, height: TaoMediaMetrics.imageFit.height),
                    shareAnchor: shareAnchor
                ) {
                    open(attachment)
                }
                .clipShape(RoundedRectangle(cornerRadius: TaoMediaMetrics.inlineImageRadius, style: .continuous))
                .accessibilityLabel("Open \(reference.accessibilityName)")
            case .failed:
                Label("Image unavailable", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(TaoUIColor.codeBackground(outgoing: false))
                    .clipShape(RoundedRectangle(cornerRadius: TaoMediaMetrics.inlineImageRadius, style: .continuous))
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
            hermetic: TaoClientLaunchEnvironment.current.isHermetic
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

enum TaoMarkdownImageLoadState {
    case idle
    /// A remote image waiting for a tap; the host it would come from.
    case awaitingTap(String)
    case loading
    case loaded(TaoImageAttachment)
    case failed
}

struct TaoMarkdownContentPart: Identifiable {
    enum Kind {
        case markdown(String)
        case image(TaoMarkdownImageReference)
    }

    let id: Int
    let kind: Kind
}

struct TaoMarkdownImageReference: Hashable {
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
    func loadAttachment() async throws -> TaoImageAttachment {
        let data = try await imageData()
        guard NSImage(data: data) != nil else {
            throw TaoMarkdownImageError.invalidImage
        }
        return TaoImageAttachment(filename: filename, mimeType: mimeType, data: data)
    }

    /// The tapped remote image, through the guarded fetcher (public `https` only, re-encoded), kept
    /// for the rest of the run. Nil when it is refused or is not a picture.
    @MainActor
    func loadRemoteAttachment(keeping tapped: TaoTappedImageMemory) async -> TaoImageAttachment? {
        guard case .onTap = TaoMarkdownImagePolicy.of(source),
              !TaoClientLaunchEnvironment.current.isHermetic,
              let image = await TaoLinkPreviewFetcher.image(source) else { return nil }
        tapped.store(image, for: source)
        return tappedAttachment(in: tapped)
    }

    /// The remote image if it was tapped earlier in this run.
    @MainActor
    func tappedAttachment(in tapped: TaoTappedImageMemory) -> TaoImageAttachment? {
        guard let image = tapped.image(for: source) else { return nil }
        return TaoImageAttachment(filename: filename, mimeType: image.mimeType, data: image.data)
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
        guard source.lowercased().hasPrefix("data:") else { throw TaoMarkdownImageError.invalidURL }
        return try dataURLImageData()
    }

    private func dataURLImageData() throws -> Data {
        guard let comma = source.firstIndex(of: ",") else {
            throw TaoMarkdownImageError.invalidURL
        }
        let metadata = source[..<comma].lowercased()
        let payload = String(source[source.index(after: comma)...])
        guard metadata.contains(";base64"),
              let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]) else {
            throw TaoMarkdownImageError.invalidImage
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

enum TaoMarkdownImageError: Error {
    case invalidURL
    case invalidImage
    case invalidResponse
}

/// Textual never fetches an image, on any launch. `TaoMarkdownImageParser` splits out
/// inline `![alt](src)` images — a remote one waits for a tap and then goes through
/// `TaoLinkPreviewFetcher.image` — but reference-style ones (`![alt][ref]` plus `[ref]: https://…`)
/// reach `StructuredText`, whose stock loader downloads with its own `URLSession`: no address
/// check, redirects and cookies, no size limit, on render. Swapped for the same rule as the inline
/// ones get on render: `data:` decodes in process, anything else is not loaded.
struct TaoGuardedTextualAttachmentLoaders: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textual.imageAttachmentLoader(TaoOfflineAttachmentLoader(fallback: .image()))
            .textual.emojiAttachmentLoader(TaoOfflineAttachmentLoader(fallback: .emoji()))
    }
}

/// Hands `data:` URLs to Textual's stock loader, which decodes them in process without a socket.
/// Refuses every other URL, so that attachment does not render.
nonisolated struct TaoOfflineAttachmentLoader<Fallback: AttachmentLoader>: AttachmentLoader {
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

enum TaoMarkdownImageParser {
    static func parts(in source: String) -> [TaoMarkdownContentPart] {
        var parts: [TaoMarkdownContentPart] = []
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
                TaoMarkdownContentPart(
                    id: nextID,
                    kind: .image(
                        TaoMarkdownImageReference(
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
        return parts.isEmpty ? [TaoMarkdownContentPart(id: 0, kind: .markdown(source))] : parts
    }

    private static func appendMarkdown(
        _ markdown: String,
        to parts: inout [TaoMarkdownContentPart],
        nextID: inout Int
    ) {
        guard !markdown.isEmpty else { return }
        parts.append(TaoMarkdownContentPart(id: nextID, kind: .markdown(markdown)))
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

// MARK: - macOS right-click link context menu for Textual (`StructuredText`)

/// Textual's `NSTextInteractionView` intercepts right-clicks over selectable markdown text and only
/// offers Share and Copy (the word under the pointer). This local monitor augments that menu with
/// **Copy Link Address** and **Open Link** whenever the pointer is over a link, without touching
/// the pasteboard until the user picks Copy Link Address.
@MainActor
enum TaoMacLinkContextMenu {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { event in
            handleRightMouseDown(event)
        }
    }

    private static func handleRightMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window,
              let hitView = window.contentView?.hitTest(event.locationInWindow),
              isTextInteractionView(hitView) else {
            return event
        }
        guard let menu = hitView.menu(for: event) else {
            return event
        }
        let point = hitView.convert(event.locationInWindow, from: nil)
        guard let url = linkURL(in: hitView, at: point) else {
            return event
        }
        augment(menu: menu, for: url)
        NSMenu.popUpContextMenu(menu, with: event, for: hitView)
        return nil
    }

    static func isTextInteractionView(_ view: NSView) -> Bool {
        String(describing: type(of: view)) == "NSTextInteractionView"
    }

    static func augment(
        menu: NSMenu,
        for url: URL,
        copyAction: @escaping @MainActor (URL) -> Void = { TaoImageSharePresenter.copyLink($0) },
        openAction: @escaping @MainActor (URL) -> Void = { openLink($0) }
    ) {
        var insertionIndex = 0

        let copyItem = makeItem(
            title: String(localized: "Copy Link Address", comment: "Context menu: copy the link URL under the pointer"),
            handler: { copyAction(url) }
        )
        menu.insertItem(copyItem, at: insertionIndex)
        insertionIndex += 1

        if canOpenExternally(url) {
            let openItem = makeItem(
                title: String(localized: "Open Link", comment: "Context menu: open the link under the pointer"),
                handler: { openAction(url) }
            )
            menu.insertItem(openItem, at: insertionIndex)
            insertionIndex += 1
        }

        if menu.numberOfItems > insertionIndex {
            menu.insertItem(.separator(), at: insertionIndex)
        }
    }

    private static func makeItem(title: String, handler: @escaping @MainActor () -> Void) -> NSMenuItem {
        let box = MenuActionTarget(handler: handler)
        let item = NSMenuItem(title: title, action: #selector(MenuActionTarget.invoke(_:)), keyEquivalent: "")
        item.target = box
        item.representedObject = box
        return item
    }

    private static func canOpenExternally(_ url: URL) -> Bool {
        TaoYouTubeWebView.isSafeExternalURL(url) || url.scheme?.lowercased() == "mailto"
    }

    private static func openLink(_ url: URL) {
        let scope = TaoYouTubePresenter.shared.scope
        if scope.settings.youtubeInApp,
           let yt = TaoYouTubeLink.parse(url.absoluteString) {
            let preview = scope.linkPreviews.preview(for: url.absoluteString)
            TaoYouTubePresenter.shared.current = .init(
                link: yt,
                url: url.absoluteString,
                title: preview?.title,
                author: preview?.author
            )
            return
        }
        if canOpenExternally(url) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Resolves the link URL under `point` (in `view`'s coordinate space) from Textual's
    /// `NSTextInteractionView` layout collection. Returns `nil` when `point` is not on a link.
    static func linkURL(in view: NSView, at point: CGPoint) -> URL? {
        guard let model = childValue(named: "model", in: view),
              let layoutCollection = childValue(named: "layoutCollection", in: model),
              let layouts = materializedLayouts(in: layoutCollection) else {
            return nil
        }

        for layout in layouts {
            guard let origin = childValue(named: "origin", in: layout) as? CGPoint,
                  let base = childValue(named: "base", in: layout) as? Text.Layout else {
                continue
            }
            let localPoint = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
            for line in base {
                for run in line {
                    guard run.typographicBounds.rect.contains(localPoint) else { continue }
                    if let url = url(for: run, in: line) {
                        return url
                    }
                }
            }
        }
        return nil
    }

    private static func materializedLayouts(in collection: Any) -> [Any]? {
        let mirror = Mirror(reflecting: collection)
        for child in mirror.children {
            if child.label == "layouts" || child.label == "$__lazy_storage_$_layouts" {
                if let list = unwrapOptional(child.value) as? [Any] {
                    return list
                }
                if let unwrapped = unwrapOptional(child.value) {
                    let arrayMirror = Mirror(reflecting: unwrapped)
                    if arrayMirror.displayStyle == .collection {
                        return arrayMirror.children.map(\.value)
                    }
                }
            }
        }
        return nil
    }

    private static func url(for run: Text.Layout.Run, in line: Text.Layout.Line) -> URL? {
        guard let ctRun = coreTextRun(for: run) else { return nil }

        // 1. Check `NSAttributedString.Key.link` on the line's NSTextLineFragment at this run's range.
        if let fragment = lineFragment(for: line) {
            let attrString = fragment.attributedString
            let range = CTRunGetStringRange(ctRun)
            if range.location != kCFNotFound, range.location >= 0, range.location < attrString.length {
                if let link = urlValue(attrString.attribute(.link, at: range.location, effectiveRange: nil)) {
                    return link
                }
            }
        }

        // 2. Fallback: inspect CTRun attributes directly (NSLinkAttributeName or Textual's LinkAttribute).
        if let attrs = CTRunGetAttributes(ctRun) as? [AnyHashable: Any] {
            if let link = urlValue(attrs[NSAttributedString.Key.link]) ?? urlValue(attrs[NSAttributedString.Key.link.rawValue]) {
                return link
            }
            for (_, value) in attrs {
                if let url = extractNestedURL(from: value) {
                    return url
                }
            }
        }

        return nil
    }

    private static func lineFragment(for line: Text.Layout.Line) -> NSTextLineFragment? {
        let mirror = Mirror(reflecting: line)
        if let fragment = mirror.descendant("_line", "nsLine", 0) as? NSTextLineFragment {
            return fragment
        }
        return mirror.descendant("_line", "nsLine") as? NSTextLineFragment
    }

    private static func coreTextRun(for run: Text.Layout.Run) -> CTRun? {
        let mirror = Mirror(reflecting: run)
        guard let index = mirror.descendant("index") as? Int,
              let lineRef = mirror.descendant("line") as? CFTypeRef,
              CFGetTypeID(lineRef) == CTLineGetTypeID() else {
            return nil
        }
        let ctLine = unsafeDowncast(lineRef, to: CTLine.self)
        guard let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun],
              index >= 0, index < runs.count else {
            return nil
        }
        return runs[index]
    }

    private static func urlValue(_ value: Any?) -> URL? {
        if let url = value as? URL { return url }
        if let string = value as? String { return URL(string: string) }
        return nil
    }

    private static func extractNestedURL(from value: Any) -> URL? {
        let typeName = String(describing: type(of: value))
        if typeName.contains("LinkAttribute"),
           let url = childValue(named: "url", in: value) as? URL {
            return url
        }
        return nil
    }

    private static func childValue(named name: String, in subject: Any) -> Any? {
        var mirror: Mirror? = Mirror(reflecting: subject)
        while let current = mirror {
            for child in current.children where child.label == name {
                return child.value
            }
            mirror = current.superclassMirror
        }
        return nil
    }

    private static func unwrapOptional(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        return mirror.children.first?.value
    }

    @MainActor
    private final class MenuActionTarget: NSObject {
        private let handler: @MainActor () -> Void
        init(handler: @escaping @MainActor () -> Void) { self.handler = handler }
        @objc func invoke(_ sender: Any?) { handler() }
    }
}
