//
//  TaoIOSMessageMedia.swift
//  TaoSiOS
//
//  The media leaves of a bubble (design-spec §4.9, §4.12, §4.20): the media-bubble image, the file
//  chip that opens Quick Look, the voice row on the one playback controller, and the share sheet with
//  its kept "Copy Image" activity.
//
//  Split out of TaoIOSContentView.swift in step 0a-3; rewritten in step I4, which replaced the
//  image preview sheet with the full-screen media viewer (`TaoIOSMediaViewer.swift`), gave files and
//  videos Quick Look, and moved every voice note onto `TaoIOSAudioPlaybackController` (G-25).
//

import AVFoundation
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Metrics (design-spec §2.4)

/// The iOS media metrics of spec §2.4. They live here rather than in the shared `TaoUIMetrics`
/// because the macOS numbers differ on every row and the two targets never read each other's.
enum TaoIOSMediaMetrics {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// §2.4's "min 120 wide": the narrowest a photo's own slot in a bubble gets. A sliver keeps its
    /// aspect ratio inside the box (`fitted`) and is centred in this width where the bubble has a
    /// fill to show beside it.
    static let minimumMediaWidth: CGFloat = 120
    static let mediaCornerRadius: CGFloat = 12

    static var voiceWidth: CGFloat { isPad ? 260 : 240 }
    static let playButton: CGFloat = 32
    static let waveformBarCount = 30
    static let waveformHeight: CGFloat = 26
    /// 30 bars at 1.5 pt with 2 pt gaps: below this the bars would be drawn outside their own frame.
    static let waveformMinimumWidth: CGFloat = 104

    /// An album's width (§4.9 "Album"): the landscape box's, or the iPad's.
    static var albumWidth: CGFloat { isPad ? 320 : 280 }

    static let fileChipWidth: CGFloat = 240
    static let fileChipMinHeight: CGFloat = 56
    static let fileTile: CGFloat = 40

    /// Portrait 260 × 320, landscape 280 × 210, iPad 320 × 360 (spec §2.4 "Media bubble").
    static func box(for size: CGSize) -> CGSize {
        if isPad { return CGSize(width: 320, height: 360) }
        return size.width >= size.height
            ? CGSize(width: 280, height: 210)
            : CGSize(width: 260, height: 320)
    }

    /// Aspect **fit** — never a crop (I-ATT-01 PRESERVE) — inside the box, and never outside it.
    ///
    /// §2.4's "min 120 wide" used to be applied here, by raising the fit scale (I4 decision 2). It
    /// let the **height** run past the box: a 1:5 screenshot — 240 × 1200, an everyday attachment —
    /// fitted to 64 × 320 and was then scaled to 120 × 600, a 600 pt bubble on a 402 pt-wide phone
    /// (I4 review round 3). A photo can only gain width here by growing taller in the same ratio, so
    /// the box and the floor cannot both hold for a sliver, and the box wins: this is now the plain
    /// aspect fit the macOS twin does (`MessageImage`). The floor is applied where it costs nothing —
    /// as a minimum **frame** width on a captioned photo, which has a bubble fill to show beside it
    /// (`TaoIOSBubbleMediaImage.content`).
    static func fitted(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else {
            return CGSize(width: minimumMediaWidth, height: minimumMediaWidth)
        }
        let box = box(for: size)
        let scale = min(box.width / size.width, box.height / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    /// The widest an **inline markdown** image is ever drawn, per idiom. It is not a layout number —
    /// the leaf still takes the bubble's width — only the ceiling G-37 bounds its decode with, so it
    /// has to be at or above `TaoUIMetrics.bubbleMaxWidth`'s own ceiling (0.78 of the timeline, 0.90
    /// at accessibility sizes) for the widest container each idiom can offer.
    static var inlineImageMaxWidth: CGFloat { isPad ? 1240 : 420 }
}

// MARK: - Downsampled decode (G-37)

/// The decoded-image cache §9 deferred to G-37 ("images decode as today and no caches are added",
/// §7.1 rule 7). It is here now because the deferral had a measured cost:
/// `TaoIOSImageAttachment.image` is a **computed** property, so every SwiftUI body pass ran
/// `UIImage(data:)` over the whole payload again at full resolution — a 4 MB contact photo decoding
/// to ~48 MB of pixels for a 40 pt circle, on every pass, for every visible row.
///
/// The leaves below ask for the size they actually draw, and get it once per size per photo. The
/// full-resolution path is untouched where it is the point: the media viewer (§4.20) and
/// Share / Save to Photos / Copy Image still read `attachment.image` and the bytes, because a
/// thumbnail is what is *drawn* and never what is exported.
nonisolated enum TaoIOSImageThumbnail {
    /// 64 MB of pixels — a screenful of media bubbles plus every avatar in the list, with room for
    /// the one inline image that can be `inlineImageMaxWidth` wide. `NSCache` also drops everything
    /// under memory pressure, so this is a ceiling rather than a reservation.
    private static let byteLimit = 64 * 1024 * 1024

    private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = byteLimit
        return cache
    }()

    /// Sizes are memoised too: `TaoIOSBubbleMediaImage` needs the source's own size on every body
    /// pass to compute its §2.4 box, and re-parsing a JPEG header sixty times a scroll is the kind
    /// of per-pass work this enum exists to remove.
    private static let sizes: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 256
        return cache
    }()

    /// The image's own pixel size, read from the file header — **no decode**. The EXIF quarter turn
    /// is applied, so this is the same size `UIImage(data:)` reports (a data-backed `UIImage` has
    /// scale 1 and an orientation-corrected `size`), which is what the §2.4 metrics were written
    /// against.
    static func size(_ data: Data) -> CGSize? {
        let key = key(data, variant: "size")
        if let cached = sizes.object(forKey: key) { return cached.cgSizeValue }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber
        else { return nil }
        // Orientations 5–8 are the quarter turns: the stored pixels run the other way round, and
        // both `UIImage.size` and the transformed thumbnail below report the turned size.
        let isTurned = (5...8).contains((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        let size = isTurned
            ? CGSize(width: height.doubleValue, height: width.doubleValue)
            : CGSize(width: width.doubleValue, height: height.doubleValue)
        sizes.setObject(NSValue(cgSize: size), forKey: key)
        return size
    }

    /// The image for a slot it is drawn **inside** (aspect fit): its longest edge needs `maxPoints`.
    static func image(_ data: Data, maxPoints: CGFloat) -> UIImage? {
        let maxPixel = max(1, (maxPoints * displayScale).rounded(.up))
        let key = key(data, variant: "\(Int(maxPixel))")
        if let cached = images.object(forKey: key) { return cached }

        #if DEBUG
        if TaoIOSPerf.isEnabled {
            return TaoIOSPerf.shared.measure("thumbDecode", bytes: data.count) {
                store(decoded(data, maxPixel: maxPixel), forKey: key)
            }
        }
        #endif
        return store(decoded(data, maxPixel: maxPixel), forKey: key)
    }

    /// The image for a square slot it **fills** (`scaledToFill`, which crops): `maxPixelSize` bounds
    /// the *long* edge, but it is the short one that has to carry the slot's pixels, so a 9:16 photo
    /// in a 32 pt slot needs 16/9 as many. ImageIO never upscales, so an extreme ratio asks for at
    /// most the original — which is exactly what the site decoded before G-37.
    static func filling(_ data: Data, points: CGFloat) -> UIImage? {
        guard let size = size(data), size.width > 0, size.height > 0 else {
            return image(data, maxPoints: points)
        }
        let ratio = max(size.width, size.height) / min(size.width, size.height)
        return image(data, maxPoints: points * ratio)
    }

    /// ImageIO first, `UIImage(data:)` when it declines — a payload UIKit can still decode must not
    /// turn into the "Image unavailable" placeholder just because this path was added.
    private static func decoded(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        thumbnail(data, maxPixel: maxPixel) ?? UIImage(data: data)
    }

    private static func thumbnail(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            // "Always", not "IfAbsent": a camera photo's embedded EXIF thumbnail is 160 px of mush.
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Applies the EXIF quarter turn, so the result needs no `imageOrientation` and its
            // aspect ratio agrees with `size(_:)` above — without this a portrait photo shot on a
            // phone would fit into the landscape §2.4 box.
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Decode on this pass rather than lazily inside the first draw, which is a scroll.
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        // Scale 1, like `UIImage(data:)`: `size` stays the pixel count, which is what the leaves'
        // frames and `TaoIOSMediaMetrics` are written against.
        return UIImage(cgImage: cgImage)
    }

    @discardableResult
    private static func store(_ image: UIImage?, forKey key: NSString) -> UIImage? {
        guard let image else { return nil }
        images.setObject(image, forKey: key, cost: cost(of: image))
        return image
    }

    /// The budget is in bytes of **pixels**, which is what a decoded image occupies; `data.count`
    /// would price a 200 KB JPEG at a fortieth of the 8 MB it becomes.
    private static func cost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }

    /// `UIScreen.main` went away with I-BUB-01 and this enum is `nonisolated`, so the pixel density
    /// comes from the trait collection. Off the main thread it has no display and reports 0, which
    /// falls back to the densest screen shipping rather than to a blurry 1×.
    private static var displayScale: CGFloat {
        let scale = UITraitCollection.current.displayScale
        return scale > 0 ? scale : 3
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

// MARK: - Image leaves

/// The plain image leaf: aspect fit, rounded, labelled with the file name. Kept for the composer's
/// 76 × 58 staged thumbnail (I-ATT-01 PRESERVE "reused as the composer thumbnail"); the bubble uses
/// `TaoIOSBubbleMediaImage` below.
struct TaoIOSMessageImage: View {
    let attachment: TaoIOSImageAttachment

    /// The leaf's own box, so the frame below and the decode above it are the same number by
    /// construction (G-37).
    private static let box = CGSize(width: 260, height: 240)

    var body: some View {
        if let image = TaoIOSImageThumbnail.image(
            attachment.data,
            maxPoints: max(Self.box.width, Self.box.height)
        ) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: Self.box.width, maxHeight: Self.box.height)
                .clipShape(RoundedRectangle(cornerRadius: TaoIOSMediaMetrics.mediaCornerRadius, style: .continuous))
                .accessibilityLabel(attachment.filename)
                .accessibilityIgnoresInvertColors()
        } else {
            Label("Image unavailable", systemImage: "photo")
                .foregroundStyle(.secondary)
        }
    }
}

/// The photo inside a media bubble (spec §4.9 "Image attachment"): edge to edge, aspect fit inside
/// the §2.4 box, and — when the message has a caption below it — clipped at the top corners so it
/// meets the bubble's own shape. A media-**only** bubble has no caption, so `taoBubble(isMediaOnly:)`
/// clips the whole bubble instead and the photo reaches into the tail.
///
/// **I-ATT-03 Changed** (spec §4.14.1, UX-21): a long press no longer jumps straight to the share
/// sheet — it opens the bubble's own context menu, where Share… and Save to Photos are two of the
/// items. A single tap opens the viewer immediately, because the image is a sibling of the text
/// layer and not a child of its double-tap recogniser (§4.8.6).
struct TaoIOSBubbleMediaImage: View {
    let attachment: TaoIOSImageAttachment
    /// The zoom transition's source (spec §4.20); nil for a leaf outside a chat timeline.
    var sourceID: String?
    /// `nil` rounds every corner (a media-only bubble is clipped by the bubble shape above).
    var topCornerRadius: CGFloat?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            content
        }
        .buttonStyle(.plain)
        // UX-72: one element, one sentence — "Open image", with the file name as the value. The three
        // stacked labels of the pre-redesign leaf are gone.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(localized: "Open image", comment: "Accessibility label of a photo in a bubble")))
        .accessibilityValue(Text(attachment.filename))
        .accessibilityAddTraits(.isButton)
        .modifier(TaoIOSOptionalZoomSource(id: sourceID))
    }

    /// The §2.4 box and the pixels that fill it (G-37). The box is computed from the **source's** own
    /// size — from the header, without decoding — and not from the thumbnail's: a thumbnail's aspect
    /// ratio is rounded to whole pixels, and `box(for:)` branches on `width >= height`, so a
    /// near-square photo could round into the landscape branch and move the bubble by 50 pt. Reading
    /// the true size keeps every frame identical to the full-resolution path's and only the pixels
    /// handed to `Image` get smaller.
    private var photo: (image: UIImage, box: CGSize)? {
        if let sourceSize = TaoIOSImageThumbnail.size(attachment.data) {
            let box = TaoIOSMediaMetrics.fitted(sourceSize)
            if let image = TaoIOSImageThumbnail.image(
                attachment.data,
                maxPoints: max(box.width, box.height)
            ) {
                return (image, box)
            }
        }
        // No readable header: decode the payload whole and measure the result, exactly as the leaf
        // did before G-37, so the placeholder below still appears in the same cases it always did.
        guard let image = attachment.image else { return nil }
        return (image, TaoIOSMediaMetrics.fitted(image.size))
    }

    @ViewBuilder
    private var content: some View {
        if let photo {
            let size = photo.box
            Image(uiImage: photo.image)
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()
                .accessibilityIgnoresInvertColors()
                .modifier(TaoIOSMediaClip(topCornerRadius: topCornerRadius))
                // §2.4's "min 120 wide" for the sliver the box's height keeps narrow (see
                // `fitted`) — but only where the bubble has a fill to show beside the photo. A
                // media-**only** bubble (`topCornerRadius == nil`) *is* the photo, with no fill
                // behind it, so a gutter there would be a transparent hole inside the bubble shape
                // rather than the macOS twin's band of bubble colour (I4 review round 3).
                .frame(minWidth: topCornerRadius == nil ? nil : TaoIOSMediaMetrics.minimumMediaWidth)
        } else {
            // Kept placeholder (I-ATT-01 PRESERVE): 160 × 120 with the same wording as before.
            Label("Image unavailable", systemImage: "photo")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 160, height: 120)
                .background(TaoUIColor.codeBackground(outgoing: false))
                .modifier(TaoIOSMediaClip(topCornerRadius: topCornerRadius))
        }
    }
}

/// A video message in a media bubble (docs/protocol.md "Video attachments"): the poster — a dark
/// 16:9 tile when there is none — fitted into the §2.4 box like a photo, with the play button and
/// the length. A tap opens the viewer, which downloads and plays it; nothing is fetched before that.
struct TaoIOSBubbleMediaVideo: View {
    let attachment: TaoIOSFileAttachment
    /// The zoom transition's source (spec §4.20); nil for a leaf outside a chat timeline.
    var sourceID: String?
    /// `nil` when the bubble shape clips it, the bubble radius when something sits under it.
    var topCornerRadius: CGFloat?
    /// How far the bubble's own fetch of the file has got (`TaoVideoPrefetch`); nil when idle.
    var progress: Double?
    let open: () -> Void

    var body: some View {
        let details = attachment.video
        let size = TaoIOSMediaMetrics.fitted(CGSize(
            width: CGFloat(details?.width ?? 1600),
            height: CGFloat(details?.height ?? 900)
        ))
        Button(action: open) {
            TaoVideoPosterTile(details: details, progress: progress)
                .frame(width: size.width, height: size.height)
                .modifier(TaoIOSMediaClip(topCornerRadius: topCornerRadius))
                .frame(minWidth: topCornerRadius == nil ? nil : TaoIOSMediaMetrics.minimumMediaWidth)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(localized: "Play video", comment: "Accessibility label of a video message")))
        .accessibilityValue(Text([attachment.filename, details?.durationText].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityAddTraits(.isButton)
        .modifier(TaoIOSOptionalZoomSource(id: sourceID))
    }
}

/// An **inline markdown** image (`![alt](src)`, I-CONTENT-02): the full bubble width, radius 12,
/// aspect fit (spec §4.9). Its tap opens the viewer as a single item; the long press belongs to the
/// bubble's own menu, exactly as for an attachment.
struct TaoIOSInlineMarkdownImage: View {
    let attachment: TaoIOSImageAttachment
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            // G-37: the win here is the memo, not the downsample — an inline image takes the whole
            // bubble width, so it asks for `inlineImageMaxWidth`, which is at or above every width a
            // bubble can be. What it stops is the re-decode on every body pass.
            if let image = TaoIOSImageThumbnail.image(
                attachment.data,
                maxPoints: TaoIOSMediaMetrics.inlineImageMaxWidth
            ) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIgnoresInvertColors()
            } else {
                Label("Image unavailable", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
    }
}

/// Rounds the top two corners of a captioned media bubble's photo, or every corner when the photo
/// stands alone inside a leaf that is not itself clipped by the bubble shape.
struct TaoIOSMediaClip: ViewModifier {
    let topCornerRadius: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let topCornerRadius {
            content.clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: topCornerRadius,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: topCornerRadius,
                    style: .continuous
                )
            )
        } else {
            content
        }
    }
}

/// A leaf without a source id (a Contact Info tile passes its own separately) is not a zoom source.
struct TaoIOSOptionalZoomSource: ViewModifier {
    let id: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id {
            content.taoIOSMediaZoomSource(id: id)
        } else {
            content
        }
    }
}

// MARK: - File chip (design-spec §4.9 "Video / file", G-23)

/// A 240 × 56 chip: a 40 pt tile with `doc` (or `film` + a `play.fill` badge for video), the file
/// name on one middle-truncated line and "PDF · 1.2 MB" under it. Tap → Quick Look, which plays
/// videos, zooms documents and offers Share and Save to Files (spec §4.20).
struct TaoIOSMessageFile: View {
    let attachment: TaoIOSFileAttachment
    let isOutgoing: Bool
    var open: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button {
            open?()
        } label: {
            chip
        }
        .buttonStyle(.plain)
        .disabled(open == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityValue(Text(attachment.chipSubtitle))
        .accessibilityAddTraits(open == nil ? [] : .isButton)
    }

    private var chip: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            tile

            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.filename)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(attachment.chipSubtitle)
                    .font(.caption)
                    .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
            }

            Spacer(minLength: 0)
        }
        .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText)
        .padding(.horizontal, TaoUIMetrics.space[2])
        .padding(.vertical, TaoUIMetrics.space[2])
        // §2.4's 240 × 56 is a **default-size** chip. At accessibility Dynamic Type sizes the width
        // is released to the bubble (§6.1 "no fixed-width text containers": a middle-truncated file
        // name inside a 240 pt box is what an accessibility size is asking not to happen) and the
        // height is a floor rather than a clamp — the rule I2 had to apply to the pinned bar and I3
        // to the bot keyboard.
        .frame(
            width: dynamicTypeSize.isAccessibilitySize ? nil : TaoIOSMediaMetrics.fileChipWidth,
            alignment: .leading
        )
        .frame(minHeight: TaoIOSMediaMetrics.fileChipMinHeight)
        .contentShape(Rectangle())
    }

    private var tile: some View {
        ZStack {
            // §4.9 asks for `accentFill` @ 12 %, which is right on the paper bubble. On the ink
            // bubble it composites over `outgoingBubble` — and `outgoingBubble` *is* `accentFill`,
            // so the tile would be invisible. The ink case inverts, the same way `codeBackground`
            // does (§2.1), and the same way the macOS twin does it (`MessageFile.tile`).
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isOutgoing ? TaoUIColor.outgoingText.opacity(0.16) : TaoUIColor.accentFill.opacity(0.12))
            Image(systemName: attachment.systemImageName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText)
            if attachment.isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(Circle().fill(TaoUIColor.mediaOverlay))
                    .offset(x: 11, y: 11)
            }
        }
        .frame(width: TaoIOSMediaMetrics.fileTile, height: TaoIOSMediaMetrics.fileTile)
        .accessibilityHidden(true)
    }

    private var accessibilityLabel: String {
        attachment.isVideo
            ? String(localized: "Open video \(attachment.filename)", comment: "Accessibility label of a video chip")
            : String(localized: "Open file \(attachment.filename)", comment: "Accessibility label of a file chip")
    }
}

extension TaoIOSFileAttachment {
    /// The kept video rule (I-ATT-04 PRESERVE): the `kind`, the MIME type or a document type that
    /// conforms to `.movie`.
    var isVideo: Bool {
        systemImageName == "film"
    }

    var contentType: UTType? {
        if let documentType, let type = UTType(documentType) { return type }
        return UTType(mimeType: mimeType)
    }

    /// "PDF" — the uniform type's own file extension, which is the short form spec §4.9 shows; the
    /// type's localized description ("PDF document") is the fallback when it has no extension.
    var typeDescription: String {
        if let ext = contentType?.preferredFilenameExtension
            ?? URL(fileURLWithPath: filename).pathExtension.nilIfEmpty {
            return ext.uppercased()
        }
        if let description = contentType?.localizedDescription {
            return description
        }
        return String(localized: "File", comment: "Fallback type of a file attachment")
    }

    /// "PDF · 1.2 MB" (spec §4.9).
    var chipSubtitle: String {
        "\(typeDescription) · \(sizeDescription)"
    }
}

// MARK: - Voice row (design-spec §4.9 "Voice note", §4.12, G-25)

/// One voice note: a 32 pt play/pause circle, 30 deterministic waveform bars, the duration (elapsed
/// while playing) and, below, the transcript or the "Voice message" placeholder.
///
/// **I-AUD-01 Changed** (spec §4.12): the row no longer owns an `AVAudioPlayer`. It drives the
/// model's one `TaoIOSAudioPlaybackController`, so starting this note stops whatever else was
/// playing, and `onDisappear` stops it when the bubble scrolls away or the chat changes.
struct TaoIOSVoiceRow: View {
    /// A plain reference, **not** an `@ObservedObject`: only `TaoIOSVoiceMeter` below watches the
    /// controller, so the 10 Hz progress never re-lays-out the transcript (and never re-runs its
    /// truncation measurement) — spec §7.1 rule 4, risk register R11.
    let playback: TaoIOSAudioPlaybackController
    let attachment: TaoIOSAudioAttachment
    let messageID: UUID
    let contactID: String
    let isOutgoing: Bool
    /// Which view of the message this row is — required, so a new place that shows a voice note has
    /// to say which surface it is rather than silently claiming the timeline's playback. On iPad the
    /// same note can be drawn in the timeline and in the inspector at once, and §4.12's "playback
    /// stops when its row goes away" has to name the row, not just the message (I4 review round 3).
    let surface: TaoIOSAudioPlaybackController.Surface

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isTranscriptExpanded = false
    /// Whether four lines really are not enough: measured rather than guessed from the character
    /// count, because how many lines a transcript takes depends on the Dynamic Type size.
    @State private var clampedTranscriptHeight: CGFloat = 0
    @State private var fullTranscriptHeight: CGFloat = 0

    private var transcript: String? {
        attachment.description?.nilIfEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
            TaoIOSVoiceMeter(
                playback: playback,
                attachment: attachment,
                messageID: messageID,
                contactID: contactID,
                isOutgoing: isOutgoing,
                surface: surface
            )

            transcriptBody
                // The meter keeps §2.4's 240 pt (iPad 260); the transcript below it is ordinary text,
                // so at accessibility sizes it takes the bubble's width instead (§6.1).
                .frame(
                    maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : TaoIOSMediaMetrics.voiceWidth,
                    alignment: .leading
                )
        }
        // Spec §4.12: playback belongs to the row that started it, so leaving that row stops it — and
        // a second copy of the same note elsewhere on an iPad screen does not.
        .onDisappear {
            playback.stopIfPlaying(messageID: messageID, surface: surface)
        }
    }

    @ViewBuilder
    private var transcriptBody: some View {
        if let transcript {
            // The transcript can arrive later and updates in place without resetting playback (kept).
            VStack(alignment: .leading, spacing: 2) {
                Text(transcript)
                    .font(.callout)
                    .lineLimit(isTranscriptExpanded ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        clampedTranscriptHeight = height
                    }
                    // An unclamped copy of the same text at the same width, drawn behind the visible
                    // one (a background never changes its parent's layout) purely to measure. That is
                    // how "More" knows four lines were not enough at *this* Dynamic Type size, which a
                    // character count cannot know.
                    .background(alignment: .topLeading) {
                        Text(transcript)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.height
                            } action: { height in
                                fullTranscriptHeight = height
                            }
                    }

                if !isTranscriptExpanded, isTranscriptTruncated {
                    Button(String(localized: "More", comment: "Expands a long voice-note transcript")) {
                        isTranscriptExpanded = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.accentText)
                    .frame(minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
                }
            }
        } else {
            Text(String(localized: "Voice message", comment: "Placeholder of a voice note with no transcript"))
                .font(.callout)
                .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
        }
    }

    /// One point of slack: the two copies are laid out in the same pass at the same width, so an
    /// exact comparison would flicker "More" on and off at a rounding boundary.
    private var isTranscriptTruncated: Bool {
        fullTranscriptHeight > clampedTranscriptHeight + 1
    }
}

/// The play button, the waveform and the duration — the only part of a voice note that changes while
/// it plays, and therefore the only part that observes the controller (spec §7.1 rule 4).
private struct TaoIOSVoiceMeter: View {
    @ObservedObject var playback: TaoIOSAudioPlaybackController
    let attachment: TaoIOSAudioAttachment
    let messageID: UUID
    let contactID: String
    let isOutgoing: Bool
    let surface: TaoIOSAudioPlaybackController.Surface

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isCurrent: Bool { playback.isCurrent(messageID) }
    private var isPlaying: Bool { isCurrent && playback.isPlaying }

    /// The note's own length, from the attachment or measured once (G-25).
    private var totalDuration: TimeInterval? {
        TaoIOSAudioDuration.of(attachment)
    }

    /// Elapsed while this note is the current one, its total length otherwise (spec §4.9).
    private var displayedTime: TimeInterval {
        if isCurrent, playback.duration > 0 || playback.currentTime > 0 {
            return playback.currentTime
        }
        return totalDuration ?? 0
    }

    private var playedFraction: Double {
        guard isCurrent else { return 0 }
        let total = playback.duration > 0 ? playback.duration : (totalDuration ?? 0)
        guard total > 0 else { return 0 }
        return min(1, max(0, playback.currentTime / total))
    }

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            playButton

            // The 30 bars need ~104 pt to draw inside their own frame. At accessibility Dynamic Type
            // sizes the duration alone is wider than that inside a 240 pt row, and the waveform was
            // drawn straight over it. It is decoration — `accessibilityHidden`, no seeking (§4.9) —
            // so at those sizes it steps aside and the row is play + duration, which always fits
            // (§6.1 "buttons wrap or stack").
            if !dynamicTypeSize.isAccessibilitySize {
                TaoIOSWaveformView(
                    // Hashed once per note per process, not once per 10 Hz tick (R11).
                    bars: TaoIOSWaveformBars.of(attachment),
                    playedFraction: playedFraction,
                    isOutgoing: isOutgoing
                )
                .frame(height: TaoIOSMediaMetrics.waveformHeight)
                .frame(minWidth: TaoIOSMediaMetrics.waveformMinimumWidth, maxWidth: .infinity)
            }

            Text(TaoUIDate.duration(displayedTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
                .layoutPriority(1)

            if dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 0)
            }
        }
        // §2.4's "Voice bubble width 240 / iPad 260" is a **default-size** row: a play button, a
        // decorative waveform and four digits. At accessibility sizes the row hugs instead.
        .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : TaoIOSMediaMetrics.voiceWidth)
    }

    private var playButton: some View {
        Button {
            playback.toggle(
                messageID: messageID,
                contactID: contactID,
                surface: surface,
                data: attachment.data
            )
        } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 13, weight: .bold))
                // §4.9: "theirs: accentFill + white glyph; mine: white + accentFill glyph". The
                // glyph sits on a **white circle**, which is the `accentFill` case of §2.1's
                // two-token rule, not the `accentText` one — `accentText` is the lighter green in dark mode
                // measures 2.47:1 there, below the 3:1 a graphical control needs. Same token as the
                // macOS twin (`VoiceMeter.playButton`).
                .foregroundStyle(isOutgoing ? TaoUIColor.accentFill : TaoUIColor.onAccent)
                .frame(width: TaoIOSMediaMetrics.playButton, height: TaoIOSMediaMetrics.playButton)
                .background(Circle().fill(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentFill))
                .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // The words are kept verbatim (I-AUD-01 PRESERVE).
        .accessibilityLabel(Text(isPlaying
            ? String(localized: "Pause Audio", comment: "Accessibility label of the voice-note button")
            : String(localized: "Play Audio", comment: "Accessibility label of the voice-note button")))
        .accessibilityValue(Text(durationAccessibilityValue))
        .hoverEffect(.highlight)
    }

    /// "7 seconds" — the duration as the play button's accessibility value (spec §4.9).
    private var durationAccessibilityValue: String {
        guard let total = totalDuration, total > 0 else { return "" }
        return Duration.seconds(Int(total.rounded()))
            .formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }
}

/// The 30 deterministic bars of one note, hashed **once per process**. `TaoIOSWaveform.bars` runs
/// SHA-256 over up to 64 KB, and the meter's body is re-evaluated ten times a second while a note
/// plays; the shape never changes, so it is memoised next to the duration (risk register R11).
@MainActor
enum TaoIOSWaveformBars {
    /// The Mac twin's bound (`TaoWaveformCache.capacity`): past it the memo starts over rather than
    /// growing for the life of the process. A rebuild is one hash.
    private static let capacity = 128
    private static var cache: [String: [Double]] = [:]

    static func of(_ audio: TaoIOSAudioAttachment) -> [Double] {
        // The same key function as the duration cache (`TaoIOSAudioDuration.key`), so two notes that
        // share a filename and a length still get their own shape (I4 review round 2).
        let key = TaoIOSAudioDuration.key(of: audio)
        if let cached = cache[key] { return cached }
        let bars = TaoIOSWaveform.bars(seed: audio.data, count: TaoIOSMediaMetrics.waveformBarCount)
        if cache.count >= capacity {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = bars
        return bars
    }
}

/// 30 deterministic bars (`TaoIOSWaveform.bars`), the played part solid and the rest at 35 %. Static
/// while paused and hidden from VoiceOver — the play button carries the whole row's meaning.
struct TaoIOSWaveformView: View {
    let bars: [Double]
    let playedFraction: Double
    let isOutgoing: Bool

    var body: some View {
        GeometryReader { proxy in
            let count = max(bars.count, 1)
            let spacing: CGFloat = 2
            let barWidth = max(1.5, (proxy.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(Array(bars.enumerated()), id: \.offset) { index, value in
                    Capsule()
                        .fill(color(at: index, of: count))
                        .frame(width: barWidth, height: max(2, proxy.size.height * value))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
        .accessibilityHidden(true)
    }

    private func color(at index: Int, of count: Int) -> Color {
        let played = Double(index) < playedFraction * Double(count)
        let base = isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText
        return played ? base : base.opacity(0.35)
    }
}

// MARK: - Share sheet (I-ATT-03 PRESERVE)

/// What the kept `UIActivityViewController` is handed. Images go out as
/// `[http(s) source URL?, UIImage]` with the custom **Copy Image** activity (I-ATT-03); files, videos
/// and voice notes go out as their materialised temp-file URL, which is what gives the system sheet
/// "Save to Files" (spec §4.14.1 item 10).
struct TaoIOSShareItem: Identifiable {
    /// A fresh id per presentation, so sharing the same photo twice really re-presents the sheet.
    let id = UUID()
    let activityItems: [Any]

    static func image(_ attachment: TaoIOSImageAttachment, sourceURL: URL? = nil) -> TaoIOSShareItem {
        var items: [Any] = []
        if let sourceURL {
            items.append(sourceURL)
        }
        if let image = attachment.image {
            items.append(image)
        }
        return TaoIOSShareItem(activityItems: items)
    }

    static func file(_ url: URL) -> TaoIOSShareItem {
        TaoIOSShareItem(activityItems: [url])
    }

    /// An **inline markdown** image (I-CONTENT-02): the bubble holds its source URL, not its bytes —
    /// the loader lives in the text leaf — so the message menu shares the URL, which is the half of
    /// the pre-redesign long-press share that a bubble can still offer. The viewer's own Share, one
    /// tap further in, carries the URL *and* the decoded image.
    static func link(_ url: URL) -> TaoIOSShareItem {
        TaoIOSShareItem(activityItems: [url])
    }
}

struct TaoIOSActivityView: UIViewControllerRepresentable {
    let item: TaoIOSShareItem

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(
            activityItems: item.activityItems,
            applicationActivities: [TaoIOSCopyImageActivity()]
        )
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
    }
}

final class TaoIOSCopyImageActivity: UIActivity {
    private var image: UIImage?

    override var activityType: UIActivity.ActivityType? {
        UIActivity.ActivityType(rawValue: "TaoS.copyImage")
    }

    override var activityTitle: String? {
        String(localized: "Copy Image")
    }

    override var activityImage: UIImage? {
        UIImage(systemName: "doc.on.clipboard")
    }

    override class var activityCategory: UIActivity.Category {
        .action
    }

    override func canPerform(withActivityItems activityItems: [Any]) -> Bool {
        activityItems.contains { $0 is UIImage }
    }

    override func prepare(withActivityItems activityItems: [Any]) {
        image = activityItems.compactMap { $0 as? UIImage }.first
    }

    override func perform() {
        guard let image else {
            activityDidFinish(false)
            return
        }
        UIPasteboard.general.image = image
        activityDidFinish(true)
    }
}

// MARK: - Album (§4.9)

/// One tile of a message's album: a photo, or a video message drawn as its poster.
enum TaoIOSAlbumItem: Hashable {
    case image(TaoIOSImageAttachment)
    case video(TaoIOSFileAttachment)
}
