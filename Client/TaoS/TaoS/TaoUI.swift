//
//  TaoUI.swift
//  TaoS + TaoSiOS
//
//  The shared design system (design-spec §10.1–§10.7): colour tokens, the avatar palette, the bubble
//  shape, the ensō outline, grouping and date helpers, the metric table and the glass/material
//  helpers with their iOS 18 fallbacks built in.
//
//  Rules for this file (spec §10, plan §1.1):
//  * It is compiled into **both** app targets — the macOS synchronized folder picks it up, the iOS
//    target lists it in its Sources phase — so it must never mention a model type. Call sites map
//    `TaoChatMessage` / `TaoIOSChatMessage` into the plain value types below.
//  * Every AppKit/UIKit use and every API that does not exist on the other platform lives inside
//    `#if os(macOS)` / `#if os(iOS)`.
//  * The app targets default to `MainActor` isolation; every pure helper here is `nonisolated`, so
//    `TaoSTests` (which has no default MainActor) can call it. Views stay MainActor.
//  * Everything is prefixed `TaoUI`; per-target leaf components (badges, toasts, ensō marks, chips)
//    live in `TaoComponents.swift` / `TaoIOSComponents.swift` (spec §10.8), not here.
//

import ImageIO
import SwiftUI

// Two separate blocks rather than `#if os(macOS) / #else`: every UIKit line in this file is then
// verifiably inside an `#if os(iOS)` branch (plan §5.3, `check-mac-folder.sh`).
#if os(macOS)
import AppKit
#endif

#if os(iOS)
import UIKit
#endif

// MARK: - Runtime switches

/// Runtime switches the design system itself reads.
nonisolated enum TaoUIRuntime {
    /// `-TaoSDemoLegacyChrome YES` (DEBUG demo mode only, plan Appendix A): every glass helper below
    /// takes its iOS 18 branch, which is the only way to screenshot the fallbacks — no iOS 18
    /// simulator runtime is installed, and the macOS deployment target is 26.1. Always `false` in
    /// Release, where demo mode is compiled out entirely.
    static let forceLegacyChrome: Bool = {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "TaoSDemoLegacyChrome")
        #else
        return false
        #endif
    }()
}

// MARK: - §10.1 Colour

extension Color {
    /// A dynamic colour from `0xRRGGBBAA` values (sRGB). The Increase Contrast variants fall back to
    /// the normal ones when nil.
    ///
    /// macOS matches `.aqua` / `.darkAqua` / `.accessibilityHighContrastAqua` /
    /// `.accessibilityHighContrastDarkAqua`; iOS reads `userInterfaceStyle` and
    /// `accessibilityContrast` off the trait collection.
    nonisolated init(taoLight: UInt32, dark: UInt32, contrastLight: UInt32? = nil, contrastDark: UInt32? = nil) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ])
            switch match {
            case .some(.darkAqua):
                return NSColor(taoRGBA: dark)
            case .some(.accessibilityHighContrastAqua):
                return NSColor(taoRGBA: contrastLight ?? taoLight)
            case .some(.accessibilityHighContrastDarkAqua):
                return NSColor(taoRGBA: contrastDark ?? dark)
            default:
                return NSColor(taoRGBA: taoLight)
            }
        })
        #endif

        #if os(iOS)
        self.init(uiColor: UIColor { traits in
            switch (traits.userInterfaceStyle, traits.accessibilityContrast) {
            case (.dark, .high):
                return UIColor(taoRGBA: contrastDark ?? dark)
            case (.dark, _):
                return UIColor(taoRGBA: dark)
            case (_, .high):
                return UIColor(taoRGBA: contrastLight ?? taoLight)
            default:
                return UIColor(taoRGBA: taoLight)
            }
        })
        #endif
    }
}

/// `0xRRGGBBAA` → sRGB components.
nonisolated private func taoRGBAComponents(_ value: UInt32) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
    (
        CGFloat((value >> 24) & 0xFF) / 255,
        CGFloat((value >> 16) & 0xFF) / 255,
        CGFloat((value >> 8) & 0xFF) / 255,
        CGFloat(value & 0xFF) / 255
    )
}

#if os(macOS)
extension NSColor {
    nonisolated fileprivate convenience init(taoRGBA value: UInt32) {
        let (red, green, blue, alpha) = taoRGBAComponents(value)
        self.init(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}
#endif

#if os(iOS)
extension UIColor {
    nonisolated fileprivate convenience init(taoRGBA value: UInt32) {
        let (red, green, blue, alpha) = taoRGBAComponents(value)
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }
}
#endif

/// Every colour token of the redesign (spec §2.1). Nothing else in the app hard-codes a colour
/// except the system semantic colours (`.primary`, `.secondary`, `systemBackground`, …), which are
/// used for lists, forms, sheets and popovers — only surfaces that hold a conversation use
/// `chatBackground`.
///
/// §2.10: the tokens come from the active colour theme (`TaoThemeStore`). The house theme gives
/// exactly the §2.1 values below (`TaoThemeDerivation.house`); any other theme derives them from its
/// palette. They are computed properties read from view bodies, so a theme change re-renders every
/// view that used one.
nonisolated enum TaoUIColor {
    private static var tokens: TaoThemeTokens { TaoThemeStore.shared.tokens }

    // Accent: the two-token rule. `accentFill` carries white content, `accentText` is accent
    // content on a background. Dark mode differs between them on purpose (spec §2.1).
    /// Every interactive surface that carries white text or glyphs (Sumi & Pine house: `#234B3A` /
    /// `#2C5E49`, IC `#18382B` / `#214A39`). White on it measures 9.84 / 7.55 / 13.21 / 10.17.
    static var accentFill: Color { tokens[.accentFill] }
    /// Accent text and glyphs on a background: links, "N Replies", "typing…", pinned-bar label.
    static var accentText: Color { tokens[.accentText] }
    /// Text and glyphs on `accentFill` (badges, the send button, my bubbles): white in the house
    /// theme; a theme's best of bg / text / white / black (§2.10).
    static var onAccent: Color { tokens[.onAccent] }
    /// `Color.accentColor` (the asset) in the house theme; the theme's accent otherwise. Text on it
    /// is `onAccent`.
    static var accent: Color { tokens.isHouse ? Color.accentColor : tokens[.accentFill] }
    /// Selection fills (§2.10: bg mixed with primary at 14 %).
    static var softAccentFill: Color { tokens[.softAccentFill] }

    /// My bubbles: separated from `accentFill` in the Sumi & Pine house theme (`#1E332A` / `#1F3A30`)
    /// so outgoing messages stay calm while interactive controls keep Deep Pine; derived themes use
    /// their `accentFill`.
    static var outgoingBubble: Color { tokens[.outgoingBubble] }
    static var outgoingText: Color { tokens[.onAccent] }
    /// Time, ticks, "edited" and durations in my bubbles (pine-tinted in Sumi & Pine, white in IC).
    static var outgoingSecondary: Color { tokens[.outgoingSecondary] }

    static var incomingBubble: Color { tokens[.incomingBubble] }
    /// The incoming message bubble itself; most themes give it the card's colour.
    static var messageFill: Color { tokens[.messageFill] }
    /// The unread badge and its digits; most themes give it the accent.
    static var badgeFill: Color { tokens[.badgeFill] }
    static var onBadge: Color { tokens[.onBadge] }
    /// Always drawn: the bubble-to-paper edge alone is only 1.15:1 / 1.22:1.
    static var incomingStroke: Color { tokens[.incomingStroke] }
    static var incomingText: Color { tokens[.incomingText] }
    static var incomingSecondary: Color { tokens[.incomingSecondary] }

    /// Paper / night ink. The only surface tone of the app; conversations only.
    static var chatBackground: Color { tokens[.chatBackground] }

    /// The edge of a floating glass surface on macOS (§2.1 "non-text edges below 3:1 are always
    /// stroked"). Same weights as `incomingStroke`, one step stronger, because a pinned bar or a
    /// reaction palette has no fill of its own to separate it from the paper it floats over.
    static var glassEdge: Color { tokens[.glassEdge] }

    /// The bot banner card: `accentFill` @ 7 % over paper / `accentText` @ 14 % over night.
    static var bannerBackground: Color { tokens[.bannerBackground] }
    static var bannerStroke: Color { tokens[.bannerStroke] }

    static var unreadBandFill: Color { tokens[.unreadBandFill] }
    static var unreadBandHairline: Color { tokens[.unreadBandHairline] }

    /// 1.2 s flash on a jumped-to message, drawn above the bubble fill.
    static var highlightFlash: Color { tokens[.highlightFlash] }

    static var kindBadgeFill: Color { tokens[.kindBadgeFill] }
    static var kindBadgeText: Color { tokens[.kindBadgeText] }

    /// The "Draft:" prefix in chat rows.
    static var draftLabel: Color { tokens[.draftLabel] }

    static var reactionChipFill: Color { tokens[.reactionChipFill] }
    static var reactionChipMineFill: Color { tokens[.reactionChipMineFill] }
    static var reactionChipMineStroke: Color { tokens[.reactionChipMineStroke] }

    /// Inline code, fenced code and table headers: primary @ 6 % inside their bubble, white @ 16 %
    /// inside mine (where primary would disappear).
    static func codeBackground(outgoing: Bool) -> Color {
        tokens[outgoing ? .codeBackgroundOutgoing : .codeBackgroundIncoming]
    }

    /// A copy chip's text (``double backticks``, spec §4.9): red, a lighter red on the green of my bubble.
    static func copyChip(outgoing: Bool) -> Color {
        tokens[outgoing ? .copyChipOutgoing : .copyChipIncoming]
    }

    // Semantic dots. Never a text colour: when a state is shown in words, the words are
    // `.secondary` or `.primary` (spec §2.1). System green / orange / red in the house theme.
    static var online: Color { tokens[.online] }
    static var connecting: Color { tokens[.connecting] }
    static var offline: Color { tokens[.offline] }
    static var recording: Color { tokens[.offline] }

    /// Errors and destructive labels (system red in the house theme), what sits on a red fill, and
    /// success / warning marks (system green / orange).
    static var destructive: Color { tokens[.destructive] }
    static var onDestructive: Color { tokens[.onDestructive] }
    static var success: Color { tokens[.success] }
    static var warning: Color { tokens[.warning] }

    // Surfaces a non-house theme paints (§2.10: `bg` the page, `card` lists and sheets). The house
    // theme keeps the system colour: nil here, the system one at the call site.
    /// A list, form or page background; nil keeps the system's.
    static var pageBackground: Color? { tokens.optional(.pageBackground) }
    /// A list row, card or sheet background; nil keeps the system's.
    static var cardBackground: Color? { tokens.optional(.cardBackground) }

    /// Time/ticks capsule over an image; IC raises it to 70 % (spec §2.1). The same in every theme.
    static let mediaOverlay = Color(
        taoLight: 0x0000008C, dark: 0x0000008C, contrastLight: 0x000000B3, contrastDark: 0x000000B3
    )
    /// Every QR card, including the transfer QR: white in both appearances (quiet zone).
    static let qrCard = Color.white
    static let mediaViewerBackground = Color.black
}

// MARK: - §10.2 Avatar palette, initials, avatar view

/// The six gradients of today's iOS client, in order, so existing users keep their colours and
/// macOS gains them (G-32, I-LIST-08 PRESERVE).
nonisolated enum TaoUIAvatarPalette {
    static let gradients: [[Color]] = [
        [.blue, .teal],
        [.indigo, .pink],
        [.green, .mint],
        [.orange, .red],
        [.purple, .cyan],
        [.brown, .orange],
    ]

    /// Exactly `TaoIOSStyle.avatarGradient`'s hash: wrapping `×31 + scalar`, modulo the palette count.
    nonisolated static func index(for seed: String) -> Int {
        let value = seed.unicodeScalars.reduce(UInt32(0)) { partial, scalar in
            partial &* 31 &+ scalar.value
        }
        return Int(value % UInt32(gradients.count))
    }

    nonisolated static func gradient(for seed: String) -> LinearGradient {
        LinearGradient(
            colors: gradients[index(for: seed)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// Up to two initials for an avatar without a photo (ported from `TaoIOSContact.initials`).
nonisolated enum TaoUIInitials {
    /// The first letter of each of the first two whitespace-separated words of `displayName`,
    /// uppercased; else the first two characters of `fallback` (callers pass
    /// `shortAccount(accountID)`), uppercased.
    nonisolated static func make(displayName: String, fallback: String) -> String {
        let letters = displayName
            .split(whereSeparator: \.isWhitespace)
            .prefix(2)
            .compactMap(\.first)
        let value = String(letters).uppercased()
        if !value.isEmpty {
            return value
        }
        return String(fallback.prefix(2)).uppercased()
    }
}

/// People and unknown kind are circles; bots are continuous rounded squares (`0.28 × size`). The
/// shape is the one pre-attentive bot cue; a "Bot" badge accompanies it in rows and headers.
nonisolated enum TaoUIAvatarShape: Sendable {
    case circle
    case squircle

    /// The clip and stroke outline at a given size.
    nonisolated func shape(size: CGFloat) -> AnyShape {
        switch self {
        case .circle:
            return AnyShape(Circle())
        case .squircle:
            return AnyShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        }
    }
}

/// How an avatar's `videoURL` plays: looped where the avatar is large (and motion is allowed), or
/// once, from the start, after a tap on a small one — which is asked for, so it ignores Reduce
/// Motion and Low Power Mode.
enum TaoUIAvatarVideoMode {
    case loop
    case once(onEnd: () -> Void)
}

/// The avatar of We, the server's shared chat (design-spec §4.17.1), drawn in code: a circle in the
/// accent colour with the word "we" in white. The same in the chat list, the chat header and the
/// notifications that show an icon.
struct TaoWeAvatar: View {
    let size: CGFloat
    /// True inside a combined element that already says the name (a chat row, the header).
    var accessibilityHidden = false

    var body: some View {
        Circle()
            .fill(TaoUIColor.accentFill)
            .overlay {
                Text(verbatim: "we")
                    .font(.system(size: max(8, size * 0.4), weight: .semibold, design: .rounded))
                    .foregroundStyle(TaoUIColor.onAccent)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
            }
            .frame(width: size, height: size)
            .accessibilityElement(children: .ignore)
            .accessibilityHidden(accessibilityHidden)
            .accessibilityLabel(Text(verbatim: TaoWe.displayName))
    }
}

/// The author's name over the first bubble of each run in We, the server's shared chat (design-spec
/// §4.17.1): outside the bubble, like the forwarded header, in the caption colour. A tap opens nothing.
struct TaoWeAuthorHeader: View {
    let name: String
    /// A group's bot carries its badge (docs/group-chats.md §6.3).
    var isBot = false

    var body: some View {
        HStack(spacing: 4) {
            Text(name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if isBot { TaoGroupBotBadge() }
        }
    }
}

/// Photo or deterministic gradient initials, with the bot presence dot (M-LIST-05, I-LIST-08).
///
/// `videoURL` is a video avatar's cached file (docs/protocol.md "Video avatars"). The large avatars
/// pass one to loop — Contact Info, one's own profile — muted over the still, which stays underneath
/// until the first frame and whenever Reduce Motion or Low Power Mode is on. A small avatar passes
/// one only while a tap plays it once (`TaoAvatarTapToPlay`), with `isLoadingVideo` while it is
/// fetched.
struct TaoUIAvatar: View {
    private let image: Image?
    private let name: String
    private let seed: String
    private let size: CGFloat
    private let shape: TaoUIAvatarShape
    private let isOnline: Bool
    private let accessibilityHidden: Bool
    private let videoURL: URL?
    private let videoMode: TaoUIAvatarVideoMode
    private let isLoadingVideo: Bool

    init(
        image: Image?,
        name: String,
        seed: String,
        size: CGFloat,
        shape: TaoUIAvatarShape = .circle,
        isOnline: Bool = false,
        accessibilityHidden: Bool = false,
        videoURL: URL? = nil,
        videoMode: TaoUIAvatarVideoMode = .loop,
        isLoadingVideo: Bool = false
    ) {
        self.image = image
        self.name = name
        self.seed = seed
        self.size = size
        self.shape = shape
        self.isOnline = isOnline
        self.accessibilityHidden = accessibilityHidden
        self.videoURL = videoURL
        self.videoMode = videoMode
        self.isLoadingVideo = isLoadingVideo
    }

    var body: some View {
        let outline = shape.shape(size: size)
        face
            .frame(width: size, height: size)
            .clipShape(outline)
            .overlay { outline.stroke(Color.primary.opacity(0.08), lineWidth: 0.5) }
            .overlay(alignment: .bottomTrailing) { presenceDot }
            .accessibilityElement(children: .ignore)
            .accessibilityHidden(accessibilityHidden)
            .accessibilityLabel(Text(String(localized: "\(name) avatar", comment: "Avatar accessibility label")))
            .accessibilityIgnoresInvertColors()
            // The presence dot is the element's **value** rather than a second element, so VoiceOver
            // reads "Weather avatar, Online" instead of stopping twice inside one row. Applied
            // unconditionally with an empty value when offline: branching on `isOnline` needed an
            // `AnyView`, which throws away the structural identity of the view every chat row draws
            // (final audit).
            .accessibilityValue(isOnline
                ? Text(String(localized: "Online", comment: "Accessibility value of the presence dot"))
                : Text(verbatim: ""))
    }

    @ViewBuilder
    private var face: some View {
        if let videoURL {
            still
                .overlay {
                    switch videoMode {
                    case .loop:
                        TaoAvatarVideoLayer(url: videoURL, cornerRadius: videoCornerRadius)
                    case .once(let onEnd):
                        TaoMutedVideoView(url: videoURL, cornerRadius: videoCornerRadius, loops: false, onEnd: onEnd)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        } else if isLoadingVideo {
            still
                .overlay {
                    TaoUIColor.mediaOverlay
                        .overlay { ProgressView().controlSize(.small).tint(.white) }
                }
        } else {
            still
        }
    }

    /// The platform view clips itself too: a representable is not reliably clipped by `clipShape`.
    private var videoCornerRadius: CGFloat {
        switch shape {
        case .circle: size / 2
        case .squircle: size * 0.28
        }
    }

    @ViewBuilder
    private var still: some View {
        if let image {
            image
                .resizable()
                .scaledToFill()
        } else {
            TaoUIAvatarPalette.gradient(for: seed)
                .overlay {
                    Text(TaoUIInitials.make(displayName: name, fallback: seed))
                        .font(.system(size: max(9, size * 0.38), weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .padding(.horizontal, 2)
                }
        }
    }

    /// Bots only, kept `max(7, size × 0.34)`, with a 2 pt ring in the surrounding background so the
    /// dot reads against the avatar and against the row.
    @ViewBuilder
    private var presenceDot: some View {
        if isOnline {
            Circle()
                .fill(TaoUIColor.online)
                .frame(width: presenceDiameter, height: presenceDiameter)
                .padding(2)
                .background(Circle().fill(TaoUIAvatar.surroundingBackground))
                .offset(x: presenceOffset, y: presenceOffset)
        }
    }

    private var presenceDiameter: CGFloat { max(7, size * 0.34) }

    /// Moves the dot's centre onto the outline: 45° on a circle, on the corner arc of a squircle.
    private var presenceOffset: CGFloat {
        switch shape {
        case .circle:
            return max(0, presenceDiameter / 2 - size * 0.1464)
        case .squircle:
            return max(0, presenceDiameter / 2 - size * 0.0820)
        }
    }

    /// The ring colour. A shared view cannot know its host's background, so it uses the platform's
    /// default surface — the window background on macOS (the kept M-LIST-05 stroke) and
    /// `systemBackground` on iOS, which is what every list, sheet and header sits on.
    nonisolated private static var surroundingBackground: Color {
        #if os(macOS)
        return Color(nsColor: .windowBackgroundColor)
        #endif
        #if os(iOS)
        return Color(uiColor: .systemBackground)
        #endif
    }
}

// MARK: - §10.3 Bubble shape, bubble modifier and ensō shape

/// Contact Info's hero (docs/client-ui.md §4.15): the contact's avatar as a square that fills the
/// width it is given — the photo aspect-filled, or the gradient with the initials scaled to it —
/// with the video avatar looping muted over the still, as in `TaoUIAvatar`. `cornerRadius` 0 draws
/// it edge to edge. The caller caps the width (`TaoUIMetrics.heroAvatarMaxSide`).
struct TaoUIHeroAvatar: View {
    let image: Image?
    let name: String
    let seed: String
    var cornerRadius: CGFloat = TaoUIMetrics.heroAvatarRadius
    var videoURL: URL?

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    face(side: proxy.size.width)
                }
            }
            .clipShape(outline)
            .overlay {
                if cornerRadius > 0 {
                    outline.stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(String(localized: "\(name) avatar", comment: "Avatar accessibility label")))
            .accessibilityIgnoresInvertColors()
    }

    private func face(side: CGFloat) -> some View {
        ZStack {
            if let image {
                image
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: side)
                    .clipped()
            } else {
                TaoUIAvatarPalette.gradient(for: seed)
                    .overlay {
                        Text(TaoUIInitials.make(displayName: name, fallback: seed))
                            .font(.system(size: side * 0.34, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                            .padding(.horizontal, side * 0.08)
                    }
            }
            if let videoURL {
                TaoAvatarVideoLayer(url: videoURL, cornerRadius: cornerRadius)
            }
        }
        .frame(width: side, height: side)
    }
}

nonisolated enum TaoUIBubbleTail: Sendable {
    case none
    case leading
    case trailing
}

/// A continuous rounded rectangle with an optional tail curl at the bottom corner of the tail side.
/// The body has the same radius on all four corners (iMessage anatomy: grouping shows through
/// spacing and the tail only); the tail extends `tailSize.width` outward and `tailSize.height`
/// upward, with control points at 40 % and 90 % of the tail box, and closes back into the body 8 pt
/// inside the corner. Body and tail are merged with `Path.union`, so a stroked bubble has one
/// outline and no seam.
nonisolated struct TaoUIBubbleShape: InsettableShape {
    private let tail: TaoUIBubbleTail
    private let radius: CGFloat
    private let tailSize: CGSize
    private var insetAmount: CGFloat = 0

    init(
        tail: TaoUIBubbleTail,
        radius: CGFloat = TaoUIMetrics.bubbleRadius,
        tailSize: CGSize = TaoUIMetrics.bubbleTail
    ) {
        self.tail = tail
        self.radius = radius
        self.tailSize = tailSize
    }

    /// Mirrors the tail in right-to-left layouts.
    nonisolated var layoutDirectionBehavior: LayoutDirectionBehavior { .mirrors }

    nonisolated func path(in rect: CGRect) -> Path {
        let body = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard body.width > 0, body.height > 0 else { return Path() }
        let bodyRadius = max(0, radius - insetAmount)
        let bodyPath = Path(roundedRect: body, cornerRadius: min(bodyRadius, min(body.width, body.height) / 2), style: .continuous)
        guard tail != .none else { return bodyPath }
        return bodyPath.union(tailPath(in: body))
    }

    nonisolated func inset(by amount: CGFloat) -> TaoUIBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    /// The curl, as a closed sub-path whose two curves run **outside** the body and whose closing
    /// chord runs through the corner, so the union is body + corner wedge + curl — the iMessage
    /// anatomy, where the tail grows out of the bottom corner instead of hanging off it.
    nonisolated private func tailPath(in body: CGRect) -> Path {
        let width = tailSize.width
        let height = min(tailSize.height, body.height)
        let inside = min(8, body.width / 2)
        // How far the anchors reach into the body, so the seam is hidden under the fill.
        let overlap = min(2.5, min(body.width, body.height) / 4)
        var path = Path()
        switch tail {
        case .none:
            return path
        case .trailing:
            let cornerX = body.maxX
            let cornerY = body.maxY
            let tip = CGPoint(x: cornerX + width, y: cornerY - height)
            // Both anchors sit *inside* the body, so the union's outline is the two curves alone
            // and the tail grows out of the corner without a step where it meets it.
            path.move(to: CGPoint(x: cornerX - inside, y: cornerY - overlap))
            path.addCurve(
                to: tip,
                control1: CGPoint(x: cornerX + width * 0.40, y: cornerY),
                control2: CGPoint(x: cornerX + width * 0.90, y: cornerY - height * 0.40)
            )
            path.addCurve(
                to: CGPoint(x: cornerX - overlap, y: cornerY - height),
                control1: CGPoint(x: cornerX + width * 0.50, y: cornerY - height * 0.90),
                control2: CGPoint(x: cornerX + width * 0.10, y: cornerY - height)
            )
        case .leading:
            let cornerX = body.minX
            let cornerY = body.maxY
            let tip = CGPoint(x: cornerX - width, y: cornerY - height)
            path.move(to: CGPoint(x: cornerX + inside, y: cornerY - overlap))
            path.addCurve(
                to: tip,
                control1: CGPoint(x: cornerX - width * 0.40, y: cornerY),
                control2: CGPoint(x: cornerX - width * 0.90, y: cornerY - height * 0.40)
            )
            path.addCurve(
                to: CGPoint(x: cornerX + overlap, y: cornerY - height),
                control1: CGPoint(x: cornerX - width * 0.50, y: cornerY - height * 0.90),
                control2: CGPoint(x: cornerX - width * 0.10, y: cornerY - height)
            )
        }
        path.closeSubpath()
        return path
    }
}

extension View {
    /// Fill, stroke (incoming), clip, hit shape and the iOS-only preview shapes of a message bubble.
    ///
    /// `isMediaOnly` clips the content to the bubble instead of padding it onto a fill, so a photo
    /// runs edge to edge including the tail. `highlighted` draws the 1.2 s jump flash **above the
    /// bubble fill and below the content** (spec §2.1 `highlightFlash`), so a flashed text bubble
    /// keeps its ≥ 6.8:1 text contrast; on a media-only bubble the content *is* the fill, so there
    /// the flash is an overlay.
    func taoBubble(
        isOutgoing: Bool,
        tail: TaoUIBubbleTail,
        isMediaOnly: Bool = false,
        highlighted: Bool = false
    ) -> some View {
        modifier(TaoUIBubbleModifier(
            isOutgoing: isOutgoing,
            tail: tail,
            isMediaOnly: isMediaOnly,
            highlighted: highlighted
        ))
    }
}

private struct TaoUIBubbleModifier: ViewModifier {
    let isOutgoing: Bool
    let tail: TaoUIBubbleTail
    let isMediaOnly: Bool
    let highlighted: Bool

    func body(content: Content) -> some View {
        let shape = TaoUIBubbleShape(tail: tail)
        return content
            .modifier(TaoUIBubbleSurface(
                shape: shape,
                tail: tail,
                isOutgoing: isOutgoing,
                isMediaOnly: isMediaOnly,
                highlighted: highlighted
            ))
            .contentShape(shape)
            .modifier(TaoUIBubblePreviewShape(shape: shape))
    }
}

private struct TaoUIBubbleSurface: ViewModifier {
    let shape: TaoUIBubbleShape
    let tail: TaoUIBubbleTail
    let isOutgoing: Bool
    let isMediaOnly: Bool
    let highlighted: Bool

    /// Increase Contrast is part of the `incomingStroke` token's definition: spec §2.1 pairs the
    /// darker IC colour with a **1 pt** line, because the bubble-to-paper edge alone is 1.15:1.
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        if isMediaOnly {
            // The photo is the fill here, so the flash can only sit above it.
            content
                .modifier(TaoUIMediaTailBleed(tail: tail))
                .clipShape(shape)
                .overlay { flash }
                .overlay { strokeIfIncoming }
        } else {
            content
                .background {
                    shape.fill(isOutgoing ? TaoUIColor.outgoingBubble : TaoUIColor.messageFill)
                    flash
                }
                .overlay { strokeIfIncoming }
        }
    }

    @ViewBuilder
    private var flash: some View {
        if highlighted {
            shape.fill(TaoUIColor.highlightFlash)
        }
    }

    @ViewBuilder
    private var strokeIfIncoming: some View {
        if !isOutgoing {
            shape.strokeBorder(TaoUIColor.incomingStroke, lineWidth: TaoUIMetrics.hairline(contrast))
        }
    }
}

/// Makes a media bubble's content reach into the tail (spec §2.5: "image edge to edge, tail
/// included").
///
/// The tail curl is a sub-path **outside** the content's own frame — `x < 0` on the leading side,
/// `x > width` on the trailing side — so `.clipShape` alone leaves it empty: the clip keeps whatever
/// is drawn there, and nothing is. A text bubble does not have this problem because its fill comes
/// from `.background(shape.fill(…))`, and a `Shape` fill is not clipped to the proposed frame.
///
/// The fix scales the content up by exactly the tail width, anchored at the edge **away** from the
/// tail, so it spills over the tail region; the clip then trims the overhang on the other sides. The
/// scale is uniform, so the media keeps its aspect ratio and pays with a crop of `tailWidth / width`
/// (≈ 3 % of a 170 pt bubble, ≈ 2 % of a 300 pt one) instead of a horizontal stretch. `visualEffect`
/// reads the laid-out width in the same pass, so nothing about the layout changes and there is no
/// first-frame flash.
private struct TaoUIMediaTailBleed: ViewModifier {
    /// `TaoUIBubbleShape.layoutDirectionBehavior` is `.mirrors`, so in a right-to-left layout the tail
    /// is drawn on the opposite side and the content has to spill the other way; `UnitPoint.leading`
    /// is not direction-aware.
    @Environment(\.layoutDirection) private var layoutDirection

    let tail: TaoUIBubbleTail

    func body(content: Content) -> some View {
        let mirrored = layoutDirection == .rightToLeft
        let anchor: UnitPoint
        switch tail {
        case .none: anchor = .center
        case .leading: anchor = mirrored ? .leading : .trailing
        case .trailing: anchor = mirrored ? .trailing : .leading
        }
        let tailWidth = tail == .none ? 0 : TaoUIMetrics.bubbleTail.width
        return content.visualEffect { effect, proxy in
            let width = proxy.size.width
            let factor = tailWidth > 0 && width > 0 ? (width + tailWidth) / width : 1
            return effect.scaleEffect(factor, anchor: anchor)
        }
    }
}

/// The context-menu lift and the iPad pointer hover follow the bubble outline. Both content-shape
/// kinds are unavailable on macOS, so the whole modifier is iOS-only.
private struct TaoUIBubblePreviewShape: ViewModifier {
    let shape: TaoUIBubbleShape

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .contentShape(.contextMenuPreview, shape)
            .contentShape(.hoverEffect, shape)
        #else
        content
        #endif
    }
}

/// The brand mark, drawn in code (spec §2.9): an open circle with a 25° gap at the upper right.
/// This is the bare **arc**; `TaoUIEnsoBrush` is what the marks draw.
nonisolated struct TaoUIEnsoShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let diameter = min(rect.width, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        // The stroke is centred on the arc, so the arc radius leaves room for half a line width.
        let radius = max(0, diameter / 2 - diameter * 0.09)
        var path = Path()
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-32.5),
            endAngle: .degrees(302.5),
            clockwise: false
        )
        return path
    }
}

/// The finished brush mark (spec §2.9), as **one** outline to fill: full weight (`size × 0.09`) for
/// the first 70 % of the arc, then stepped down to `size × 0.05` across the last 30 %, so the brush
/// really thins into the gap.
///
/// Why one outline and not two strokes. The spec's recipe — stroke the arc, then stroke the last
/// 30 % again more thinly — draws the thin pass *inside* the thick one, so in an opaque colour it
/// changes nothing at all, and in a translucent one (`.secondary`, i.e. every empty state) the
/// overlap doubles the alpha and renders as a darker, mis-registered crescent that reads as a
/// drawing bug (final audit). Unioned and filled once, the taper is a real taper in both.
nonisolated struct TaoUIEnsoBrush: Shape {
    /// The last 30 % of the arc, in five lozenges of decreasing width; round caps blend the joins.
    private static let taperSteps = 5
    private static let taperStart = 0.70

    nonisolated func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        let full = size * 0.09
        let thin = size * 0.05
        let arc = TaoUIEnsoShape().path(in: rect)
        var path = arc
            .trimmedPath(from: 0, to: CGFloat(Self.taperStart))
            .strokedPath(StrokeStyle(lineWidth: full, lineCap: .round))
        let span = 1 - Self.taperStart
        for step in 0..<Self.taperSteps {
            let from = Self.taperStart + span * Double(step) / Double(Self.taperSteps)
            let to = Self.taperStart + span * Double(step + 1) / Double(Self.taperSteps)
            let fraction = (Double(step) + 0.5) / Double(Self.taperSteps)
            let width = full + (thin - full) * fraction
            let segment = arc
                .trimmedPath(from: CGFloat(from), to: CGFloat(to))
                .strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
            path = path.union(segment)
        }
        return path
    }
}

// MARK: - §10.4 Grouping, day sections (G-03)

/// One timeline row, reduced to what grouping needs.
nonisolated struct TaoUITimelineEntry: Sendable, Equatable {
    let id: UUID
    let isOutgoing: Bool
    let timestamp: Date
    /// True when the item shows reaction chips, a bot keyboard or a thread link below its bubble.
    let breaksGroupAfter: Bool
    /// Who wrote an incoming message of We (`TaoWe`): a run of bubbles never spans two authors.
    let author: String?

    init(id: UUID, isOutgoing: Bool, timestamp: Date, breaksGroupAfter: Bool, author: String? = nil) {
        self.id = id
        self.isOutgoing = isOutgoing
        self.timestamp = timestamp
        self.breaksGroupAfter = breaksGroupAfter
        self.author = author
    }
}

nonisolated struct TaoUIGroupPosition: Sendable, Equatable {
    let isFirst: Bool
    let isLast: Bool
    /// The tail sits on the last bubble of a group.
    var hasTail: Bool { isLast }
}

nonisolated struct TaoUIDaySection: Sendable, Equatable, Identifiable {
    var id: Date { day }
    let day: Date
    let range: Range<Int>
}

nonisolated enum TaoUIGrouping {
    nonisolated static let maxGap: TimeInterval = 300

    /// Consecutive runs of the causal array. A new section opens only when `startOfDay` strictly
    /// increases, so a clock-skewed timestamp never re-sorts the timeline.
    nonisolated static func daySections(
        _ entries: [TaoUITimelineEntry],
        calendar: Calendar = .current
    ) -> [TaoUIDaySection] {
        var sections: [TaoUIDaySection] = []
        var currentDay: Date?
        var start = 0
        for (offset, entry) in entries.enumerated() {
            let day = calendar.startOfDay(for: entry.timestamp)
            guard let open = currentDay else {
                currentDay = day
                start = offset
                continue
            }
            if day > open {
                sections.append(TaoUIDaySection(day: open, range: start..<offset))
                currentDay = day
                start = offset
            }
        }
        if let open = currentDay, start < entries.count {
            sections.append(TaoUIDaySection(day: open, range: start..<entries.count))
        }
        return sections
    }

    /// Two consecutive entries share a group when they point the same direction, come from the same
    /// author (We), fall on the same calendar day, are ≤ `maxGap` apart, the earlier one shows nothing
    /// below its bubble, and no band or section header was inserted before the later one
    /// (`breakBefore`).
    nonisolated static func positions(
        _ entries: [TaoUITimelineEntry],
        breakBefore: Set<UUID> = [],
        calendar: Calendar = .current
    ) -> [UUID: TaoUIGroupPosition] {
        var continuesPrevious = [Bool](repeating: false, count: entries.count)
        for index in entries.indices.dropFirst() {
            let previous = entries[index - 1]
            let entry = entries[index]
            continuesPrevious[index] = previous.isOutgoing == entry.isOutgoing
                && previous.author == entry.author
                && calendar.isDate(previous.timestamp, inSameDayAs: entry.timestamp)
                && abs(entry.timestamp.timeIntervalSince(previous.timestamp)) <= maxGap
                && !previous.breaksGroupAfter
                && !breakBefore.contains(entry.id)
        }
        var positions: [UUID: TaoUIGroupPosition] = [:]
        positions.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            let isFirst = !continuesPrevious[index]
            let isLast = index + 1 >= entries.count || !continuesPrevious[index + 1]
            positions[entry.id] = TaoUIGroupPosition(isFirst: isFirst, isLast: isLast)
        }
        return positions
    }
}

// MARK: - Following the end of a thread (§4.11)

/// Keeps a thread at its newest reply (spec §4.11: scroll-follow and the jump button work as in the
/// main timeline, growth-follow included). A scroll to the latest reply **holds** the view at the
/// bottom while the rows there finish their layout — a long answer's markdown, a late image — until
/// the reader moves it; content that grows under a view resting at the bottom, a streaming reply,
/// is followed. Only the decisions: the view scrolls.
nonisolated struct TaoUIBottomFollow: Equatable {
    enum Step: Equatable {
        case stay
        /// Scroll to the bottom now.
        case follow
        /// Scroll to the bottom, but at most every `interval`.
        case followSoon
    }

    /// "At the bottom": resting there, give or take a few points.
    static let tolerance: CGFloat = 8
    /// Content growth is followed at most ten times a second (§4.7.6).
    static let interval: TimeInterval = 0.1
    /// How many times a hold follows at once before it is rate-limited like growth.
    static let maximumChase = 40

    private(set) var isHeld = false
    private(set) var isAtBottom = true
    private var contentHeight: CGFloat?
    private var offsetY: CGFloat = 0
    private var chase = 0
    private var pausedUntil = Date.distantPast

    /// A scroll to the latest reply: the thread opening, the jump button, a new reply that is followed.
    mutating func hold() {
        isHeld = true
        pausedUntil = .distantPast
        chase = 0
    }

    /// The view was moved away on purpose: a gesture began, or a scroll went to another message.
    mutating func release() {
        isHeld = false
    }

    /// A long message is being opened (§4.9.2): its text is short for a moment before it is whole, and
    /// that is no view resting at the end.
    mutating func pause(until date: Date = Date().addingTimeInterval(0.5)) {
        release()
        pausedUntil = date
    }

    /// One scroll geometry change. While a gesture or its momentum moves the view (`isScrolling`) it
    /// alone decides: following under it pulled the reader straight back.
    mutating func step(contentHeight: CGFloat, offsetY: CGFloat, distanceToBottom: CGFloat, isScrolling: Bool, now: Date = Date()) -> Step {
        let changed = self.contentHeight.map { $0 != contentHeight } ?? false
        self.contentHeight = contentHeight
        let atBottom = distanceToBottom <= Self.tolerance
        // Moved up with the content unchanged, away from the end: the reader did that, with or
        // without a gesture phase — a mouse wheel's notches report none.
        if isHeld, !changed, offsetY < self.offsetY - 2, !atBottom {
            isHeld = false
        }
        self.offsetY = offsetY
        let wasAtBottom = isAtBottom
        isAtBottom = atBottom
        guard !isScrolling, now >= pausedUntil else { return .stay }
        if isHeld {
            guard !atBottom else { return changed ? .followSoon : .stay }
            chase += 1
            return chase <= Self.maximumChase ? .follow : .followSoon
        }
        return changed && wasAtBottom && !atBottom ? .followSoon : .stay
    }
}

// MARK: - Threads list (§4.7.2)

/// The chat header's list of the latest threads (spec §4.7.2), the same on both platforms.
nonisolated enum TaoUIThreadsList {
    /// How many threads the list shows at most.
    static let limit = 8
    /// The popover's width (Mac, and iOS on every idiom).
    static let width: CGFloat = 320

    /// A row's words: the root's chat-row preview with its lines run together, so the two lines a
    /// row has are never spent on a blank one.
    static func title(_ preview: String) -> String {
        preview.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// "1 reply" / "3 replies": a row's count in words, as the thread link says it (§4.8.10).
    static func replySummary(_ count: Int) -> String {
        String(localized: "\(count) replies", comment: "How many replies a thread has")
    }
}

// MARK: - §10.5 Dates & durations (G-02, G-03)

nonisolated enum TaoUIDate {
    /// Which of the five date buckets a timestamp falls into. Exposed so the unit tests can pin the
    /// bucket logic exactly while checking the ICU-formatted text only loosely.
    nonisolated enum Bucket: Sendable, Equatable {
        case today
        case yesterday
        /// 2–6 days ago: a weekday name.
        case weekday
        case sameYear
        case older
    }

    /// One seam, not two: `rowBucket` and `dayBucket` were identical wrappers with no production
    /// caller at all — only the tests, twice over (final audit).
    nonisolated static func bucket(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> Bucket {
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: now)
        ).day ?? 0
        // A future timestamp (clock skew between devices) reads as today rather than as a date.
        if days <= 0 { return .today }
        if days == 1 { return .yesterday }
        if days < 7 { return .weekday }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) { return .sameYear }
        return .older
    }

    /// The chat-row time (G-02): "14:05" · "Yesterday" · "Mon" · "12 Mar" · "12.03.24".
    nonisolated static func rowTimestamp(
        _ date: Date,
        now: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        switch bucket(date, now: now, calendar: calendar) {
        case .today:
            // Not `bubbleTime`, which takes no calendar: a row and its section must agree about the
            // time zone the day was computed in.
            return date.formatted(style(calendar: calendar, locale: locale).hour().minute())
        case .yesterday:
            return TaoUIDate.yesterdayWord
        case .weekday:
            return date.formatted(
                style(calendar: calendar, locale: locale)
                    .weekday(.abbreviated)
            )
        case .sameYear:
            return date.formatted(
                style(calendar: calendar, locale: locale)
                    .day().month(.abbreviated)
            )
        case .older:
            return date.formatted(
                style(calendar: calendar, locale: locale)
                    .day(.twoDigits).month(.twoDigits).year(.twoDigits)
            )
        }
    }

    /// The timeline day separator (G-03): "Today" · "Yesterday" · "Monday" · "3 March" · "3 March 2024".
    nonisolated static func daySeparator(
        _ date: Date,
        now: Date = .now,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        switch bucket(date, now: now, calendar: calendar) {
        case .today:
            return TaoUIDate.todayWord
        case .yesterday:
            return TaoUIDate.yesterdayWord
        case .weekday:
            return date.formatted(
                style(calendar: calendar, locale: locale)
                    .weekday(.wide)
            )
        case .sameYear:
            return date.formatted(
                style(calendar: calendar, locale: locale)
                    .day().month(.wide)
            )
        case .older:
            return date.formatted(
                style(calendar: calendar, locale: locale)
                    .day().month(.wide).year()
            )
        }
    }

    /// A format style bound to the given calendar, locale and its time zone.
    nonisolated private static func style(calendar: Calendar, locale: Locale) -> Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    /// "14:05" (or "2:05 PM" where the locale asks for it).
    nonisolated static func bubbleTime(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(Date.FormatStyle(locale: locale).hour().minute())
    }

    /// "Monday, 12 March 2026 at 14:05" — tooltips and VoiceOver.
    nonisolated static func fullTimestamp(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(
            Date.FormatStyle(locale: locale)
                .weekday(.wide).day().month(.wide).year().hour().minute()
        )
    }

    /// "0:07", "12:40", "1:02:03".
    nonisolated static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let clamped = max(0, total)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let remainder = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }

    /// App strings, not ICU ones. `DateFormatter.doesRelativeDateFormatting` would localize these
    /// two words for free, but it measures against the *system's* current date rather than the `now`
    /// these helpers are given — wrong the moment a caller passes a reference date, and untestable.
    nonisolated static var todayWord: String {
        String(localized: "Today", comment: "Day separator for the current day")
    }

    nonisolated static var yesterdayWord: String {
        String(localized: "Yesterday", comment: "Row timestamp and day separator for the previous day")
    }
}

// MARK: - §10.6 Metrics

/// Every metric of spec §2.4 that more than one view needs. Values that differ per platform are
/// chosen with `#if os`; values that differ per idiom (iPad) are chosen at the call site.
nonisolated enum TaoUIMetrics {
    /// The spacing scale. Views use `space[n]` rather than inventing numbers.
    static let space: [CGFloat] = [2, 4, 6, 8, 10, 12, 16, 20, 24, 32]

    #if os(macOS)
    static let bubbleRadius: CGFloat = 16
    static let bubbleTail = CGSize(width: 6, height: 9)
    static let bubblePadding = EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
    static let minHitTarget: CGFloat = 28
    static let rowAvatar: CGFloat = 40
    static let headerAvatar: CGFloat = 24
    static let infoAvatar: CGFloat = 72
    static let directoryAvatar: CGFloat = 32
    /// Contact Info's hero avatar: the panel width, capped, with these corners (§4.15).
    static let heroAvatarMaxSide: CGFloat = 420
    static let heroAvatarRadius: CGFloat = 18
    static let pinnedBarHeight: CGFloat = 36
    static let bannerCollapsedHeight: CGFloat = 36
    static let jumpButton: CGFloat = 36
    static let keyboardButtonHeight: CGFloat = 28
    static let reactionChipHeight: CGFloat = 22
    static let dayCapsuleHeight: CGFloat = 24
    #else
    static let bubbleRadius: CGFloat = 18
    static let bubbleTail = CGSize(width: 7, height: 10)
    static let bubblePadding = EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
    static let minHitTarget: CGFloat = 44
    static let rowAvatar: CGFloat = 52
    static let headerAvatar: CGFloat = 32
    static let infoAvatar: CGFloat = 96
    static let directoryAvatar: CGFloat = 40
    /// Contact Info's hero avatar: edge to edge on iPhone; elsewhere the width, capped, with these
    /// corners (§4.15).
    static let heroAvatarMaxSide: CGFloat = 420
    static let heroAvatarRadius: CGFloat = 22
    static let pinnedBarHeight: CGFloat = 44
    static let bannerCollapsedHeight: CGFloat = 44
    static let jumpButton: CGFloat = 40
    static let keyboardButtonHeight: CGFloat = 36
    static let reactionChipHeight: CGFloat = 26
    static let dayCapsuleHeight: CGFloat = 28
    #endif

    /// The width of every design-system hairline (bubble stroke, banner edge, code-block edge,
    /// reaction chip, unread hairline): 0.5 pt normally, **1 pt under Increase Contrast**. Spec §2.1
    /// writes the width into the token rows themselves ("black @ 30 % / white @ 35 %, 1 pt", "+ 1 pt"),
    /// so the IC colour and the IC width always travel together. Call it with
    /// `@Environment(\.colorSchemeContrast)`.
    nonisolated static func hairline(_ contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? 1 : 0.5
    }

    static let groupSpacing: CGFloat = 2
    static let betweenGroups: CGFloat = 10
    static let bannerMaxViewportFraction: CGFloat = 0.30

    /// Extra bottom padding under a timeline that sits in a `.soft` scroll edge (§2.6, composer bar).
    /// The soft effect's falloff reaches well above the bar it belongs to, and on iOS 26 it is deep
    /// enough that the **newest** bubble came to rest inside it — measurably blurred, and its tail
    /// tucked under the composer (final audit: glyph edge energy 7.48 vs 11.05 for the same text
    /// mid-screen, against 9.03 on the iOS 18 path, which has no effect at all). The clearance moves
    /// the resting content above the falloff; the effect still does its job on everything the user
    /// scrolls under the bar. Zero where there is no effect (iOS 18 / forced legacy chrome) and on
    /// macOS, whose own soft edge is far shallower (26.55 vs 28.81 in the same measurement).
    nonisolated static var softScrollEdgeClearance: CGFloat {
        #if os(macOS)
        return 0
        #else
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, *) {
            return 28
        }
        return 0
        #endif
    }

    /// `container` is the timeline width, measured once per timeline and passed down as a value.
    nonisolated static func bubbleMaxWidth(container: CGFloat, accessibilitySize: Bool) -> CGFloat {
        #if os(macOS)
        return min(container * 0.70, 560)
        #else
        if accessibilitySize {
            return container * 0.90
        }
        return min(container * 0.78, 520)
        #endif
    }
}

// MARK: - Message metadata and reading position

nonisolated enum TaoUIMessageMetadata {
    nonisolated static func isVisible(
        isLast: Bool,
        isPending: Bool,
        isStreaming: Bool,
        isRevealed: Bool
    ) -> Bool {
        isLast || isPending || isStreaming || isRevealed
    }
}

/// The small caption under a bubble that was written somewhere else (`origin` in the message
/// payload, docs/protocol.md; spec §4.8.12): "from the browser", "from the web", otherwise the
/// sender's own `label`, otherwise nothing.
nonisolated enum TaoUIMessageOrigin {
    private static let knownSurfaces: Set<String> = ["browser", "web"]

    /// Cheap and unlocalized, for the grouping pass that asks it of every message: a captioned
    /// bubble ends its group like one with reaction chips under it (spec §2.5).
    nonisolated static func hasCaption(_ origin: TaoMessageOrigin?) -> Bool {
        guard let origin else { return false }
        if let surface = origin.surface, knownSurfaces.contains(surface) { return true }
        return origin.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    nonisolated static func caption(for origin: TaoMessageOrigin?) -> String? {
        guard let origin else { return nil }
        switch origin.surface {
        case "browser":
            return String(localized: "from the browser", comment: "Caption under a message written in the browser")
        case "web":
            return String(localized: "from the web", comment: "Caption under a message written on the web")
        default:
            let label = origin.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return label.isEmpty ? nil : label
        }
    }

    /// The sender's own description of the device or app ("Chrome · macOS"), when the caption is
    /// not already that label: the Mac tooltip and the VoiceOver hint.
    nonisolated static func detail(for origin: TaoMessageOrigin?) -> String? {
        guard let origin, let surface = origin.surface, knownSurfaces.contains(surface) else { return nil }
        let label = origin.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? nil : label
    }

    /// `globe` beside the two known surfaces; a bare label stands alone.
    nonisolated static func systemImage(for origin: TaoMessageOrigin?) -> String? {
        guard let surface = origin?.surface, knownSurfaces.contains(surface) else { return nil }
        return "globe"
    }
}

nonisolated struct TaoUIReadingScrollGeometry: Equatable {
    var contentOffset: CGFloat
    var topInset: CGFloat
}

nonisolated struct TaoUIReadingPosition: Equatable, Sendable {
    var messageID: UUID?
    var offset: CGFloat
    var isAtBottom: Bool

    nonisolated func restoredOffset(contentOffset: CGFloat, messageTop: CGFloat, topInset: CGFloat) -> CGFloat {
        contentOffset + messageTop - topInset - offset
    }
}

@MainActor
@Observable
final class TaoUIReadingViewport {
    var contentOffset: CGFloat = 0
    var topInset: CGFloat = 0
    var frames: [UUID: CGRect] = [:]

    func position(isAtBottom: Bool) -> TaoUIReadingPosition? {
        if isAtBottom {
            return TaoUIReadingPosition(messageID: nil, offset: 0, isAtBottom: true)
        }
        guard let visible = frames
            .filter({ $0.value.maxY > topInset })
            .min(by: { $0.value.minY < $1.value.minY }) else {
            return nil
        }
        return TaoUIReadingPosition(
            messageID: visible.key,
            offset: visible.value.minY - topInset,
            isAtBottom: false
        )
    }
}

/// The render window of a timeline (I-MSG-02, reworked): which messages are laid out.
///
/// Both timelines stack their rows eagerly. A lazy stack estimated the height of every row it had
/// not built yet, and a long bot answer came out thousands of points taller than its estimate: the
/// reader was thrown around whenever one was built above the screen, a scroll to an edge the
/// estimates had misplaced showed an empty screen, and after a fling the stack could keep
/// re-placing its rows every frame for good. Everything in the window is laid out instead, so the
/// window is sized by an estimate of its height — a few screens — rather than by a count, and it
/// grows by as much again at whichever end the reader comes near.
///
/// The window normally runs through the newest message (`lastID == nil`). A jump far up the history
/// (a pin, a search result, a far unread band) detaches it around the target instead of laying out
/// everything between there and the end; scrolling down then grows it back towards the end.
struct TaoUIRenderWindow: Equatable {
    /// A page holds about this much content (points, estimated) — a single message can be more.
    /// Laying out a page is the hitch a reader feels when it arrives, so it is a few screens and no
    /// more: a page that took six messages whatever their size once took two answers of thousands of
    /// points at once and stalled a fling for half a second.
    static let pageHeight: CGFloat = 3_200
    /// … and at least this many messages …
    static let minimumPage = 1
    /// … and at most this many.
    static let maximumPage = 80
    /// A target this much content (estimated) above the window detaches it rather than growing it.
    static let detachDistance: CGFloat = 3 * pageHeight

    /// The first rendered message. Nil renders the newest page, whatever it is by then.
    private(set) var firstID: UUID?
    /// The last rendered message while the window stops short of the newest one.
    private(set) var lastID: UUID?

    init() {}

    init<M: Identifiable>(_ messages: [M], height: (M) -> CGFloat) where M.ID == UUID {
        reset(messages, height: height)
    }

    /// The indices of the rendered messages.
    func range<M: Identifiable>(in messages: [M], height: (M) -> CGFloat) -> Range<Int> where M.ID == UUID {
        var end = messages.count
        if let lastID, let index = messages.firstIndex(where: { $0.id == lastID }) {
            end = index + 1
        }
        if let firstID, let index = messages.firstIndex(where: { $0.id == firstID }), index < end {
            return index..<end
        }
        return Self.pageStart(in: messages, before: end, height: height)..<end
    }

    /// Whether the newest message is rendered, so the bottom of the content is the bottom of the chat.
    func reachesLatest<M: Identifiable>(in messages: [M]) -> Bool where M.ID == UUID {
        guard let lastID else { return true }
        return messages.last?.id == lastID || !messages.contains { $0.id == lastID }
    }

    /// The newest page, attached to the end again (I-MSG-03: a forced scroll to the latest message
    /// drops what was read above it).
    @discardableResult
    mutating func reset<M: Identifiable>(_ messages: [M], height: (M) -> CGFloat) -> Bool where M.ID == UUID {
        let start = Self.pageStart(in: messages, before: messages.count, height: height)
        let fresh = messages.indices.contains(start) ? messages[start].id : nil
        guard fresh != firstID || lastID != nil else { return false }
        firstID = fresh
        lastID = nil
        return true
    }

    /// One page more above what is rendered.
    @discardableResult
    mutating func growUp<M: Identifiable>(_ messages: [M], height: (M) -> CGFloat) -> Bool where M.ID == UUID {
        let start = range(in: messages, height: height).lowerBound
        guard start > 0 else { return false }
        firstID = messages[Self.pageStart(in: messages, before: start, height: height)].id
        return true
    }

    /// One page more below what is rendered, when the window stops short of the newest message.
    @discardableResult
    mutating func growDown<M: Identifiable>(_ messages: [M], height: (M) -> CGFloat) -> Bool where M.ID == UUID {
        guard !reachesLatest(in: messages) else {
            lastID = nil
            return false
        }
        let current = range(in: messages, height: height)
        firstID = messages.indices.contains(current.lowerBound) ? messages[current.lowerBound].id : firstID
        let end = Self.pageEnd(in: messages, after: current.upperBound, height: height)
        lastID = end >= messages.count ? nil : messages[end - 1].id
        return true
    }

    /// Makes `id` rendered (I-MSG-04: a pin or notification jump has a row to scroll to). A target a
    /// little above the window grows it; one far away gets a window of its own, a page either side.
    @discardableResult
    mutating func ensureIncludes<M: Identifiable>(
        _ id: UUID,
        in messages: [M],
        height: (M) -> CGFloat
    ) -> Bool where M.ID == UUID {
        guard let target = messages.firstIndex(where: { $0.id == id }) else { return false }
        let current = range(in: messages, height: height)
        guard !current.contains(target) else { return false }
        let start = Self.pageStart(in: messages, before: target, height: height)
        if target < current.lowerBound {
            let gap = messages[target..<current.lowerBound].reduce(CGFloat(0)) { $0 + height($1) }
            if gap <= Self.detachDistance {
                firstID = messages[start].id
                return true
            }
        } else {
            let gap = messages[current.upperBound...target].reduce(CGFloat(0)) { $0 + height($1) }
            if gap <= Self.detachDistance {
                let end = Self.pageEnd(in: messages, after: target + 1, height: height)
                lastID = end >= messages.count ? nil : messages[end - 1].id
                return true
            }
        }
        firstID = messages[start].id
        let end = Self.pageEnd(in: messages, after: target + 1, height: height)
        lastID = end >= messages.count ? nil : messages[end - 1].id
        return true
    }

    /// Where a page that ends just before `end` starts.
    static func pageStart<M>(in messages: [M], before end: Int, height: (M) -> CGFloat) -> Int {
        var start = min(end, messages.count)
        var total: CGFloat = 0
        while start > 0, end - start < maximumPage, end - start < minimumPage || total < pageHeight {
            start -= 1
            total += height(messages[start])
        }
        return start
    }

    /// Where a page that starts at `start` ends (exclusive).
    static func pageEnd<M>(in messages: [M], after start: Int, height: (M) -> CGFloat) -> Int {
        var end = max(0, start)
        var total: CGFloat = 0
        while end < messages.count, end - start < maximumPage, end - start < minimumPage || total < pageHeight {
            total += height(messages[end])
            end += 1
        }
        return end
    }

    /// A rough height for the text of a bubble: its lines wrapped at `charactersPerLine`, a short
    /// paragraph still a whole line. Only page sizes depend on it.
    nonisolated static func estimatedTextHeight(_ text: String, charactersPerLine: Int, lineHeight: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        var lines = 0
        var paragraph = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                lines += max(1, (paragraph + charactersPerLine - 1) / charactersPerLine)
                paragraph = 0
            } else {
                paragraph += 1
            }
        }
        lines += max(1, (paragraph + charactersPerLine - 1) / charactersPerLine)
        return CGFloat(lines) * lineHeight
    }
}

/// The day capsule that floats over the top of a timeline (G-03): the inline capsule of the day the
/// reader is in has scrolled away under the top edge. Eager stacks have no pinned section headers,
/// so the timeline draws this one over itself instead.
enum TaoUIFloatingDay {
    /// `capsules` are the inline day capsules' frames in the content, `edge` the top of the
    /// unobscured viewport in the same space. Nil while the current day's own capsule is in view, or
    /// the next one is about to take its place.
    static func day(capsules: [Date: CGRect], edge: CGFloat, capsuleHeight: CGFloat) -> Date? {
        var current: (day: Date, frame: CGRect)?
        var next: CGRect?
        for (day, frame) in capsules {
            if frame.minY < edge {
                if current == nil || frame.minY > current!.frame.minY { current = (day, frame) }
            } else if next == nil || frame.minY < next!.minY {
                next = frame
            }
        }
        guard let current, current.frame.maxY <= edge + 1 else { return nil }
        if let next, next.minY < edge + capsuleHeight { return nil }
        return current.day
    }
}

nonisolated enum TaoUIBannerPreferences {
    nonisolated static func expandedContacts(_ encoded: String) -> Set<String> {
        guard let data = encoded.data(using: .utf8),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    nonisolated static func setting(_ expanded: Bool, for contactID: String, in encoded: String) -> String {
        var ids = expandedContacts(encoded)
        if expanded {
            ids.insert(contactID)
        } else {
            ids.remove(contactID)
        }
        guard let data = try? JSONEncoder().encode(ids.sorted()) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - §10.7 Materials & glass

/// The `Glass` a helper below asks for: regular, optionally tinted, optionally interactive.
@available(iOS 26.0, macOS 26.0, *)
nonisolated private func taoGlassStyle(tint: Color?, interactive: Bool) -> Glass {
    var glass = Glass.regular
    if let tint {
        glass = glass.tint(tint)
    }
    if interactive {
        glass = glass.interactive()
    }
    return glass
}

extension View {
    /// A floating control surface: glass on 26, `.regularMaterial` + hairline + shadow on 18, an
    /// opaque surface when Reduce Transparency is on. Content — bubbles, the bot banner, bot buttons
    /// and cards — is never glass (spec §2.6). `shadow` only reaches the 18 branch; glass brings its
    /// own separation on 26.
    @ViewBuilder
    func taoGlass<S: Shape>(
        _ shape: S,
        interactive: Bool = false,
        tint: Color? = nil,
        shadow: Bool = true
    ) -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            #if os(macOS)
            // §2.1 "non-text edges that fall below 3:1 … are always stroked". Mac glass floats over
            // the app's own flat `chatBackground` paper rather than over a wallpaper, so it refracts
            // almost nothing: measured 1.05–1.09:1 against the paper in both appearances, which made
            // the pinned bar read as stray text and the quick-reaction palette as eight loose emoji
            // (final audit). The hairline and the separation shadow are what the iOS 18 fallback
            // already draws; iOS 26, over live content, needs neither.
            glassEffect(taoGlassStyle(tint: tint, interactive: interactive), in: shape)
                .overlay { shape.stroke(TaoUIColor.glassEdge, lineWidth: 0.5) }
                .shadow(color: shadow ? Color.black.opacity(0.12) : .clear, radius: shadow ? 6 : 0, y: shadow ? 2 : 0)
            #else
            glassEffect(taoGlassStyle(tint: tint, interactive: interactive), in: shape)
            #endif
        } else {
            modifier(TaoUILegacyGlass(shape: shape, tint: tint, shadow: shadow))
        }
    }

    /// The one prominent button style of the app, always tinted `accentFill` so its white label keeps
    /// its measured contrast in both appearances. A colour theme's accent can be light (§2.10), so
    /// there the label takes the theme's `onAccent`; the house theme keeps the system's white.
    @ViewBuilder
    func taoProminentButtonStyle() -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            buttonStyle(.glassProminent).tint(TaoUIColor.accentFill).modifier(TaoUIOnAccentLabel())
        } else {
            buttonStyle(.borderedProminent).tint(TaoUIColor.accentFill).modifier(TaoUIOnAccentLabel())
        }
    }

    /// The bordered/secondary button style (Talk capsule, header buttons).
    @ViewBuilder
    func taoGlassButtonStyle() -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }

    /// Hosts the composer: a real bar on 26 (the timeline scrolls under it), a safe-area inset with
    /// `.bar` and a top hairline on 18.
    @ViewBuilder
    func taoBottomBar<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            safeAreaBar(edge: .bottom) { content() }
        } else {
            safeAreaInset(edge: .bottom) {
                content()
                    .background(alignment: .top) {
                        ZStack(alignment: .top) {
                            Rectangle().fill(.bar)
                            Rectangle()
                                .fill(Color.primary.opacity(0.10))
                                .frame(height: 0.5)
                        }
                        .ignoresSafeArea(edges: .bottom)
                    }
            }
        }
    }

    /// Hosts the top stack (pinned bar, bot banner).
    @ViewBuilder
    func taoTopBar<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            safeAreaBar(edge: .top) { content() }
        } else {
            safeAreaInset(edge: .top) { content() }
        }
    }

    /// The **hard** scroll edge: content passing under the bar is cut at a definite edge instead of
    /// being softly blurred behind it. A no-op on 18.
    ///
    /// Used for the top of the chat timeline (§2.6 "Nav bars"). The automatic soft edge attenuates
    /// content far too little there: a message scrolling under the iOS chat header measured 15.7:1
    /// through the bar and collided with the "typing…" subtitle, and at AX5 a whole bubble read
    /// through the header while the glass pinned bar — sampling the blue bubble behind it — flipped
    /// to a dark appearance in light mode (final audit). The macOS twin has always been opaque here
    /// (`toolbarBackground(chatBackground, …)` + `toolbarBackgroundVisibility(.visible)`), so this is
    /// also what makes the two headers agree. The composer keeps its spec'd `.soft` bottom edge.
    @ViewBuilder
    func taoHardScrollEdge(_ edges: Edge.Set) -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            scrollEdgeEffectStyle(.hard, for: edges)
        } else {
            self
        }
    }

    /// The soft scroll edge under a bar on 26; a no-op on 18.
    @ViewBuilder
    func taoSoftScrollEdge(_ edges: Edge.Set) -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }

    /// Marks a glass element so 26 can morph it into another one with the same id (mic ↔ send).
    @ViewBuilder
    func taoGlassID<ID: Hashable & Sendable>(_ id: ID, in ns: Namespace.ID) -> some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            glassEffectID(id, in: ns)
        } else {
            self
        }
    }
}

/// Groups neighbouring glass elements so they blend and morph together on 26; plain content on 18.
struct TaoUIGlassGroup<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    init(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if !TaoUIRuntime.forceLegacyChrome, #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

/// The iOS 18 / Reduce Transparency branch of `taoGlass`.
private struct TaoUILegacyGlass<S: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let shape: S
    let tint: Color?
    let shadow: Bool

    /// The tint sits **on top of** the surface and **below** the content: `Glass.tint` on 26 colours
    /// the material, not the label, and the opaque Reduce-Transparency surface would hide a tint that
    /// was chained behind it. The caller's alpha is used as given — spec §2.6 has the call sites pass
    /// the final value (`.red.opacity(0.12)` for the recording bar, opaque `accentFill` for the walkie
    /// button, whose 18 fallback is a solid circle) — so it is never multiplied a second time here.
    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(surface)
                    shape.fill(tint ?? Color.clear)
                }
            }
            .overlay { shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5) }
            .shadow(
                color: shadow && !reduceTransparency ? Color.black.opacity(0.15) : .clear,
                radius: shadow ? 8 : 0,
                y: shadow ? 3 : 0
            )
    }

    private var surface: AnyShapeStyle {
        reduceTransparency ? AnyShapeStyle(TaoUIOpaqueSurface.color) : AnyShapeStyle(.regularMaterial)
    }
}

/// The opaque stand-in for a material when Reduce Transparency is on.
nonisolated private enum TaoUIOpaqueSurface {
    static var color: Color {
        #if os(macOS)
        return Color(nsColor: .windowBackgroundColor)
        #endif
        #if os(iOS)
        return Color(uiColor: .secondarySystemBackground)
        #endif
    }
}

struct TaoAIResultSheet: View {
    let request: TaoAIRequest
    let complete: @MainActor (TaoAIRequest) async throws -> TaoAICompleteResponse

    @Environment(\.dismiss) private var dismiss
    @State private var isSending = false
    @State private var result: TaoAICompleteResponse?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[5]) {
                Label(request.action.title, systemImage: request.action == .translate ? "character.bubble" : "checklist")
                    .font(.headline)

                Group {
                    if let result {
                        ScrollView {
                            Text(result.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(.vertical, TaoUIMetrics.space[2])
                        }
                        .accessibilityLabel(Text("AI result"))
                    } else {
                        Text(request.text)
                            .font(.body)
                            .lineLimit(6)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if result == nil {
                    Label(
                        "This text will be sent to your server and OpenRouter. It is not end-to-end encrypted.",
                        systemImage: "lock.open"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if isSending {
                    HStack(spacing: TaoUIMetrics.space[3]) {
                        ProgressView()
                        Text("Waiting for AI…").foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 0)

                if let result {
                    HStack {
                        Button("Copy Result") { copy(result.text) }
                            .taoGlassButtonStyle()
                        Spacer()
                        Button("Done") { dismiss() }
                            .taoProminentButtonStyle()
                    }
                } else {
                    Button {
                        isSending = true
                        errorMessage = nil
                    } label: {
                        if isSending {
                            Text("Sending…")
                        } else {
                            Label("Send to AI", systemImage: "arrow.up.right")
                        }
                    }
                    .taoProminentButtonStyle()
                    .disabled(isSending)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(TaoUIMetrics.space[6])
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(request.action.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: isSending) {
                guard isSending else { return }
                do {
                    result = try await complete(request)
                } catch {
                    errorMessage = error.localizedDescription
                }
                isSending = false
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 420)
            #endif
            #if os(iOS)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #endif
        }
    }

    private func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        #if os(iOS)
        UIPasteboard.general.string = text
        #endif
    }
}

/// A prominent button's label in a colour theme's `onAccent` (§2.10); nothing in the house theme.
private struct TaoUIOnAccentLabel: ViewModifier {
    func body(content: Content) -> some View {
        if TaoThemeStore.shared.tokens.isHouse {
            content
        } else {
            content.foregroundStyle(TaoUIColor.onAccent)
        }
    }
}

// MARK: - Replies (docs/client.md "Replies", client-ui.md §4.8.6a)

/// What a reply's bubble shows of the message it quotes, resolved by the model
/// (`replyQuote(for:)` on each platform) from the quoted message it holds, else the snapshot.
struct TaoReplyQuote: Equatable {
    /// The roster name of the quoted author, "You" for one's own.
    var authorName: String
    /// The one line (`TaoReplies.quoteLine`).
    var line: String
    var isDeleted: Bool
    /// The quoted message's photo or video poster bytes when this device has them inline: the 32 pt
    /// thumbnail. `thumbnailKey` names them for `TaoReplyThumbnailCache`.
    var thumbnailKey: String?
    var thumbnailData: Data?
    /// The quoted message is not held in this chat here: the name line says "Not found in this
    /// chat" and names the author only when `TaoReplies.quotedAuthor` allows.
    var isNotHeld = false
}

/// The 32 pt thumbnails of quoted photos, decoded once per quoted message (a bubble's body runs
/// on every publish; decoding a full photo there would stall scrolling).
@MainActor
enum TaoReplyThumbnailCache {
    private static var images: [String: CGImage] = [:]
    private static var missing: Set<String> = []

    static func image(key: String, data: Data) -> CGImage? {
        if let cached = images[key] { return cached }
        guard !missing.contains(key) else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 96,
              ] as CFDictionary) else {
            missing.insert(key)
            return nil
        }
        if images.count > 256 { images.removeAll() }
        images[key] = image
        return image
    }
}

/// The quote at the top of a reply's bubble (§4.8.6a): a 3 pt bar in the author's colour, the
/// author's name over one line of the quote, on `codeBackground` with radius 6, as wide as its
/// words up to the bubble's max (a short reply is not widened to the max by its quote).
/// A sibling of the text layer: one tap or click jumps to the quoted message.
struct TaoReplyQuoteBlock: View {
    let quote: TaoReplyQuote
    let isOutgoing: Bool
    let action: () -> Void

    private static let thumbnailSize: CGFloat = 32

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[2]) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(accent)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(quote.authorName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(quote.line)
                    .font(.caption)
                    .italic(quote.isDeleted)
                    .foregroundStyle(isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            // The quote hugs its words (up to the bubble's max) rather than widening a short reply.
            .layoutPriority(1)
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.thumbnailSize, height: Self.thumbnailSize)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
        }
        .padding(.vertical, TaoUIMetrics.space[1])
        .padding(.leading, TaoUIMetrics.space[1])
        .padding(.trailing, TaoUIMetrics.space[2])
        .fixedSize(horizontal: false, vertical: true)
        .background(TaoUIColor.codeBackground(outgoing: isOutgoing), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(TaoReplies.replyTo(quote.authorName)): \(quote.line)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text(TaoReplies.showOriginal), action)
    }

    /// The author's colour: `accentText` on paper; inside my own bubble, whose fill is the accent,
    /// the bubble's text colour (accent on accent would not read).
    private var accent: Color {
        isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText
    }

    private var thumbnail: CGImage? {
        guard let key = quote.thumbnailKey, let data = quote.thumbnailData, !data.isEmpty else { return nil }
        return TaoReplyThumbnailCache.image(key: key, data: data)
    }
}

/// The reply bar over a composer (§4.8.6a), the twin of the edit accessory (§4.10 ④):
/// `arrowshape.turn.up.left` · "Reply to <name>" over the quote's line · ✕.
struct TaoReplyComposerBar: View {
    let authorName: String
    let line: String
    /// The ✕'s glyph and its hit target: each platform's edit accessory numbers.
    var glyphSize: CGFloat
    var buttonSize: CGFloat
    var cornerRadius: CGFloat
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.caption)
                .foregroundStyle(TaoUIColor.accentText)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(TaoReplies.replyTo(authorName))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaoUIColor.accentText)
                    .lineLimit(1)
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: glyphSize))
                    .foregroundStyle(.secondary)
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TaoReplies.cancelReply)
            .accessibilityLabel(Text(TaoReplies.cancelReply))
        }
        .padding(.leading, TaoUIMetrics.space[4])
        .background(TaoUIColor.bannerBackground, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
