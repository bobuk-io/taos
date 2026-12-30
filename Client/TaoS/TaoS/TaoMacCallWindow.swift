//
//  TaoMacCallWindow.swift
//  TaoS
//
//  A video call on the Mac (docs/client-ui.md §4.19.2): while there are pictures the call card gives
//  way to a window of its own, 16:9 and never smaller than 480 × 270. Closing it hangs up. The camera
//  and the room are the engine's (`TaoCallVideo.swift`).
//

import AppKit
import SwiftUI

/// The Mac's camera and whether the call window stays on top: kept on this Mac, except by a hermetic
/// launch, which neither reads nor writes them.
@MainActor
enum TaoMacCallSettings {
    private static let cameraKey = "TaoCallCameraDeviceID"
    private static let onTopKey = "TaoCallWindowOnTop"

    static func camera(isHermetic: Bool) -> String {
        isHermetic ? "" : UserDefaults.standard.string(forKey: cameraKey) ?? ""
    }

    static func setCamera(_ deviceID: String, isHermetic: Bool) {
        if !isHermetic { UserDefaults.standard.set(deviceID, forKey: cameraKey) }
    }

    static func isOnTop(isHermetic: Bool) -> Bool {
        !isHermetic && UserDefaults.standard.bool(forKey: onTopKey)
    }

    static func setOnTop(_ isOnTop: Bool, isHermetic: Bool) {
        if !isHermetic { UserDefaults.standard.set(isOnTop, forKey: onTopKey) }
    }
}

/// Opens the window with the first picture and closes it with the last one or with the call. It belongs
/// to the account that has the call, whichever the main window shows.
@MainActor
@Observable
final class TaoMacCallWindow: NSObject, NSWindowDelegate {
    static let shared = TaoMacCallWindow()
    static let minimumSize = CGSize(width: 480, height: 270)

    @ObservationIgnored private weak var accounts: TaoAccountsHost?
    /// The account of the open window's call.
    @ObservationIgnored private(set) weak var model: TaoClientModel?
    @ObservationIgnored private(set) var window: NSWindow?
    private(set) var isOnTop = false

    private var isHermetic: Bool { accounts?.places.isHermetic ?? true }

    func attach(accounts: TaoAccountsHost) {
        guard self.accounts !== accounts else { return }
        self.accounts = accounts
        isOnTop = TaoMacCallSettings.isOnTop(isHermetic: isHermetic)
        follow()
    }

    func setOnTop(_ isOnTop: Bool) {
        self.isOnTop = isOnTop
        window?.level = isOnTop ? .floating : .normal
        TaoMacCallSettings.setOnTop(isOnTop, isHermetic: isHermetic)
    }

    private func follow() {
        let call = withObservationTracking {
            accounts?.modelOnCall.flatMap { model in
                model.calls.session.flatMap { $0.showsVideo ? (model: model, name: $0.peerName) : nil }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.follow() }
        }
        guard let call else { return close() }
        // Another account's call: another window.
        if model !== call.model { close() }
        open(call.model, peerName: call.name)
    }

    private func open(_ model: TaoClientModel, peerName: String) {
        guard window == nil else { return }
        self.model = model
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        let host = NSHostingView(rootView: TaoMacCallVideoView(model: model, window: self).environment(\.taoScope, model.scope).taoAppearanceRoot())
        // The window's size is the person's: a hosting view that is the content view itself sets the
        // window's minimum, so it stands inside a plain one.
        host.sizingOptions = []
        let surface = NSView(frame: CGRect(x: 0, y: 0, width: 960, height: 540))
        host.frame = surface.bounds
        host.autoresizingMask = [.width, .height]
        surface.addSubview(host)
        window.contentView = surface
        window.isReleasedWhenClosed = false
        window.title = String(localized: "Call with \(peerName)", comment: "Accessibility label of the call card")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.contentAspectRatio = CGSize(width: 16, height: 9)
        window.contentMinSize = Self.minimumSize
        window.level = isOnTop ? .floating : .normal
        window.delegate = self
        window.center()
        if !model.isHermeticLaunch { window.setFrameAutosaveName("TaoCallWindow") }
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    private func close() {
        guard let window else { return }
        self.window = nil
        model = nil
        window.delegate = nil
        // The view goes with the window, and with it the last renderer of the pictures.
        window.contentView = nil
        window.close()
    }

    /// The red button ends the call: a call without its window would go on unseen with the camera on.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        model?.calls.hangUp()
        return model?.calls.session?.showsVideo != true
    }

    func windowWillClose(_ notification: Notification) {
        window?.delegate = nil
        window = nil
        model = nil
    }
}

struct TaoMacCallVideoView: View {
    let model: TaoClientModel
    let window: TaoMacCallWindow

    @State private var showsControls = true
    @State private var isOverControls = false
    @State private var bottomHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let session = model.calls.session {
                content(session)
            } else {
                Color.black
            }
        }
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }

    private func content(_ session: TaoCallSession) -> some View {
        TaoCallVideoStage(engine: model.calls, session: session,
                          insets: EdgeInsets(top: 28, leading: 0, bottom: bottomHeight, trailing: 0),
                          showsControls: $showsControls) {
            avatar(session)
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if showsControls { header(session) }
                TaoCallVideoNoticeLine(session: session)
            }
            .padding(.top, 10)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let notice = session.microphoneNotice {
                    TaoCallMicrophoneNotice(text: notice, isOwn: session.isMicrophoneUnavailable)
                        .padding(8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if showsControls {
                    controls(session)
                        .onHover { isOverControls = $0 }
                        .onDisappear { isOverControls = false }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomHeight = $0 + 12 }
                }
            }
            .padding(.bottom, 12)
        }
        .onContinuousHover { phase in
            if case .active = phase, !showsControls { showsControls = true }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showsControls)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: session.videoNotice)
        .taoCallControlsFade(session: session, isShown: $showsControls, isHeld: isOverControls)
        .taoCallCameraAlert(engine: model.calls, isActive: true, openSettings: { TaoMacCameraSettings.open() })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(String(localized: "Call with \(session.peerName)",
                                        comment: "Accessibility label of the call card")))
    }

    private func header(_ session: TaoCallSession) -> some View {
        HStack(spacing: 6) {
            Text(session.peerName).fontWeight(.semibold)
            if session.phase == .talking, !session.isPeerAway, let since = session.talkingSince {
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(verbatim: TaoCallRecord.durationText(milliseconds: Int(context.date.timeIntervalSince(since) * 1000)))
                        .monospacedDigit()
                }
                .foregroundStyle(.secondary)
            } else {
                Text(session.statusText).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private func controls(_ session: TaoCallSession) -> some View {
        HStack(spacing: 10) {
            if model.calls.offersCamera { TaoMacCallCameraButton(engine: model.calls, session: session) }
            TaoCallRoundButton(
                symbol: session.isMuted ? "mic.slash.fill" : "mic.fill", tint: session.isMuted ? .orange : .secondary,
                label: session.isMuted
                    ? String(localized: "Unmute", comment: "Call button: turn the microphone back on")
                    : String(localized: "Mute", comment: "Call button: turn the microphone off")
            ) { model.calls.setMuted(!session.isMuted) }
            TaoCallDevicesMenu(model: model)
            TaoCallRoundButton(symbol: window.isOnTop ? "pin.fill" : "pin", tint: window.isOnTop ? .accentColor : .secondary,
                               label: TaoCallVideoStrings.keepOnTop) { window.setOnTop(!window.isOnTop) }
                .accessibilityAddTraits(window.isOnTop ? .isSelected : [])
            TaoCallRoundButton(symbol: "phone.down.fill", tint: .red,
                               label: String(localized: "Hang Up", comment: "Call button: end the call")) { model.calls.hangUp() }
        }
        .padding(8)
        .background(.regularMaterial, in: Capsule())
    }

    @ViewBuilder
    private func avatar(_ session: TaoCallSession) -> some View {
        if let contact = model.contacts.first(where: { $0.accountID == session.peerAccountID }) {
            TaoContactAvatar(contact: contact, size: 96, accessibilityHidden: true)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 88))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

/// Turns the own camera on and off, on the card and in the window.
struct TaoMacCallCameraButton: View {
    let engine: TaoCallEngine
    let session: TaoCallSession

    private var isOn: Bool { session.camera != .off }

    var body: some View {
        TaoCallRoundButton(symbol: isOn ? "video.fill" : "video.slash.fill", tint: .secondary,
                           label: isOn ? TaoCallVideoStrings.cameraOff : TaoCallVideoStrings.cameraOn) {
            Task { await engine.setCameraOn(!isOn) }
        }
        .opacity(session.camera == .starting ? 0.6 : 1)
    }
}

/// System Settings › Privacy & Security › Camera.
enum TaoMacCameraSettings {
    static func open() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }
}
