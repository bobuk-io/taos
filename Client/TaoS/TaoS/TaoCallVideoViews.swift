//
//  TaoCallVideoViews.swift
//  TaoS
//
//  The pictures of a video call as both Apple clients draw them (docs/client-ui.md §4.19.2): the
//  peer's over the whole surface, this device's own in a corner, and the lines over them. Each
//  platform puts its own controls on top (`TaoIOSCallVideoScreen`, `TaoMacCallWindow`).
//

import LiveKit
import SwiftUI

/// Sizes and rules of the stage, apart from the views so that they can be tested.
nonisolated enum TaoCallPictureLayout {
    #if os(macOS)
    static let preview = CGSize(width: 160, height: 90)
    #else
    static let preview = CGSize(width: 96, height: 128)
    #endif
    static let previewMargin: CGFloat = 16
    static let controlsTime: Duration = .seconds(4)

    /// The picture fills its place when that crops at most a third of it; else it has bars.
    static func fills(_ picture: CGSize?, in place: CGSize) -> Bool {
        guard let picture, picture.width > 0, picture.height > 0, place.width > 0, place.height > 0 else { return true }
        let (shape, room) = (picture.width / picture.height, place.width / place.height)
        return min(shape / room, room / shape) >= 2.0 / 3 - 0.001
    }

    enum Corner: CaseIterable, Sendable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing
    }

    /// Where the middle of the preview stands in `place`, clear of `insets` (the bars of controls).
    static func center(of corner: Corner, size: CGSize, in place: CGSize, insets: EdgeInsets) -> CGPoint {
        let (halfWidth, halfHeight) = (size.width / 2 + previewMargin, size.height / 2 + previewMargin)
        let x = switch corner {
        case .topLeading, .bottomLeading: insets.leading + halfWidth
        case .topTrailing, .bottomTrailing: place.width - insets.trailing - halfWidth
        }
        let y = switch corner {
        case .topLeading, .topTrailing: insets.top + halfHeight
        case .bottomLeading, .bottomTrailing: place.height - insets.bottom - halfHeight
        }
        return CGPoint(x: x, y: y)
    }

    static func nearestCorner(to point: CGPoint, size: CGSize, in place: CGSize, insets: EdgeInsets) -> Corner {
        func distance(_ corner: Corner) -> CGFloat {
            let center = center(of: corner, size: size, in: place, insets: insets)
            return hypot(center.x - point.x, center.y - point.y)
        }
        return Corner.allCases.min { distance($0) < distance($1) } ?? .topTrailing
    }
}

/// One picture of the call, drawn by LiveKit's own view.
struct TaoCallPicture {
    let track: any VideoTrack
    var fills = true
    /// The own front camera as in a mirror; what is sent never is.
    var isMirrored = false
    /// Off, the view takes no frames: Metal may not draw while the app is in the background.
    var isDrawing = true
    /// For picture in picture, which goes on where Metal may not draw.
    var usesSampleBuffers = false

    @MainActor
    private func update(_ view: VideoView) {
        let mode: VideoView.RenderMode = usesSampleBuffers ? .sampleBuffer : .auto
        if view.renderMode != mode { view.renderMode = mode }
        view.layoutMode = fills ? .fill : .fit
        view.mirrorMode = isMirrored ? .mirror : .off
        view.isEnabled = isDrawing
        if view.track !== track { view.track = track }
    }
}

#if os(macOS)
extension TaoCallPicture: NSViewRepresentable {
    func makeNSView(context: Context) -> VideoView {
        let view = VideoView()
        update(view)
        return view
    }

    func updateNSView(_ view: VideoView, context: Context) { update(view) }
    static func dismantleNSView(_ view: VideoView, coordinator: ()) { view.track = nil }
}
#else
extension TaoCallPicture: UIViewRepresentable {
    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        update(view)
        return view
    }

    func updateUIView(_ view: VideoView, context: Context) { update(view) }
    static func dismantleUIView(_ view: VideoView, coordinator: ()) { view.track = nil }
}
#endif

/// The peer's picture (or its avatar) over everything, the own preview in a corner: dragged to any
/// other one, and a tap on it swaps the two. While the other side rings, the own picture is the big one.
struct TaoCallVideoStage<Avatar: View>: View {
    let engine: TaoCallEngine
    let session: TaoCallSession
    /// What the bars of controls cover while they show: the preview stays clear of them.
    var insets = EdgeInsets()
    /// The same without the bars: a notch, the home indicator.
    var hiddenInsets = EdgeInsets()
    var isDrawing = true
    @Binding var showsControls: Bool
    @ViewBuilder let avatar: () -> Avatar

    @State private var isSwapped = false
    /// A double tap turns the rule for the peer's picture over: bars instead of filling, or back.
    @State private var isFitFlipped = false
    @State private var corner = TaoCallPictureLayout.Corner.topTrailing
    @GestureState private var drag = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsOwn: Bool { engine.ownPicture != nil && session.camera == .on && !session.isCameraPaused }
    /// Nobody to look at yet: the person sees themselves.
    private var ownIsAlone: Bool { session.phase == .calling }
    private var ownIsBig: Bool { showsOwn && (ownIsAlone || isSwapped) }

    var body: some View {
        GeometryReader { geometry in
            let place = geometry.size
            ZStack {
                Color.black
                big(in: place)
                if session.isPeerPicturePaused, !ownIsBig { pausedCover }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { isFitFlipped.toggle() }
            .onTapGesture { showsControls.toggle() }
            .overlay {
                if showsOwn, !ownIsAlone { preview(in: place) }
            }
        }
        .onChange(of: showsOwn) { _, shown in if !shown { isSwapped = false } }
        .onChange(of: session.id) {
            isSwapped = false
            isFitFlipped = false
        }
        .onAppear { engine.callScreenChanged(isShown: true) }
        .onDisappear { engine.callScreenChanged(isShown: false) }
    }

    @ViewBuilder
    private func big(in place: CGSize) -> some View {
        if ownIsBig {
            own(fills: true)
        } else {
            peer(in: place, isBig: true)
        }
    }

    @ViewBuilder
    private func own(fills: Bool) -> some View {
        if let track = engine.ownPicture {
            TaoCallPicture(track: track, fills: fills, isMirrored: session.isFrontCamera, isDrawing: isDrawing)
                .accessibilityElement()
                .accessibilityLabel(Text(TaoCallVideoStrings.camera))
        }
    }

    @ViewBuilder
    private func peer(in place: CGSize, isBig: Bool) -> some View {
        if let track = engine.peerPicture, session.peerCamera == .on {
            let fills = TaoCallPictureLayout.fills(engine.peerPictureSize, in: place)
            TaoCallPicture(track: track, fills: isBig ? fills != isFitFlipped : true, isDrawing: isDrawing)
                .accessibilityElement()
                .accessibilityLabel(Text(session.peerName))
                .accessibilityAddTraits(.isImage)
        } else if isBig {
            VStack(spacing: 14) {
                avatar()
                if session.peerCamera == .off, !session.isPeerAway {
                    Text(TaoCallVideoStrings.peerCameraOff(session.peerName))
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
        } else {
            avatar().scaleEffect(0.5)
        }
    }

    private var pausedCover: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .overlay {
                Text(TaoCallVideoStrings.paused)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(24)
            }
    }

    private func preview(in place: CGSize) -> some View {
        let size = TaoCallPictureLayout.preview
        let clear = showsControls ? insets : hiddenInsets
        let center = TaoCallPictureLayout.center(of: corner, size: size, in: place, insets: clear)
        return ZStack {
            Color(white: 0.12)
            if isSwapped { peer(in: size, isBig: false) } else { own(fills: true) }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        .position(x: center.x + drag.width, y: center.y + drag.height)
        .gesture(
            DragGesture(minimumDistance: 6)
                .updating($drag) { value, state, _ in state = value.translation }
                .onEnded { value in
                    let end = CGPoint(x: center.x + value.predictedEndTranslation.width,
                                      y: center.y + value.predictedEndTranslation.height)
                    corner = TaoCallPictureLayout.nearestCorner(to: end, size: size, in: place, insets: clear)
                }
        )
        .simultaneousGesture(TapGesture().onEnded { isSwapped.toggle() })
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: corner)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: showsControls)
    }
}

/// The line over the pictures: what just happened, or nothing.
struct TaoCallVideoNoticeLine: View {
    let session: TaoCallSession

    var body: some View {
        if let notice = session.videoNotice {
            Text(notice.text(peerName: session.peerName))
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .transition(.opacity)
        }
    }
}

extension View {
    /// Hides the controls `TaoCallPictureLayout.controlsTime` after they came, while pictures are
    /// moving; never with a screen reader on.
    func taoCallControlsFade(session: TaoCallSession?, isShown: Binding<Bool>, isHeld: Bool = false) -> some View {
        modifier(TaoCallControlsFade(session: session, isShown: isShown, isHeld: isHeld))
    }

    /// The alert about the camera permission. `isActive`: this surface is the one in front.
    func taoCallCameraAlert(engine: TaoCallEngine, isActive: Bool, openSettings: @escaping () -> Void) -> some View {
        modifier(TaoCallCameraAlertModifier(engine: engine, isActive: isActive, openSettings: openSettings))
    }
}

private struct TaoCallControlsFade: ViewModifier {
    let session: TaoCallSession?
    @Binding var isShown: Bool
    let isHeld: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn

    private var mayHide: Bool {
        guard let session else { return false }
        return session.phase == .talking && !session.isPeerAway && session.hasPicture && !isVoiceOverOn && !isHeld
    }

    func body(content: Content) -> some View {
        content
            .task(id: [isShown, mayHide]) {
                guard mayHide else {
                    isShown = true
                    return
                }
                guard isShown else { return }
                try? await Task.sleep(for: TaoCallPictureLayout.controlsTime)
                guard !Task.isCancelled else { return }
                isShown = false
            }
    }
}

private struct TaoCallCameraAlertModifier: ViewModifier {
    let engine: TaoCallEngine
    let isActive: Bool
    let openSettings: () -> Void

    private var isPresented: Binding<Bool> {
        Binding(get: { isActive && engine.cameraAccessAlert != nil },
                set: { if !$0, isActive { engine.cameraAccessAlert = nil } })
    }

    func body(content: Content) -> some View {
        content.alert(TaoCallVideoStrings.deniedTitle, isPresented: isPresented, presenting: engine.cameraAccessAlert) { alert in
            if case .placing(let accountID) = alert {
                Button(TaoCallVideoStrings.voiceCall) { Task { await engine.call(accountID: accountID) } }
            }
            Button(String(localized: "Open Settings", comment: "Alert button: opens the camera privacy settings"), action: openSettings)
            Button(String(localized: "Cancel", comment: "Alert button"), role: .cancel) {}
        } message: { _ in
            Text(TaoCallVideoStrings.denied)
        }
    }
}
