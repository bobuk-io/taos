//
//  TaoMessageMedia.swift
//  TaoS
//
//  The media leaves of a bubble (design-spec §4.9): the photo, the file/video chip and the voice
//  row — plus the two things they all need on the Mac: the Quick Look host of §4.20 and the sharing
//  anchor of §4.14.2 item 13.
//
//  Split out of ContentView.swift in step 0a-3; rewritten in M4. `MessageImagePreviewSheet` is gone
//  (M-ATT-03 **Changed**): Quick Look shows the picture, and gives zoom, arrow keys between the
//  chat's media, Share and "Open with Preview" that the sheet never had.
//

import AppKit
import AVFoundation
import AVKit
import Combine
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Metrics (§4.9, macOS column of plan §3.2 M4)

/// The media sizes of §4.9. They live here rather than in `TaoUIMetrics` because only this file and
/// Contact Info use them, and the shared design-system file is frozen (plan §0.2).
nonisolated enum TaoMediaMetrics {
    /// A photo fits inside this box, never cropped.
    static let imageFit = CGSize(width: 320, height: 280)
    /// The longest edge any photo is ever drawn at, which is what G-37 decodes to. An inline markdown
    /// image takes the bubble's own width, and an incoming bubble can be nearly the window's (§4.8.1),
    /// so it passes this edge as its `fit.width` — a real ceiling, not an estimate.
    static let imageMaxDrawnEdge: CGFloat = 560
    /// …and the bubble around it is never narrower than this, so a portrait photo still reads as a
    /// media bubble and its overlaid footer has room.
    static let imageMinWidth: CGFloat = 120
    /// The "Image unavailable" placeholder (kept size).
    static let imagePlaceholder = CGSize(width: 160, height: 120)
    /// Inline markdown images while they load (§4.9).
    static let inlineImageSkeleton = CGSize(width: 200, height: 140)
    static let inlineImageRadius: CGFloat = 12

    /// The file/video chip.
    static let chip = CGSize(width: 260, height: 52)
    static let chipTile: CGFloat = 36
    static let chipRadius: CGFloat = 10

    /// The voice row.
    static let voiceRowWidth: CGFloat = 260
    static let voicePlayButton: CGFloat = 28
    /// Exactly the 30 bars of §4.9 at their natural pitch: `30 × 2 + 29 × 1.5`, so nothing is
    /// squeezed out of the row.
    static let waveformBarWidth: CGFloat = 2
    static let waveformBarSpacing: CGFloat = 1.5
    static let waveformBarCount = 30
    static let waveform = CGSize(
        width: CGFloat(waveformBarCount) * waveformBarWidth
            + CGFloat(waveformBarCount - 1) * waveformBarSpacing,
        height: 20
    )
    /// The transcript's font size and how many lines show before "More" (§4.9).
    static let transcriptFontSize: CGFloat = 12
    static let transcriptLineLimit = 4

    /// Contact Info's media grid tile radius.
    static let sharedTileRadius: CGFloat = 8
}

// MARK: - Downsampled decode (G-37)

/// The decoded-image cache §9 deferred to G-37 ("images decode as today and no caches are added",
/// §7.1 rule 7), and the twin of iOS's `TaoIOSImageThumbnail`. It is here now because the deferral
/// had a measured cost: `TaoImageAttachment.image` is a **computed** property, so every SwiftUI body
/// pass ran `NSImage(data:)` over the whole payload again at full resolution — a 4 MB contact photo
/// for a 40 pt `rowAvatar` circle, on every pass, for every visible row.
///
/// The leaves below ask for the size they actually draw, and get it once per size per photo. The
/// full-resolution path is untouched where it is the point: Quick Look and Save… go through the
/// bytes (`temporaryFileURL`), and `NSSharingServicePicker` and Copy Image still hand AppKit the
/// whole `attachment.image`, because a thumbnail is what is *drawn* and never what is exported.
nonisolated enum TaoImageThumbnail {
    /// 64 MB of pixels — a screenful of media bubbles plus every avatar in the sidebar. `NSCache`
    /// also drops everything under memory pressure, so this is a ceiling, not a reservation.
    private static let byteLimit = 64 * 1024 * 1024

    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = byteLimit
        return cache
    }()

    /// Sizes are memoised too: `filling` needs the source's aspect ratio on every body pass, and
    /// re-parsing a JPEG header sixty times a scroll is the kind of per-pass work this enum exists
    /// to remove.
    private static let sizes: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 256
        return cache
    }()

    /// The image's size in **pixels**, read from the file header — no decode. Deliberately not named
    /// `size`, because `NSImage.size` is a different quantity: AppKit reports a data-backed image in
    /// *points* derived from its DPI, so a 40 × 20 pixel JPEG tagged 300 DPI has `NSImage.size ==
    /// (9.6, 4.8)` (measured). Nothing on macOS lays anything out from either number — every draw
    /// site below is `.resizable()`, so only the ratio reaches the layout — and this one is used
    /// only for that ratio.
    ///
    /// The EXIF quarter turn is applied, which matches AppKit: `NSImage(data:)` of an orientation-6
    /// JPEG really does come back turned (measured — unlike the AppKit of a few releases ago), so
    /// `kCGImageSourceCreateThumbnailWithTransform` below keeps the rendering as it is rather than
    /// changing it.
    static func pixelSize(_ data: Data) -> CGSize? {
        let key = key(data, variant: "size")
        // `NSSize` and `CGSize` are the same struct here, but AppKit's `NSValue` spells the accessor
        // the `NSSize` way.
        if let cached = sizes.object(forKey: key) { return cached.sizeValue }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber
        else { return nil }
        // Orientations 5–8 are the quarter turns: the stored pixels run the other way round.
        let isTurned = (5...8).contains((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        let size = isTurned
            ? CGSize(width: height.doubleValue, height: width.doubleValue)
            : CGSize(width: width.doubleValue, height: height.doubleValue)
        sizes.setObject(NSValue(size: size), forKey: key)
        return size
    }

    /// The image for a slot it is drawn **inside** (aspect fit): its longest edge needs `maxPoints`.
    static func image(_ data: Data, maxPoints: CGFloat) -> NSImage? {
        let maxPixel = max(1, (maxPoints * backingScale).rounded(.up))
        let key = key(data, variant: "\(Int(maxPixel))")
        if let cached = images.object(forKey: key) { return cached }
        return store(decoded(data, maxPixel: maxPixel), forKey: key)
    }

    /// The image for a square slot it **fills** (`scaledToFill`, which crops): `maxPixelSize` bounds
    /// the *long* edge, but it is the short one that has to carry the slot's pixels, so a 9:16 photo
    /// in a 32 pt slot needs 16/9 as many. ImageIO never upscales, so an extreme ratio asks for at
    /// most the original — which is exactly what the site decoded before G-37.
    static func filling(_ data: Data, points: CGFloat) -> NSImage? {
        guard let size = pixelSize(data), size.width > 0, size.height > 0 else {
            return image(data, maxPoints: points)
        }
        let ratio = max(size.width, size.height) / min(size.width, size.height)
        return image(data, maxPoints: points * ratio)
    }

    /// ImageIO first, `NSImage(data:)` when it declines — a payload AppKit can still decode must not
    /// turn into the "Image unavailable" placeholder just because this path was added.
    private static func decoded(_ data: Data, maxPixel: CGFloat) -> NSImage? {
        thumbnail(data, maxPixel: maxPixel) ?? NSImage(data: data)
    }

    private static func thumbnail(_ data: Data, maxPixel: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            // "Always", not "IfAbsent": a camera photo's embedded EXIF thumbnail is 160 px of mush.
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Applies the EXIF quarter turn, which is what `NSImage(data:)` does too — see
            // `pixelSize` above for the measurement.
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Decode on this pass rather than lazily inside the first draw, which is a scroll.
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        // The pixel count as the point size, i.e. 72 DPI. That is what `NSImage(data:)` reports for
        // the overwhelming majority of payloads anyway, and where it is not (a high-DPI source) the
        // ratio is the same and the ratio is all the layout sees.
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    @discardableResult
    private static func store(_ image: NSImage?, forKey key: NSString) -> NSImage? {
        guard let image else { return nil }
        images.setObject(image, forKey: key, cost: cost(of: image))
        return image
    }

    /// The budget is in bytes of **pixels**, which is what a decoded image occupies; `data.count`
    /// would price a 200 KB JPEG at a fortieth of the 8 MB it becomes.
    private static func cost(of image: NSImage) -> Int {
        image.representations.reduce(0) { total, rep in
            total + rep.pixelsWide * rep.pixelsHigh * 4
        }
    }

    /// Every Mac display is 1× or 2× — there is no 3× backing store — so this is the whole of the
    /// pixel density. This enum is `nonisolated` and `NSScreen` belongs to the main thread, where
    /// every call site below is (a SwiftUI body); off it, the fallback is the Retina case rather
    /// than a blurry 1×.
    private static var backingScale: CGFloat {
        NSScreen.main?.backingScaleFactor ?? 2
    }

    /// A **display** cache, so the key is deliberately cheap rather than cryptographic: hashing
    /// 4 MB on every body pass is the cost being removed, not one to pay twice. The length alone
    /// does most of the work — the first 16 bytes of two JPEGs are usually the same JFIF header —
    /// so the last 16 join it, where a compressed scan ends and the bytes are entropic. A collision
    /// would need two photos to share a length *and* both ends, and its only consequence would be
    /// the wrong thumbnail on screen: nothing here is ever saved, shared or sent.
    private static func key(_ data: Data, variant: String) -> NSString {
        "\(data.count)-\(data.prefix(16).hashValue)-\(data.suffix(16).hashValue)-\(variant)" as NSString
    }
}

// MARK: - Album (§4.9)

/// One tile of a message's album: a photo, or a video message drawn as its poster.
enum TaoAlbumItem: Hashable {
    case image(TaoImageAttachment)
    case video(TaoFileAttachment)
}

// MARK: - Quick Look (§4.20 macOS, G-23 / G-24)

/// What a click asks Quick Look to show.
enum TaoQuickLookItem: Equatable {
    /// An attachment of a message in a chat: the panel opens on it and its arrow keys walk the
    /// chat's other media (spec §4.20).
    case message(id: UUID, contactID: String)
    /// A single item with no neighbours — an inline markdown image, which belongs to no attachment
    /// list.
    case image(TaoImageAttachment)
    /// One photo of an album (§4.9 "Album"): the panel opens on it, and its arrow keys walk the
    /// message's other photos.
    case album([TaoImageAttachment], selected: Int)
    case file(TaoFileAttachment)
    case audio(TaoAudioAttachment)
    /// A video message: played in the app's own player sheet, not in Quick Look (which stays in the
    /// message menu, item 10).
    case video(TaoFileAttachment)
}

/// One presentation of the player sheet.
struct TaoVideoPlaybackRequest: Identifiable, Equatable {
    let id = UUID()
    let file: TaoFileAttachment
}

/// The one door to Quick Look, handed down the view tree by the surface that hosts the panel (the
/// chat detail, and the detached Thread window). Views never build temp files themselves.
///
/// It is an `EnvironmentValue` rather than an `EnvironmentObject` on purpose: a leaf that ends up
/// outside a host (a preview, the gallery) gets a harmless no-op instead of a crash.
struct TaoQuickLookAction {
    fileprivate var handler: ((TaoQuickLookItem) -> Void)?

    /// True when a host is above this view, so a menu can hide "Quick Look" instead of showing a
    /// dead item (spec §9 "no dead UI").
    var isAvailable: Bool { handler != nil }

    func callAsFunction(_ item: TaoQuickLookItem) {
        handler?(item)
    }
}

private struct TaoQuickLookActionKey: EnvironmentKey {
    static let defaultValue = TaoQuickLookAction()
}

extension EnvironmentValues {
    var taoQuickLook: TaoQuickLookAction {
        get { self[TaoQuickLookActionKey.self] }
        set { self[TaoQuickLookActionKey.self] = newValue }
    }
}

/// Holds what the Quick Look panel is showing. One per hosting surface (plan §3.2 M4 code check:
/// "one Quick Look host per detail").
@MainActor
final class TaoQuickLookController: ObservableObject {
    /// The selected item; `quickLookPreview` opens the panel when it becomes non-nil and closes it
    /// again when the user presses Esc or Space (M-ATT-03's Done/Esc, kept by the panel).
    @Published var url: URL?
    /// The window of items the panel's arrow keys walk.
    @Published private(set) var urls: [URL] = []
    /// The video the player sheet is showing (docs/protocol.md "Video attachments").
    @Published var playingVideo: TaoVideoPlaybackRequest?

    private var task: Task<Void, Never>?

    init() {}

    /// Materialises the item (and, for a chat attachment, its neighbours) in **one** detached task,
    /// then sets `urls` and `url` together on the main actor (spec §4.20).
    func open(_ item: TaoQuickLookItem, model: TaoClientModel) {
        if case .video(let file) = item {
            playingVideo = TaoVideoPlaybackRequest(file: file)
            return
        }
        task?.cancel()
        task = Task { @MainActor [weak self] in
            do {
                let window = try await Self.materialise(item, model: model)
                guard !Task.isCancelled, let self else { return }
                self.urls = window.urls
                self.url = window.selected
                #if DEBUG
                if TaoClientLaunchEnvironment.current.demoOptions != nil {
                    TaoDemoDirector.warn(
                        "quick look: \(window.urls.count) items, selected \(window.selected.path)"
                    )
                }
                #endif
            } catch {
                guard !Task.isCancelled else { return }
                model.report(
                    String(
                        localized: "Couldn't open the file.",
                        comment: "Error when an attachment cannot be opened"
                    ),
                    kind: .error
                )
            }
        }
    }

    private static func materialise(
        _ item: TaoQuickLookItem,
        model: TaoClientModel
    ) async throws -> (urls: [URL], selected: URL) {
        switch item {
        case .message(let id, let contactID):
            return try await model.quickLookItems(around: id, contactID: contactID)
        case .image(let image):
            let url = try await model.temporaryFileURL(for: image)
            return ([url], url)
        case .album(let images, let selected):
            var urls: [URL] = []
            for image in images {
                urls.append(try await model.temporaryFileURL(for: image))
            }
            guard urls.indices.contains(selected) else { throw TaoClientError.invalidFile }
            return (urls, urls[selected])
        case .file(let file), .video(let file):
            let url = try await model.temporaryFileURL(for: file)
            return ([url], url)
        case .audio(let audio):
            let url = try await model.temporaryFileURL(for: audio)
            return ([url], url)
        }
    }
}

extension View {
    /// Hosts the Quick Look panel for everything below it and publishes the action that opens it.
    func taoQuickLookHost(model: TaoClientModel, controller: TaoQuickLookController) -> some View {
        modifier(TaoQuickLookHost(model: model, controller: controller))
    }
}

private struct TaoQuickLookHost: ViewModifier {
    let model: TaoClientModel
    @ObservedObject var controller: TaoQuickLookController

    func body(content: Content) -> some View {
        content
            .environment(\.taoQuickLook, TaoQuickLookAction(handler: { item in
                controller.open(item, model: model)
            }))
            .quickLookPreview($controller.url, in: controller.urls)
            // docs/client.md "Local store encryption": what the panel showed goes when it closes
            // (the player counts itself, TaoVideoPlayerSurface).
            .onChange(of: controller.url != nil) { _, showing in
                if showing { TaoTemporaryFileViewers.begin() } else { TaoTemporaryFileViewers.end() }
            }
            .onDisappear {
                if controller.url != nil { TaoTemporaryFileViewers.end() }
            }
            .sheet(item: $controller.playingVideo) { request in
                TaoVideoPlayerSheet(model: model, file: request.file) {
                    controller.playingVideo = nil
                    controller.open(.file(request.file), model: model)
                }
            }
    }
}

// MARK: - Photo (§4.9 "Image attachment", M-ATT-01)

/// The picture itself, fitted inside the §4.9 box and never cropped.
///
/// Who rounds the corners depends on what else is in the bubble (§4.9 "clipped by the bubble shape
/// including the tail; the caption sits below inside the bubble"):
/// * a **media-only** bubble is clipped as a whole by `taoBubble(isMediaOnly:)`, tail included, so
///   the picture asks for no clip of its own (`topCornerRadius == nil`);
/// * a bubble with a caption, a voice row or a file chip under the photo is filled and stroked, not
///   clipped — so the photo has to round its own **top** two corners to meet the bubble's outline.
///   The tail sits at the *bottom* corner and never touches the picture, which is why two corners
///   are enough. Same shape as the iOS twin's `TaoIOSMediaClip`.
///
/// The composer's staged thumbnail frames this view smaller and passes no radius.
///
/// M-ATT-01 PRESERVE: undecodable data still renders the "Image unavailable" fallback, and the
/// decode still happens per body evaluation (no cache; G-37 is out of scope).
struct MessageImage: View {
    let attachment: TaoImageAttachment
    /// The box the picture fits into. The staged-attachment previews pass their own frame around
    /// this view, so the default only has to be big enough not to fight them.
    var fit = TaoMediaMetrics.imageFit
    /// Nil leaves every corner square (the bubble, or an inline image's own radius, clips instead).
    var topCornerRadius: CGFloat?

    /// The longest edge the picture can be drawn at, and so the resolution it is decoded to (G-37).
    /// `scaledToFit` puts a landscape photo against `fit.width` and a portrait one against
    /// `fit.height`, so the larger of the two is the ceiling for either — clamped to
    /// `imageMaxDrawnEdge`, so no caller's box can ask for more.
    ///
    /// Unlike the iOS twin this needs no reading of the source's size: the Mac has no `fitted(_:)`
    /// and never branches a box on the photo's orientation, so the frame here depends on the aspect
    /// ratio alone, and a thumbnail keeps that.
    private var maxDrawnEdge: CGFloat {
        min(max(fit.width, fit.height), TaoMediaMetrics.imageMaxDrawnEdge)
    }

    var body: some View {
        if let image = TaoImageThumbnail.image(attachment.data, maxPoints: maxDrawnEdge) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: fit.width, maxHeight: fit.height)
                .modifier(TaoMediaTopCornerClip(radius: topCornerRadius))
                .accessibilityLabel(attachment.filename)
                .accessibilityIgnoresInvertColors()
        } else {
            Label("Image unavailable", systemImage: "photo")
                .font(.callout)
                .foregroundStyle(TaoUIColor.incomingSecondary)
                .frame(
                    width: TaoMediaMetrics.imagePlaceholder.width,
                    height: TaoMediaMetrics.imagePlaceholder.height
                )
                .background(TaoUIColor.codeBackground(outgoing: false))
                .modifier(TaoMediaTopCornerClip(radius: topCornerRadius))
        }
    }
}

/// Rounds a captioned media bubble's photo at the top two corners, so it meets the bubble outline
/// there; `nil` leaves the view untouched for every other caller (§4.9). The twin of
/// `TaoIOSMediaClip`.
struct TaoMediaTopCornerClip: ViewModifier {
    let radius: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let radius {
            content.clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: radius,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: radius,
                    style: .continuous
                )
            )
        } else {
            content
        }
    }
}

/// The photo with its two kept gestures (M-ATT-02): a click opens the viewer, a click-and-hold of at
/// least 0.45 s opens the share picker **anchored at the image**.
///
/// **Changed** (§4.14.2): the image no longer carries its own context menu. Right-clicking it now
/// reaches the message menu, so an image-only message can be reacted to, pinned and threaded
/// (UX-21) — and Share / Copy Image / Copy Link live there, one level up.
struct InteractiveMessageImage: View {
    let attachment: TaoImageAttachment
    var sourceURL: URL?
    var fit = TaoMediaMetrics.imageFit
    /// Passed straight to `MessageImage`: the bubble sets it when something sits under the photo.
    var topCornerRadius: CGFloat?
    /// The anchor the share picker points at; nil falls back to the window centre (M-ATT-04).
    var shareAnchor: TaoSharingAnchorBox?
    let open: () -> Void

    var body: some View {
        MessageImage(attachment: attachment, fit: fit, topCornerRadius: topCornerRadius)
            .contentShape(Rectangle())
            .highPriorityGesture(
                ExclusiveGesture(
                    LongPressGesture(minimumDuration: 0.45),
                    TapGesture()
                )
                .onEnded { value in
                    switch value {
                    case .first(true):
                        TaoImageSharePresenter.present(
                            attachment: attachment,
                            sourceURL: sourceURL,
                            anchor: shareAnchor
                        )
                    case .second:
                        open()
                    default:
                        break
                    }
                }
            )
            // UX-72: one element, one label. The three stacked labels the Mac used to read out
            // ("<filename>", "Open image", the button trait) collapse into a labelled button whose
            // value is the filename.
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Open image")
            .accessibilityValue(Text(attachment.filename))
            .help("\(attachment.filename) · \(attachment.sizeDescription)")
    }
}

// MARK: - Sharing (§4.14.2 item 13, M-ATT-04)

/// A zero-size `NSView` that fills a bubble so `NSSharingServicePicker` can point at **that** bubble
/// instead of the middle of the window. It never hit-tests, so it cannot take a click from the
/// bubble it sits behind.
@MainActor
final class TaoSharingAnchorBox {
    fileprivate(set) weak var view: NSView?

    init() {}
}

struct TaoSharingAnchor: NSViewRepresentable {
    let box: TaoSharingAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = TaoSharingAnchorView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

private final class TaoSharingAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

enum TaoImageSharePresenter {
    @MainActor private static var activePicker: NSSharingServicePicker?

    /// The kept image share: `[source NSURL?, NSImage]` (M-ATT-04 PRESERVE).
    @MainActor
    static func present(attachment: TaoImageAttachment, sourceURL: URL?, anchor: TaoSharingAnchorBox? = nil) {
        present(items: shareItems(attachment: attachment, sourceURL: sourceURL), anchor: anchor)
    }

    /// Any items — a temp-file URL for a file, a video or a voice note (§7.2 G-23).
    @MainActor
    static func present(items: [Any], anchor: TaoSharingAnchorBox?) {
        guard !items.isEmpty else { return }
        if let view = anchor?.view, view.window != nil {
            present(items: items, relativeTo: view.bounds, of: view, preferredEdge: .minY)
            return
        }
        // M-ATT-04 PRESERVE: without an anchor the picker still opens at a 1×1 rect in the centre of
        // the key (or main) window's content view.
        guard let fallback = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView else { return }
        let rect = NSRect(x: fallback.bounds.midX, y: fallback.bounds.midY, width: 1, height: 1)
        present(items: items, relativeTo: rect, of: fallback, preferredEdge: .minY)
    }

    /// The anchored overload of spec §4.14.2 item 13.
    @MainActor
    static func present(items: [Any], relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge) {
        guard !items.isEmpty else { return }
        // A share service reads the file after the picker closes: it stays until the next launch.
        TaoTemporaryFileHandOver.keep(items.compactMap { ($0 as? URL) ?? ($0 as? NSURL).map { $0 as URL } }.filter(\.isFileURL))
        let picker = NSSharingServicePicker(items: items)
        // Kept: the picker is retained until the next one replaces it, or it closes itself at once.
        activePicker = picker
        picker.show(relativeTo: rect, of: view, preferredEdge: preferredEdge)
    }

    @MainActor
    static func copyLink(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    @MainActor
    static func copyImage(_ attachment: TaoImageAttachment) {
        guard let image = attachment.image else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    /// Copy Video and Copy Album: the files, in order, as a file manager would copy them.
    @MainActor
    static func copyFiles(_ urls: [URL]) {
        // The pasteboard reads the files later: they stay until the next launch.
        TaoTemporaryFileHandOver.keep(urls)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
    }

    private static func shareItems(attachment: TaoImageAttachment, sourceURL: URL?) -> [Any] {
        var items: [Any] = []
        if let sourceURL {
            items.append(sourceURL as NSURL)
        }
        if let image = attachment.image {
            items.append(image)
        }
        return items
    }
}

// MARK: - File and video chip (§4.9 "Video / file", M-ATT-05)

/// The 260 × 52 chip of §4.9: a rounded tile with `film` (video — the kept rule) or `doc`, a
/// `play.fill` overlay for video, the filename on one line with **middle** truncation, and
/// "PDF · 1.2 MB" under it.
///
/// **Improved** (G-23): the chip is now a button. A click opens Quick Look, where a video plays.
struct MessageFile: View {
    let attachment: TaoFileAttachment
    /// Ink bubble or paper bubble: the tile and the subtitle invert, the same way `codeBackground`
    /// does (§2.1) — `accentFill` at 12 % is invisible on the ink bubble.
    var isOutgoing = false
    /// Nil in the composer's staged preview, which is not a door to anything.
    var open: (() -> Void)?

    var body: some View {
        if let open {
            Button(action: open) {
                chip
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(accessibilityLabel))
            .accessibilityHint(Text(String(
                localized: "Opens a preview",
                comment: "Accessibility hint of a file attachment"
            )))
            .help("\(attachment.filename) · \(attachment.sizeDescription)")
        } else {
            chip
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(accessibilityLabel))
        }
    }

    private var chip: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            tile
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.filename)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(attachment.chipSubtitle)
                    .font(.caption)
                    .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, TaoUIMetrics.space[3])
        .frame(width: TaoMediaMetrics.chip.width, height: TaoMediaMetrics.chip.height, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var tile: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(isOutgoing ? TaoUIColor.outgoingText.opacity(0.16) : TaoUIColor.accentFill.opacity(0.12))
            .frame(width: TaoMediaMetrics.chipTile, height: TaoMediaMetrics.chipTile)
            .overlay {
                Image(systemName: attachment.systemImageName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText)
            }
            .overlay(alignment: .bottomTrailing) {
                if attachment.isVideo {
                    Image(systemName: "play.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(isOutgoing ? TaoUIColor.accentFill : TaoUIColor.onAccent)
                        .padding(3)
                        .background(Circle().fill(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentFill))
                        .offset(x: 3, y: 3)
                }
            }
            .accessibilityHidden(true)
    }

    private var accessibilityLabel: String {
        "\(attachment.filename), \(attachment.chipSubtitle)"
    }
}

// MARK: - Video message (docs/protocol.md "Video attachments")

/// A video message in a bubble: its poster (a dark tile when it has none) fitted into the photo box
/// with the play button and the length. A click opens the player sheet, which downloads the video
/// with its progress and plays it with sound; nothing is downloaded before that.
struct MessageVideo: View {
    let attachment: TaoFileAttachment
    var fit = TaoMediaMetrics.imageFit
    /// As `MessageImage`: nil when the bubble clips, the bubble radius when something sits under it.
    var topCornerRadius: CGFloat?
    /// How far the bubble's own fetch of the file has got (`TaoVideoPrefetch`); nil when idle.
    var progress: Double?
    let open: () -> Void

    var body: some View {
        let size = TaoVideoPosterTile.size(for: attachment.video, fitting: fit, minWidth: TaoMediaMetrics.imageMinWidth)
        Button(action: open) {
            TaoVideoPosterTile(details: attachment.video, progress: progress)
                .frame(width: size.width, height: size.height)
                .modifier(TaoMediaTopCornerClip(radius: topCornerRadius))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(String(localized: "Play video", comment: "Accessibility label of a video message")))
        .accessibilityValue(Text([attachment.filename, attachment.video?.durationText].compactMap { $0 }.joined(separator: ", ")))
        .help("\(attachment.filename) · \(attachment.sizeDescription)")
    }
}

/// The Mac's video player: AVKit's controls, sound on, sized to the video's own shape, with Quick
/// Look one click away (§4.20 keeps it for files and videos).
struct TaoVideoPlayerSheet: View {
    let model: TaoClientModel
    let file: TaoFileAttachment
    let openInQuickLook: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let size = TaoVideoPosterTile.size(for: file.video, fitting: CGSize(width: 960, height: 620), minWidth: 480)
        VStack(spacing: 0) {
            TaoVideoPlayerSurface(model: model, video: file.videoSource)
                .frame(minWidth: 480, idealWidth: size.width, minHeight: 270, idealHeight: size.height)
            HStack(spacing: TaoUIMetrics.space[3]) {
                Text(file.filename)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    openInQuickLook()
                } label: {
                    Label("Quick Look", systemImage: "eye")
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(TaoUIMetrics.space[4])
        }
    }
}

// MARK: - Voice row (§4.9 "Voice note", M-AUD-01/02/03)

/// The voice note: play/pause, the deterministic waveform, the length, and the transcript under it.
///
/// **Changed** from the pre-redesign row in three ways, each of them a spec row: the placeholder is
/// "Voice message" instead of "Audio message" (§4.9, principle 9); the five pulsing bars become
/// **30 deterministic** ones derived from the audio itself, static while paused (M-AUD-03, UX-73);
/// and the player is the model's single one (G-25), so starting this row stops whatever else was
/// playing. The kept parts: the labels "Play" / "Pause", the tooltips "Play audio" / "Pause audio",
/// the transcript that arrives later and replaces itself without resetting playback, and
/// `.onDisappear` stopping this row's own playback.
struct MessageAudio: View {
    @ObservedObject var playback: TaoAudioPlaybackController
    let attachment: TaoAudioAttachment
    let messageID: UUID
    let contactID: String
    /// Ink bubble or paper bubble: the play button and the waveform invert (§4.9).
    var isOutgoing = false
    let toggle: () -> Void

    /// Measured off the render path when the attachment arrived without a length (§7.2 G-25).
    @State private var measuredDuration: TimeInterval?
    @State private var isTranscriptExpanded = false
    @State private var isTranscriptTruncated = false
    @State private var transcriptWidth: CGFloat = 0

    private var isPlaying: Bool {
        playback.isPlaying(messageID: messageID)
    }

    private var duration: TimeInterval? {
        attachment.duration ?? measuredDuration
    }

    /// The elapsed time while this row plays, the full length otherwise.
    private var displayedTime: TimeInterval? {
        if let elapsed = playback.elapsed(for: messageID), playback.duration > 0 {
            return elapsed
        }
        return duration
    }

    /// Drawn for whichever start put this note in the player — the row's own button or the arrival's
    /// auto-play (§4.12 "Stop"), so a note that is sounding always looks like one.
    private var progress: Double {
        guard playback.currentMessageID == messageID, playback.duration > 0 else { return 0 }
        return min(1, max(0, playback.currentTime / playback.duration))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
            HStack(spacing: TaoUIMetrics.space[4]) {
                playButton
                TaoWaveformView(
                    bars: TaoWaveformCache.bars(for: attachment.data),
                    progress: progress,
                    isOutgoing: isOutgoing
                )
                .frame(maxWidth: TaoMediaMetrics.waveform.width, alignment: .leading)
                .frame(height: TaoMediaMetrics.waveform.height)
                .clipped()
                .layoutPriority(1)
                if let displayedTime {
                    Text(TaoUIDate.duration(displayedTime))
                        .font(.caption.monospacedDigit())
                        .fixedSize()
                        .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }

            transcript
        }
        // Narrower only where a chat beside an open inspector has no room for all of it.
        .frame(idealWidth: TaoMediaMetrics.voiceRowWidth, maxWidth: TaoMediaMetrics.voiceRowWidth, alignment: .leading)
        .task(id: attachment.data) {
            guard attachment.duration == nil else { return }
            // Never in `body`: measuring builds an `AVAudioPlayer` (plan §5.2 item 10).
            let data = attachment.data
            let measured = await Task.detached(priority: .utility) {
                TaoAudioDuration.cached(data)
            }.value
            guard !Task.isCancelled else { return }
            measuredDuration = measured
        }
        .task(id: transcriptKey) {
            isTranscriptTruncated = await Self.isTruncated(
                attachment.description?.nilIfEmpty,
                width: transcriptWidth
            )
        }
        // M-AUD-01 PRESERVE: scrolling away or leaving the chat stops this row's playback — and
        // **only** this row's (§4.12).
        .onDisappear {
            playback.stopIfPlaying(messageID: messageID)
        }
    }

    private var playButton: some View {
        Button(action: toggle) {
            Circle()
                .fill(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentFill)
                .frame(width: TaoMediaMetrics.voicePlayButton, height: TaoMediaMetrics.voicePlayButton)
                .overlay {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isOutgoing ? TaoUIColor.accentFill : TaoUIColor.onAccent)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(isPlaying ? "Pause audio" : "Play audio")
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .accessibilityValue(Text(accessibilityDuration))
    }

    @ViewBuilder
    private var transcript: some View {
        if let text = attachment.description?.nilIfEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text(text)
                    .font(.system(size: TaoMediaMetrics.transcriptFontSize))
                    .lineLimit(isTranscriptExpanded ? nil : TaoMediaMetrics.transcriptLineLimit)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { width in
                        transcriptWidth = width
                    }

                if isTranscriptTruncated {
                    Button {
                        isTranscriptExpanded.toggle()
                    } label: {
                        Text(isTranscriptExpanded
                             ? String(localized: "Less", comment: "Collapses a long voice transcript")
                             : String(localized: "More", comment: "Expands a long voice transcript"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            Text(String(localized: "Voice message", comment: "Placeholder of a voice note with no transcript"))
                .font(.system(size: TaoMediaMetrics.transcriptFontSize))
                .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
        }
    }

    /// "7 seconds" (§4.9) — the length as VoiceOver reads it.
    private var accessibilityDuration: String {
        guard let duration else {
            return String(localized: "Voice message", comment: "Placeholder of a voice note with no transcript")
        }
        return Duration.seconds(Int(duration.rounded()))
            .formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }

    private var transcriptKey: String {
        "\(Int(transcriptWidth))|\(attachment.description ?? "")"
    }

    /// Whether the transcript needs the "More" control, measured with AppKit's own layout so the
    /// button never appears over text that already fits. Runs in a `.task`, never in `body`.
    private static func isTruncated(_ text: String?, width: CGFloat) async -> Bool {
        guard let text, width > 1 else { return false }
        let font = NSFont.systemFont(ofSize: TaoMediaMetrics.transcriptFontSize)
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let bounds = attributed.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        return bounds.height > lineHeight * (Double(TaoMediaMetrics.transcriptLineLimit) + 0.5)
    }
}

/// Remembers each voice note's 30 bars, because the row's `body` runs on every publish and hashing
/// 64 KB once per pass is exactly the kind of work plan §5.2 item 10 keeps out of `body`. The bars
/// are a pure function of the bytes, so the memo can never go stale.
///
/// `Data.hashValue` alone is **not** a content key — Foundation combines the count with a bounded
/// prefix of the bytes, and even a perfect 64-bit hash collides eventually. So the hash only picks
/// the bucket, and the entry keeps the seed it was computed from: two notes of the same length whose
/// leading bytes match (same WAV header, same format, leading silence) get one entry each instead of
/// one of them drawing the other's shape. The kept seed is the **prefix** `TaoWaveform` actually
/// hashes, which makes the comparison exact (equal prefixes ⇒ equal bars, by definition of
/// `bars(seed:)`) and bounds both the compare and the memory to 64 KB per distinct note.
nonisolated enum TaoWaveformCache {
    /// Enough for every voice note a family chat shows at once; past it the memo starts over rather
    /// than growing without end (there is no LRU, and a rebuild costs one hash).
    private static let capacity = 128

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Int: [(seed: Data, bars: [Double])]] = [:]

    static func bars(for data: Data) -> [Double] {
        let seed = data.prefix(TaoWaveform.hashedPrefix)
        let bucket = seed.hashValue
        lock.lock()
        if let known = cache[bucket]?.first(where: { $0.seed == seed })?.bars {
            lock.unlock()
            return known
        }
        lock.unlock()
        let bars = TaoWaveform.bars(seed: data, count: TaoMediaMetrics.waveformBarCount)
        // A copy, not the slice: a slice keeps the whole attachment's buffer alive.
        let stored = Data(seed)
        lock.lock()
        if cache.count >= capacity {
            cache.removeAll(keepingCapacity: true)
        }
        cache[bucket, default: []].append((seed: stored, bars: bars))
        lock.unlock()
        return bars
    }

    #if DEBUG
    /// Tests start from an empty memo so one test cannot see another's entries.
    static func removeAllForTesting() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }
    #endif
}

/// The 30 deterministic bars of §4.9 (`TaoWaveform.bars`, unit-tested): the played part in the
/// bubble's accent, the rest at 35 %. Static — it is a picture of the file, not a VU meter — and
/// hidden from VoiceOver, whose value is the length instead (M-AUD-03).
struct TaoWaveformView: View {
    let bars: [Double]
    /// 0…1; the fraction of the row that has played.
    var progress: Double = 0
    var isOutgoing = false

    var body: some View {
        GeometryReader { proxy in
            let played = Double(bars.count) * min(1, max(0, progress))
            HStack(alignment: .center, spacing: TaoMediaMetrics.waveformBarSpacing) {
                ForEach(bars.indices, id: \.self) { index in
                    Capsule()
                        .fill(Double(index) < played ? playedColor : remainingColor)
                        .frame(width: TaoMediaMetrics.waveformBarWidth, height: max(2, proxy.size.height * bars[index]))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
        .accessibilityHidden(true)
    }

    private var playedColor: Color {
        isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText
    }

    private var remainingColor: Color {
        playedColor.opacity(0.35)
    }
}
