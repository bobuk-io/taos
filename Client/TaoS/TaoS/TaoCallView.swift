//
//  TaoCallView.swift
//  TaoS
//
//  The Mac's surface for a call (docs/protocol.md "Calls"): the call card over the main window,
//  the phone button of the chat header, and the ringer — a ringtone, the bouncing dock icon and a
//  notification while the app is in the background. A video call with pictures has a window of its own
//  (TaoMacCallWindow.swift). The call itself is `TaoCallEngine`.
//

import AppKit
import AVFoundation
import SwiftUI
import UserNotifications

/// The card of the account that has the call, else of the one shown: another account on the screen
/// changes nothing about a call (docs/client.md "Several accounts").
struct TaoAccountCallCard: View {
    let host: TaoAccountsHost

    var body: some View {
        let model = host.callModel
        TaoCallCard(model: model)
            .id(model.scope.slot)
            .environment(\.taoScope, model.scope)
            .animation(.snappy, value: model.calls.session?.phase)
    }
}

/// The card at the top of the main window while a call rings, connects, talks or has just ended.
struct TaoCallCard: View {
    let model: TaoClientModel
    /// The tiles of a call with an agent open photos and files here, over the card.
    @StateObject private var quickLook = TaoQuickLookController()

    var body: some View {
        Group {
            // While there are pictures the call has its own window.
            if let session = model.calls.session, !session.showsVideo {
                card(session)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // The person may have turned the microphone on in System Settings meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.calls.retryMicrophone() }
        }
        .alert(
            String(localized: "Microphone access is off", comment: "Alert title: a call cannot start without the microphone"),
            isPresented: Bindable(model.calls).isMicrophoneAccessAlertPresented
        ) {
            Button(String(localized: "Open Settings", comment: "Alert button: opens the microphone privacy settings")) {
                TaoMacMicrophoneSettings.open()
            }
            Button(String(localized: "Cancel", comment: "Alert button"), role: .cancel) {}
        } message: {
            Text(String(localized: "TaoS needs the microphone for calls. Allow it in System Settings › Privacy & Security › Microphone, then call again.",
                        comment: "Alert message: how to allow the microphone on a Mac"))
        }
        .taoQuickLookHost(model: model, controller: quickLook)
        // Its own view: two alerts on one view keep only the last.
        .background {
            Color.clear.taoCallCameraAlert(engine: model.calls, isActive: model.calls.session?.showsVideo != true,
                                           openSettings: { TaoMacCameraSettings.open() })
        }
    }

    private func card(_ session: TaoCallSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                avatar(session)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.peerName)
                        .font(.headline)
                        .lineLimit(1)
                    status(session)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(minWidth: 140, alignment: .leading)
                Spacer(minLength: 8)
                buttons(session)
            }
            if let notice = session.microphoneNotice {
                TaoCallMicrophoneNotice(text: notice, isOwn: session.isMicrophoneUnavailable)
            }
            if let notice = session.videoNotice {
                Text(notice.text(peerName: session.peerName))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A call with an agent grows downwards: its captions and what it showed (§6.4).
            if session.showsAgentLayout {
                TaoCallAgentPanel(model: model, session: session)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(TaoUIColor.glassEdge, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(String(localized: "Call with \(session.peerName)",
                                        comment: "Accessibility label of the call card")))
    }

    @ViewBuilder
    private func avatar(_ session: TaoCallSession) -> some View {
        if let contact = model.contacts.first(where: { $0.accountID == session.peerAccountID }) {
            TaoContactAvatar(contact: contact, size: 40, accessibilityHidden: true)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func status(_ session: TaoCallSession) -> some View {
        if session.phase == .talking, let since = session.talkingSince {
            HStack(spacing: 0) {
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(verbatim: "\(session.statusText) · "
                         + TaoCallRecord.durationText(milliseconds: Int(context.date.timeIntervalSince(since) * 1000)))
                        .monospacedDigit()
                }
                if let agent = session.agent {
                    agentState(agent)
                }
            }
        } else if let error = model.calls.lastError, session.phase == .ended {
            Text(verbatim: "\(session.statusText) — \(error)")
        } else {
            Text(session.statusText)
        }
    }

    /// "· Listening": while the agent thinks or speaks, a borderless button that cuts it off.
    @ViewBuilder
    private func agentState(_ agent: TaoCallAgent) -> some View {
        Text(verbatim: " · ")
        if agent.canInterrupt {
            Button(agent.stateText) { model.calls.interrupt() }
                .buttonStyle(.borderless)
                .help(TaoCallAgentStrings.interrupt)
                .accessibilityHint(Text(TaoCallAgentStrings.interrupt))
                .accessibilityAction(named: Text(TaoCallAgentStrings.interrupt)) { model.calls.interrupt() }
        } else {
            Text(agent.stateText)
        }
    }

    @ViewBuilder
    private func buttons(_ session: TaoCallSession) -> some View {
        switch session.phase {
        case .ringing:
            TaoCallRoundButton(
                symbol: "phone.down.fill", tint: .red,
                label: String(localized: "Decline", comment: "Call button: refuse an incoming call")
            ) { model.calls.decline() }
            TaoCallRoundButton(
                symbol: "phone.fill", tint: .green,
                label: String(localized: "Answer", comment: "Call button: take an incoming call")
            ) { Task { await model.calls.answer() } }
            .keyboardShortcut(.defaultAction)
            if session.isVideoInvite {
                TaoCallRoundButton(symbol: "video.fill", tint: .green, label: TaoCallVideoStrings.answerWithVideo) {
                    Task { await model.calls.answer(withCamera: true) }
                }
            }
        case .calling, .connecting, .talking:
            TaoCallDevicesMenu(model: model)
            if model.calls.offersCamera { TaoMacCallCameraButton(engine: model.calls, session: session) }
            TaoCallRoundButton(
                symbol: session.isMuted ? "mic.slash.fill" : "mic.fill",
                tint: session.isMuted ? .orange : .secondary,
                label: session.isMuted
                    ? String(localized: "Unmute", comment: "Call button: turn the microphone back on")
                    : String(localized: "Mute", comment: "Call button: turn the microphone off")
            ) { model.calls.setMuted(!session.isMuted) }
            TaoCallRoundButton(
                symbol: "phone.down.fill", tint: .red,
                label: String(localized: "Hang Up", comment: "Call button: end the call")
            ) { model.calls.hangUp() }
        case .ended:
            Button {
                model.calls.dismissEnded()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Close", comment: "Call card button that closes the ended call"))
        }
    }
}

/// docs/client-ui.md §4.19.1: why somebody cannot be heard. This side's own missing access comes with
/// the way to fix it.
struct TaoCallMicrophoneNotice: View {
    let text: String
    let isOwn: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "mic.slash.fill")
                .foregroundStyle(TaoUIColor.warning)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if isOwn {
                Spacer(minLength: 4)
                Button(String(localized: "Open Settings", comment: "Call notice button: opens the microphone privacy settings")) {
                    TaoMacMicrophoneSettings.open()
                }
                .controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct TaoCallRoundButton: View {
    let symbol: String
    let tint: Color
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint == .secondary ? Color.primary : Color.white)
                .frame(width: 34, height: 34)
                .background(tint == .secondary ? Color.secondary.opacity(0.18) : tint, in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(Text(label))
    }
}

/// The microphone and the speaker of the call (and of voice messages: they are Settings › Audio's
/// two choices), switched while talking.
struct TaoCallDevicesMenu: View {
    @Bindable var model: TaoClientModel
    @State private var cameras: [(id: String, name: String)] = []
    @State private var camera = ""

    var body: some View {
        Menu {
            Picker(String(localized: "Microphone", comment: "Call devices menu section"),
                   selection: selection(\.selectedAudioInputDeviceID)) {
                Text(String(localized: "System Default", comment: "Audio device choice: follow the system")).tag("")
                ForEach(model.audioInputDevices) { device in
                    Text(device.name).tag(device.id)
                }
            }
            .pickerStyle(.inline)
            Picker(String(localized: "Speaker", comment: "Call devices menu section"),
                   selection: selection(\.selectedAudioOutputDeviceID)) {
                Text(String(localized: "System Default", comment: "Audio device choice: follow the system")).tag("")
                ForEach(model.audioOutputDevices) { device in
                    Text(device.name).tag(device.id)
                }
            }
            .pickerStyle(.inline)
            if model.calls.serverSupportsVideo {
                Picker(TaoCallVideoStrings.camera, selection: $camera) {
                    Text(String(localized: "System Default", comment: "Audio device choice: follow the system")).tag("")
                    ForEach(cameras, id: \.id) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.inline)
            }
        } label: {
            Image(systemName: "speaker.wave.2")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(Color.secondary.opacity(0.18), in: Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Microphone and speaker", comment: "Tooltip of the call devices menu"))
        .accessibilityLabel(Text(String(localized: "Microphone and speaker", comment: "Tooltip of the call devices menu")))
        // A headset plugged in for the call is in the list.
        .onAppear {
            model.refreshAudioDevices()
            // A demo names no device of this Mac.
            if !model.isHermeticLaunch { cameras = TaoCallCameras.all.map { ($0.uniqueID, $0.localizedName) } }
            // A camera that is not connected now leaves the choice to the system.
            let chosen = TaoMacCallSettings.camera(isHermetic: model.isHermeticLaunch)
            camera = cameras.contains { $0.id == chosen } ? chosen : ""
        }
        .onChange(of: camera) { old, new in
            guard old != new, new != TaoMacCallSettings.camera(isHermetic: model.isHermeticLaunch) else { return }
            TaoMacCallSettings.setCamera(new, isHermetic: model.isHermeticLaunch)
            // The Mac's choice, for the calls of every account.
            for model in TaoAccountsHost.current?.models ?? [model] { model.calls.useCamera(deviceID: new) }
        }
    }

    /// The choice is saved like Settings › Audio saves it.
    private func selection(_ keyPath: ReferenceWritableKeyPath<TaoClientModel, String>) -> Binding<String> {
        Binding(
            get: { model[keyPath: keyPath] },
            set: { value in
                model[keyPath: keyPath] = value
                model.persistSettings()
            }
        )
    }
}

/// System Settings › Privacy & Security › Microphone.
enum TaoMacMicrophoneSettings {
    static func open() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The phone button of the chat header, and the camera button beside it.
struct TaoCallButton: View {
    let model: TaoClientModel
    let contact: TaoContact
    var isVideo = false

    var body: some View {
        Button {
            model.startCall(to: contact, video: isVideo)
        } label: {
            if isVideo {
                Label(TaoCallVideoStrings.videoCall, systemImage: "video")
            } else {
                Label(String(localized: "Call", comment: "Chat header button that starts a voice call"),
                      systemImage: "phone")
            }
        }
        .disabled(!model.calls.isFreeToCall)
        .help(isVideo ? TaoCallVideoStrings.videoCall : TaoCallVideoStrings.voiceCall)
    }
}

/// Rings for an incoming call: a ringtone, the dock icon, and a notification when the app is not in
/// front. Nothing for calls this Mac places.
@MainActor
final class TaoMacCallRinger: TaoCallPlatform {
    static let shared = TaoMacCallRinger()

    private var ringTask: Task<Void, Never>?
    private var attentionRequest: Int?
    private static let ringInterval: Duration = .milliseconds(2600)
    private static let notificationPrefix = "taos-call-"

    func callDidStartOutgoing(_ session: TaoCallSession) {}

    func callDidReceiveIncoming(_ session: TaoCallSession) {
        stopRinging()
        ringTask = Task {
            while !Task.isCancelled {
                NSSound(named: NSSound.Name("Submarine"))?.play()
                try? await Task.sleep(for: Self.ringInterval)
            }
        }
        attentionRequest = NSApp.requestUserAttention(.criticalRequest)
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = session.peerName
        content.body = session.isVideoInvite
            ? String(localized: "Incoming video call", comment: "incoming_video_call")
            : String(localized: "Incoming call", comment: "Notification body of an incoming call")
        content.userInfo = ["sender_account_id": session.peerAccountID, "call_id": session.id]
        let request = UNNotificationRequest(identifier: Self.notificationPrefix + session.id,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func callDidConnect(_ session: TaoCallSession) {
        stopRinging(clearing: session.id)
    }

    func callDidEnd(_ session: TaoCallSession) {
        stopRinging(clearing: session.id)
    }

    func callWillJoinRoom() {}

    /// A Mac shows the prompt whenever it is asked.
    var canAskForMicrophone: Bool { true }

    private func stopRinging(clearing callID: String? = nil) {
        ringTask?.cancel()
        ringTask = nil
        if let attentionRequest {
            NSApp.cancelUserAttentionRequest(attentionRequest)
            self.attentionRequest = nil
        }
        if let callID {
            let identifier = Self.notificationPrefix + callID
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        }
    }
}
