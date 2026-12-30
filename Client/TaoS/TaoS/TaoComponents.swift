//
//  TaoComponents.swift
//  TaoS
//
//  Per-target leaf views of the design system (design-spec §10.8). The shared file `TaoUI.swift`
//  holds only §10.1–§10.7; anything that binds to a model type or exists once per platform lives
//  here (macOS) and in `TaoSiOS/TaoIOSComponents.swift` (iOS).
//
//  Step 0c seeds this file with the brand mark; the badges, dots, toast, chips and avatar mapper
//  arrive with the steps that first show them (plan §1.2).
//

import Accessibility
import AppKit
import SwiftUI

/// The ensō (design-spec §2.9): the brand mark, drawn in code — there is no image asset. It takes
/// its colour from the foreground style, so an empty state passes `.secondary` and the Welcome page
/// passes the ink accent. Sizes in use: 120 (onboarding), 64 (empty states), 24 (Settings footer),
/// 320 (the walkie watermark, at 6 % opacity).
struct TaoEnsoMark: View {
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

// MARK: - Chat-list leaves (design-spec §4.3, §10.8)

/// The unread capsule of a chat row: `accentFill` with white digits, capped at "99+" (M-LIST-04
/// PRESERVE: monospaced digits, a11y "<n> unread").
struct TaoUnreadBadge: View {
    let count: Int
    /// A muted chat's count is as true and less loud: grey.
    var isMuted = false

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.caption2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(isMuted ? Color.white : TaoUIColor.onAccent)
                .padding(.horizontal, TaoUIMetrics.space[2])
                .padding(.vertical, TaoUIMetrics.space[0])
                .background(Capsule().fill(isMuted ? AnyShapeStyle(Color.gray) : AnyShapeStyle(TaoUIColor.accentFill)))
                .accessibilityLabel(
                    Text(String(localized: "\(count) unread", comment: "Accessibility label of the unread badge"))
                )
        }
    }
}

/// The "Bot" capsule that accompanies the squircle avatar wherever a bot is named (spec §2.1, §4.3).
/// The shape alone is a cue; this is the word that makes it readable without colour or shape vision.
struct TaoKindBadge: View {
    var body: some View {
        Text(String(localized: "Bot", comment: "Badge next to a bot's name"))
            .font(.caption2.weight(.medium))
            .foregroundStyle(TaoUIColor.kindBadgeText)
            .padding(.horizontal, TaoUIMetrics.space[1])
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(TaoUIColor.kindBadgeFill)
            )
            .accessibilityHidden(true)
    }
}

/// The three-dot "typing" animation (spec §2.8, §10.8): •, ••, ••• at 0.4 s, static "•••" with
/// Reduce Motion. Used by the chat row now and by the streaming bubble from M3.
struct TaoTypingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Text(verbatim: "•••")
            } else {
                TimelineView(.periodic(from: .now, by: 0.4)) { context in
                    Text(verbatim: String(repeating: "•", count: Self.dotCount(at: context.date)))
                        .frame(minWidth: 14, alignment: .leading)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// 1 → 2 → 3 dots, keyed off the wall clock so every indicator in the window is in step.
    nonisolated static func dotCount(at date: Date) -> Int {
        Int(date.timeIntervalSinceReferenceDate / 0.4) % 3 + 1
    }
}

/// The delivery glyph of my own messages (spec §2.7, §4.8.4): clock / ✓ / ✓✓ overlapped by −4.5 pt,
/// because there is no system double-check symbol. The kept words "Sending..." / "Sent" / "Read"
/// are both its tooltip and its accessibility label (M-A11Y-01, M-BUB-03 PRESERVE).
struct TaoDeliveryGlyph: View {
    let state: TaoDeliveryState
    /// The footer glyph size (§2.7). Fixed rather than a `Font`, because the double tick's overlap
    /// has to scale with it.
    var size: CGFloat = 10

    var body: some View {
        glyph
            // §2.7: "glyphs inside bubbles are semibold".
            .font(.system(size: size, weight: .semibold))
            .help(state.label)
            .accessibilityLabel(Text(state.label))
    }

    @ViewBuilder
    private var glyph: some View {
        switch state {
        case .pending:
            Image(systemName: "clock")
        case .sent:
            Image(systemName: "checkmark")
        case .read:
            // §2.7's −4.5 pt was measured against iOS's 13 pt glyph — a third of its width. Applied
            // verbatim to the Mac's 10 pt footer it overlaps well over half, and the two ticks merge
            // into one illegible scribble that a user cannot tell from the single **Sent** tick
            // (final audit). Proportional, it is −4.5 pt at 13 pt and −3.5 pt at 10 pt.
            HStack(spacing: -size * 0.35) {
                Image(systemName: "checkmark")
                Image(systemName: "checkmark")
            }
        }
    }
}

/// A `TaoContact` rendered by the shared `TaoUIAvatar`: photo or deterministic initials gradient,
/// squircle plus presence dot for bots (G-32, spec §2.2).
struct TaoContactAvatar: View {
    let contact: TaoContact
    let size: CGFloat
    var isOnline = false
    /// True inside a combined element that already says the name (a chat row, the header).
    var accessibilityHidden = false
    /// A video avatar's cached file: the large avatars loop it, a tapped row avatar plays it once.
    var videoURL: URL?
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
            // pixels that circle needs. A contact photo arrives uncropped — the measured one is
            // 4 MB — and this ran at full resolution on every body pass of every sidebar row.
            image: contact.avatar
                .flatMap { TaoImageThumbnail.filling($0.data, points: size) }
                .map(Image.init(nsImage:)),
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
/// place, on a click that never opens the row; any other contact's avatar is part of the row.
struct TaoRowContactAvatar: View {
    let contact: TaoContact
    let size: CGFloat
    var isOnline = false
    /// Which list the row is in ("chats", "directory"), so the row's accessibility action names the
    /// same avatar: `TaoRowContactAvatar.key(surface:contact:)`.
    let surface: String
    let serverURL: String

    static func key(surface: String, contact: TaoContact) -> String {
        "\(surface)-\(contact.accountID)"
    }

    var body: some View {
        TaoAvatarTapToPlay(
            key: Self.key(surface: surface, contact: contact),
            accountID: contact.accountID,
            reference: contact.avatarVideo,
            serverURL: serverURL
        ) { playback in
            TaoContactAvatar(
                contact: contact,
                size: size,
                isOnline: isOnline,
                // The row is one combined element and already says the name (spec §2.2).
                accessibilityHidden: true,
                videoURL: playback.url,
                videoMode: .once(onEnd: playback.end),
                isLoadingVideo: playback.isFetching
            )
        }
    }
}

/// Contact Info's hero (§4.15): the contact's avatar as a square the width of the panel, its video
/// avatar looping in it.
struct TaoContactHeroAvatar: View {
    let contact: TaoContact
    var videoURL: URL?

    var body: some View {
        TaoUIHeroAvatar(
            image: contact.avatar
                .flatMap { TaoImageThumbnail.filling($0.data, points: TaoUIMetrics.heroAvatarMaxSide) }
                .map(Image.init(nsImage:)),
            name: contact.displayName,
            seed: contact.accountID,
            videoURL: videoURL
        )
        .frame(maxWidth: TaoUIMetrics.heroAvatarMaxSide)
    }
}

// MARK: - Connection state (design-spec §4.21)

/// The only connection words in the app, macOS side (§4.21): the me-bar line and, through
/// `TaoChatStatus`, the chat header. `TaoChatStatus` has no "online" case because a connected client
/// says nothing in a chat header; the footer does say "Online", so it resolves here.
enum TaoConnectionState: Equatable {
    case online
    case updating
    case reconnecting(seconds: Int)
    case offline

    static func resolve(isOnline: Bool, isSyncing: Bool, reconnectIn: Int?) -> TaoConnectionState {
        if !isOnline {
            if let seconds = reconnectIn {
                return .reconnecting(seconds: seconds)
            }
            return .offline
        }
        return isSyncing ? .updating : .online
    }

    var text: String {
        switch self {
        case .online:
            return String(localized: "Online", comment: "Connection footer: the client is connected")
        case .updating:
            return String(localized: "Updating…", comment: "Connection footer: the startup sync is running")
        case .reconnecting(let seconds):
            return String(
                localized: "Reconnecting in \(seconds)s",
                comment: "Connection footer: countdown until the next connection attempt"
            )
        case .offline:
            return String(localized: "Offline", comment: "Connection footer: the client is not connected")
        }
    }

    var color: Color {
        switch self {
        case .online:
            return TaoUIColor.online
        case .updating, .reconnecting:
            return TaoUIColor.connecting
        case .offline:
            return TaoUIColor.offline
        }
    }
}

/// The 8 pt dot of the connection line (M-LIST-06 PRESERVE: its accessibility label is its text).
struct TaoConnectionDot: View {
    let state: TaoConnectionState

    var body: some View {
        Circle()
            .fill(state.color)
            .frame(width: 8, height: 8)
            .accessibilityLabel(Text(state.text))
    }
}

// MARK: - Toast (design-spec §4.21)

/// One piece of feedback, shown as a capsule at the top of the surface that owns it. Content, never
/// glass, would be wrong here: the toast floats over content, so it is glass (spec §2.6).
struct TaoToast: View {
    let feedback: TaoFeedback
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            Image(systemName: iconName)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text(feedback.text)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let action = feedback.action {
                Button(Self.actionTitle(action)) {
                    Self.perform(action)
                    onDismiss()
                }
                .buttonStyle(.link)
            }
        }
        // Spec §2.4: the Mac toast is 14 h / 10 v inside a capsule of at most 480 pt.
        .padding(.horizontal, 14)
        .padding(.vertical, TaoUIMetrics.space[4])
        .frame(maxWidth: 480, alignment: .leading)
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
        // Spec §4.21 asks for a shadow on the macOS 15 material branch; the glass branch gets the
        // same soft one, because a toast floats over a list of high-contrast rows and glass alone
        // lets them read straight through it (iOS took this decision in I1; unified at S1).
        .compositingGroup()
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .contentShape(Capsule())
        .onTapGesture(perform: onDismiss)
        .gesture(DragGesture(minimumDistance: 12).onEnded { _ in onDismiss() })
        .accessibilityElement(children: .combine)
        // Clicking or dragging dismisses; Full Keyboard Access, Voice Control and VoiceOver need a
        // named door to the same thing (iOS has had one since I1).
        .accessibilityAction(named: Text(String(localized: "Dismiss", comment: "Toast accessibility action"))) {
            onDismiss()
        }
    }

    private var iconName: String {
        switch feedback.kind {
        case .error:
            return "exclamationmark.triangle.fill"
        case .success:
            return "checkmark.circle.fill"
        case .info:
            return "info.circle"
        }
    }

    private var iconColor: Color {
        switch feedback.kind {
        case .error:
            return TaoUIColor.connecting
        case .success:
            return TaoUIColor.online
        case .info:
            return TaoUIColor.accentText
        }
    }

    static func actionTitle(_ action: TaoFeedback.Action) -> String {
        switch action {
        case .openSettings:
            return String(localized: "Open Settings", comment: "Toast action")
        case .openPrivacySettings:
            return String(localized: "Open Privacy Settings…", comment: "Toast action")
        case .openNotificationSettings:
            return String(localized: "Open Notification Settings…", comment: "Toast action")
        }
    }

    /// The two macOS actions open a System Settings pane; `openSettings` is the iOS-only one and has
    /// no macOS meaning (the Settings scene has its own ⌘, door).
    ///
    /// §4.10 / §4.16.2: "if `open` returns false, fall back to the `x-apple.systempreferences:`
    /// root". A pane anchor that a future System Settings drops would otherwise leave the button
    /// doing nothing at all (M5 → M6 audit item 2).
    static func perform(_ action: TaoFeedback.Action) {
        let urlString: String?
        switch action {
        case .openPrivacySettings:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .openNotificationSettings:
            urlString = TaoSystemSettings.notificationsURLString
        case .openSettings:
            urlString = nil
        }
        guard let urlString else { return }
        TaoSystemSettings.open(urlString)
    }
}

/// The System Settings doors of §4.10 / §4.16.2, in one place because the toast action and the
/// Settings window's "Open Notification Settings…" open the same pane and share the fallback.
enum TaoSystemSettings {
    /// The app's own row in Notifications; the bundle id is what selects it.
    static var notificationsURLString: String {
        guard let bundleID = Bundle.main.bundleIdentifier else { return root }
        return "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)"
    }

    static let root = "x-apple.systempreferences:"

    /// Opens a pane, falling back to the System Settings root when the anchor is not understood.
    static func open(_ urlString: String) {
        if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
            return
        }
        guard let fallback = URL(string: root) else { return }
        NSWorkspace.shared.open(fallback)
    }
}

// MARK: - Copy confirmations (design-spec §4.21 class E)

/// A button that confirms **on itself**: its label becomes "Copied ✓" for two seconds instead of
/// raising a toast (§4.21 class E — "Contact link copied.", "Account ID copied." reach the Activity
/// log and nothing else). Used by the Account ID row and by Share My Contact's Copy Link.
struct TaoCopyButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder var label: (_ didCopy: Bool) -> Label

    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            action()
            didCopy = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                didCopy = false
            }
        } label: {
            label(didCopy)
        }
        .onDisappear { resetTask?.cancel() }
    }

    /// The confirmed wording, so both call sites say the same thing.
    static var copiedTitle: String {
        String(localized: "Copied ✓", comment: "A copy button confirming on itself")
    }
}

extension View {
    /// Hosts `model.feedback` at the top of this surface (spec §4.21). `contactID` scopes it: a chat
    /// shows feedback for its own contact and unscoped feedback; a list or a sheet passes nil and
    /// shows only unscoped feedback. `isActive` is the §3.7 "topmost surface" rule.
    func taoToastHost(model: TaoClientModel, contactID: String? = nil, isActive: Bool = true) -> some View {
        modifier(TaoToastHost(model: model, contactID: contactID, isActive: isActive))
    }
}

private struct TaoToastHost: ViewModifier {
    @Bindable var model: TaoClientModel
    let contactID: String?
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visible: TaoFeedback? {
        guard isActive, let feedback = model.feedback else { return nil }
        guard feedback.contactID == nil || feedback.contactID == contactID else { return nil }
        return feedback
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let feedback = visible {
                    TaoToast(feedback: feedback) {
                        model.dismissFeedback(feedback.id)
                    }
                    .padding(.top, TaoUIMetrics.space[5])
                    .padding(.horizontal, TaoUIMetrics.space[6])
                    .transition(reduceMotion
                        ? .opacity
                        : .move(edge: .top).combined(with: .opacity))
                    // The auto-dismiss timer and the VoiceOver announcement belong to the **model**
                    // (`report` → `scheduleFeedbackDismissal`): the main window, the Thread window
                    // and the Settings window all host the same feedback, and a timer here gave one
                    // toast three timers and three announcements (S1 → M6 note in requests-mac.md).
                    // A host only draws and dismisses on demand.
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: visible?.id)
    }
}
