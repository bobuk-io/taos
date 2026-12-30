//
//  TaoIOSComponents.swift
//  TaoSiOS
//
//  Per-target leaf views of the design system (design-spec §10.8). The shared file `TaoUI.swift`
//  holds only §10.1–§10.7; anything that binds to a model type or exists once per platform lives
//  in `TaoS/TaoComponents.swift` (macOS) and here (iOS).
//
//  Step 0c seeded this file with the brand mark; step I1 adds the leaves the app shell shows —
//  the avatar mapper, the unread and kind badges, the connection dot, the typing indicator and the
//  toast with its host. The bubble-side leaves (chips, glyphs, day capsules, jump button) arrive
//  with steps I3/I4.
//

import SwiftUI
import UIKit

/// The ensō (design-spec §2.9): the brand mark, drawn in code — there is no image asset. It takes
/// its colour from the foreground style, so an empty state passes `.secondary` and the Welcome page
/// passes the ink accent. Sizes in use: 120 (onboarding), 64 (empty states), 24 (Settings footer),
/// 320 (the walkie watermark, at 6 % opacity).
struct TaoIOSEnsoMark: View {
    private let size: CGFloat

    init(size: CGFloat) {
        self.size = size
    }

    var body: some View {
        // One filled outline, tapered (`TaoUIEnsoBrush`). Two layered strokes — the spec's literal
        // recipe — do nothing in an opaque colour and double the alpha of the last 30 % in a
        // translucent one, which is what put a darker crescent on every `.secondary` empty state.
        TaoUIEnsoBrush()
            .fill(style: FillStyle(eoFill: false, antialiased: true))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Avatar (design-spec §2.2, §10.2)

/// The one place that turns a `TaoIOSContact` into the shared `TaoUIAvatar`: a photo or the
/// deterministic gradient initials, a **squircle** with a presence dot for bots, a circle for
/// people (I-LIST-08 / G-32).
///
/// `accessibilityHidden` is for combined elements — a chat row reads its own label, and the
/// avatar inside it must not be a second VoiceOver stop (spec §2.2). The row then carries the
/// word "Online" itself, because the dot's own `accessibilityValue` goes with the hidden avatar.
struct TaoIOSContactAvatar: View {
    let contact: TaoIOSContact
    let size: CGFloat
    var isOnline: Bool = false
    var accessibilityHidden: Bool = false
    /// A video avatar's cached file: the large avatars loop it, a tapped row avatar plays it once.
    var videoURL: URL? = nil
    var videoMode: TaoUIAvatarVideoMode = .loop
    var isLoadingVideo = false

    var body: some View {
        if contact.isWe {
            TaoWeAvatar(size: size, accessibilityHidden: accessibilityHidden)
        } else if contact.isGroup {
            TaoGroupAvatar(groupID: contact.id, size: size, accessibilityHidden: accessibilityHidden)
        } else {
            contactAvatar
        }
    }

    private var contactAvatar: some View {
        TaoUIAvatar(
            // G-37: the face is a `size` pt circle filled by `scaledToFill`, so it is decoded to the
            // pixels that circle needs. A contact photo comes straight out of `PhotosPicker` with no
            // crop — the measured one is 4 MB — and this ran at full resolution on every body pass of
            // every chat row.
            image: contact.avatar
                .flatMap { TaoIOSImageThumbnail.filling($0.data, points: size) }
                .map { Image(uiImage: $0) },
            name: contact.displayName,
            seed: contact.accountID,
            size: size,
            shape: contact.isBot ? .squircle : .circle,
            isOnline: isOnline,
            accessibilityHidden: accessibilityHidden,
            videoURL: videoURL,
            videoMode: videoMode,
            isLoadingVideo: isLoadingVideo
        )
    }
}

/// The avatar of a chat or contacts row (§2.2): a contact with a video avatar plays it once, in
/// place, on a tap that never opens the row; any other contact's avatar is part of the row.
struct TaoIOSRowContactAvatar: View {
    let contact: TaoIOSContact
    let size: CGFloat
    var isOnline: Bool = false
    /// Which list the row is in ("chats", "directory"), so the row's accessibility action names the
    /// same avatar: `TaoIOSRowContactAvatar.key(surface:contact:)`.
    let surface: String
    let serverURL: String

    static func key(surface: String, contact: TaoIOSContact) -> String {
        "\(surface)-\(contact.accountID)"
    }

    var body: some View {
        TaoAvatarTapToPlay(
            key: Self.key(surface: surface, contact: contact),
            accountID: contact.accountID,
            reference: contact.avatarVideo,
            serverURL: serverURL
        ) { playback in
            TaoIOSContactAvatar(
                contact: contact,
                size: size,
                isOnline: isOnline,
                accessibilityHidden: true,
                videoURL: playback.url,
                videoMode: .once(onEnd: playback.end),
                isLoadingVideo: playback.isFetching
            )
        }
    }
}

/// Contact Info's hero (§4.15): the contact's avatar as a square the width of the page — edge to
/// edge on iPhone (`cornerRadius` 0), the inspector's width capped and rounded elsewhere — its video
/// avatar looping in it.
struct TaoIOSContactHeroAvatar: View {
    let contact: TaoIOSContact
    var cornerRadius: CGFloat = TaoUIMetrics.heroAvatarRadius
    var videoURL: URL? = nil

    var body: some View {
        TaoUIHeroAvatar(
            image: contact.avatar
                .flatMap { TaoIOSImageThumbnail.filling($0.data, points: TaoUIMetrics.heroAvatarMaxSide) }
                .map { Image(uiImage: $0) },
            name: contact.displayName,
            seed: contact.accountID,
            cornerRadius: cornerRadius,
            videoURL: videoURL
        )
    }
}

// MARK: - Badges (design-spec §4.3, §2.1)

/// The unread count of a chat row or tab: an `accentFill` capsule with white monospaced digits,
/// capped at "99+" (I-LIST-02 PRESERVE, a11y "<n> unread").
struct TaoIOSUnreadBadge: View {
    let unreadCount: Int
    /// A muted chat's count is as true and less loud: grey.
    var isMuted = false

    var body: some View {
        Text(unreadCount > 99 ? "99+" : "\(unreadCount)")
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(isMuted ? Color.white : TaoUIColor.onAccent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(isMuted ? AnyShapeStyle(Color.gray) : AnyShapeStyle(TaoUIColor.accentFill)))
            .accessibilityLabel(Text(String(localized: "\(unreadCount) unread", comment: "Unread badge")))
    }
}

/// The "Bot" capsule next to a bot's name (spec §2.1 `kindBadgeFill` / `kindBadgeText`). It is
/// text, not only a shape, so "Differentiate Without Colour" is satisfied by itself.
struct TaoIOSKindBadge: View {
    var body: some View {
        Text(String(localized: "Bot", comment: "Kind badge on a bot's row"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(TaoUIColor.kindBadgeText)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(TaoUIColor.kindBadgeFill))
            .accessibilityHidden(true)  // the row's own label already says ", bot"
    }
}

// MARK: - Connection (design-spec §4.21)

/// The only connection words in the app (spec §4.21). The lamp, the iPad me-bar and the Chats
/// title all resolve through this, so they can never disagree.
enum TaoIOSConnectionState: Equatable {
    case connected
    case updating
    case offline

    static func resolve(isOnline: Bool, isSyncing: Bool) -> TaoIOSConnectionState {
        if !isOnline { return .offline }
        return isSyncing ? .updating : .connected
    }

    var color: Color {
        switch self {
        case .connected: return TaoUIColor.online
        case .updating: return TaoUIColor.connecting
        case .offline: return TaoUIColor.offline
        }
    }

    /// The me-bar / lamp text ("Updating…" keeps its ellipsis).
    var text: String {
        switch self {
        case .connected:
            return String(localized: "Connected", comment: "Connection state: online and synced")
        case .updating:
            return String(localized: "Updating…", comment: "Connection state: the startup sync is running")
        case .offline:
            return String(localized: "Offline", comment: "Connection state: not connected")
        }
    }

    /// The VoiceOver label of the lamp; the latest `status` is its value (I-LIST-07 PRESERVE).
    var accessibilityLabel: String {
        switch self {
        case .connected:
            return String(localized: "Connected", comment: "Connection state: online and synced")
        case .updating:
            return String(localized: "Updating", comment: "Connection lamp accessibility label while syncing")
        case .offline:
            return String(localized: "Offline", comment: "Connection state: not connected")
        }
    }

    /// The Chats screen title: only a problem is worth the title bar.
    var chatsTitle: String {
        switch self {
        case .connected:
            return String(localized: "Chats", comment: "Title of the chats list")
        case .updating, .offline:
            return text
        }
    }

    var isSyncing: Bool { self == .updating }
}

/// The lamp / me-bar dot itself. Its label is its text, exactly as the Mac's (M-LIST-06 kept).
struct TaoIOSConnectionDot: View {
    let state: TaoIOSConnectionState
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(state.color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Delivery glyph (design-spec §2.7, §4.8.4)

/// The state of my own message: `clock` while it is being sent, one `checkmark` once the server
/// has it, two overlapped ones once the peer has read it (there is no system double check). The
/// words stay "Sending..." / "Sent" / "Read" (I-BUB-02 PRESERVE).
struct TaoIOSDeliveryGlyph: View {
    let state: TaoIOSDeliveryState
    var size: CGFloat = 13

    var body: some View {
        Group {
            switch state {
            case .pending:
                Image(systemName: "clock")
            case .sent:
                Image(systemName: "checkmark")
            case .read:
                // §2.7's −4.5 pt, expressed against the glyph size it was measured at (13 pt), so
                // the 12 pt bubble footer and the Mac's 10 pt one keep the same proportion and the
                // two ticks stay legible as two (final audit).
                HStack(spacing: -size * 0.35) {
                    Image(systemName: "checkmark")
                    Image(systemName: "checkmark")
                }
            }
        }
        .font(.system(size: size, weight: .semibold))
        .accessibilityLabel(Text(state.label))
    }
}

// MARK: - Typing (design-spec §2.8, §4.8.9)

/// Three dots that breathe once per 0.4 s — driven by a `TimelineView`, never a `Timer`, and
/// static under Reduce Motion (spec §2.8).
struct TaoIOSTypingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                dots(step: 0)
            } else {
                TimelineView(.periodic(from: .now, by: 0.4)) { context in
                    dots(step: Int(context.date.timeIntervalSinceReferenceDate / 0.4) % 3)
                }
            }
        }
        .accessibilityLabel(Text(String(localized: "typing", comment: "Accessibility label of the typing indicator")))
    }

    private func dots(step: Int) -> some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .frame(width: 4, height: 4)
                    .opacity(index == step ? 1 : 0.35)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Toast (design-spec §4.21)

/// One feedback capsule. It only renders: the model owns the auto-dismiss timer, because every
/// window and every surface hosts the same `feedback` and only one timer may own it.
struct TaoIOSToast: View {
    let feedback: TaoIOSFeedback
    let dismiss: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
            Text(feedback.text)
                .font(.subheadline)
                .foregroundStyle(TaoUIColor.incomingText)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if let action = feedback.action {
                Button(actionTitle(action)) { perform(action) }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(TaoUIColor.accentText)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .taoGlass(Capsule())
        // §4.21 "A toast never covers …": it still floats over whatever is under it, so the surface
        // has to be its own. Glass alone let a chat row's avatar, name, preview, time and badge read
        // straight through the capsule (final audit, `ios-26-offline`); the opaque capsule behind the
        // glass keeps the glass highlight and the stroke while stopping the bleed-through.
        .background {
            Capsule()
                .fill(TaoUIColor.incomingBubble)
                .overlay { Capsule().stroke(TaoUIColor.incomingStroke, lineWidth: 0.5) }
        }
        // Spec §4.21 asks for a shadow on the iOS 18 material branch; the glass branch gets the
        // same soft one, because a toast floats over a list of high-contrast rows and glass alone
        // lets them read straight through it.
        .compositingGroup()
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .contentShape(Capsule())
        .onTapGesture { dismiss() }
        .gesture(
            DragGesture(minimumDistance: 12).onEnded { value in
                if abs(value.translation.height) > 12 || abs(value.translation.width) > 24 { dismiss() }
            }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityAction(named: Text(String(localized: "Dismiss", comment: "Toast accessibility action"))) {
            dismiss()
        }
    }

    private var icon: String {
        switch feedback.kind {
        case .error: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    /// §4.21's "orange / green / accent", taken from the design-system tokens rather than the system
    /// colours, so the two platforms' toasts are the same hue (unified at S1; macOS has always used
    /// these two). `connecting` is the amber of the connection lamp, `online` its green.
    private var iconColor: Color {
        switch feedback.kind {
        case .error: return TaoUIColor.connecting
        case .success: return TaoUIColor.online
        case .info: return TaoUIColor.accentText
        }
    }

    private func actionTitle(_ action: TaoIOSFeedback.Action) -> String {
        switch action {
        case .openSettings:
            return String(localized: "Open Settings", comment: "Toast action: open the app's Settings page")
        case .openNotificationSettings:
            return String(localized: "Open Notification Settings…", comment: "Toast action")
        }
    }

    private func perform(_ action: TaoIOSFeedback.Action) {
        let string: String
        switch action {
        case .openSettings: string = UIApplication.openSettingsURLString
        case .openNotificationSettings: string = UIApplication.openNotificationSettingsURLString
        }
        if let url = URL(string: string) { openURL(url) }
        dismiss()
    }
}

extension View {
    /// Hosts the toast on this surface: at the top, **below** the navigation bar and search field
    /// (the safe-area padding inside a `NavigationStack` is exactly that), never over the pinned
    /// bar, the banner or the composer.
    ///
    /// `isTopmost` is the §3.7 rule — the root hosts while no sheet is up, the sheet hosts while
    /// one is. `contactID` scopes a chat surface to its own feedback; a list passes nil and sees
    /// only unscoped feedback (spec §4.21).
    ///
    /// `includesUnscoped` is the iPad's answer to "one toast per window" (§4.21 "Host"): there the
    /// sidebar and the chat are visible at the same time, so the chat column takes only the feedback
    /// of its own contact and leaves the unscoped lines to the list it sits next to. On iPhone only
    /// one of the two surfaces is ever on screen, and both see everything.
    func taoIOSToastHost(
        model: TaoIOSModel,
        isTopmost: Bool,
        contactID: String? = nil,
        includesUnscoped: Bool = true
    ) -> some View {
        modifier(
            TaoIOSToastHost(
                model: model,
                isTopmost: isTopmost,
                contactID: contactID,
                includesUnscoped: includesUnscoped
            )
        )
    }
}

private struct TaoIOSToastHost: ViewModifier {
    @Bindable var model: TaoIOSModel
    let isTopmost: Bool
    let contactID: String?
    let includesUnscoped: Bool

    private var visibleFeedback: TaoIOSFeedback? {
        guard isTopmost, let feedback = model.feedback else { return nil }
        if let scope = feedback.contactID {
            guard scope == contactID else { return nil }
        } else {
            guard includesUnscoped else { return nil }
        }
        return feedback
    }

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let feedback = visibleFeedback {
                TaoIOSToast(feedback: feedback) { model.dismissFeedback(feedback.id) }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .safeAreaPadding(.top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: visibleFeedback?.id)
    }
}
