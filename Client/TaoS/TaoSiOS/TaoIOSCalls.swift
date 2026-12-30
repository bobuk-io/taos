//
//  TaoIOSCalls.swift
//  TaoSiOS
//
//  The iPhone's surface for a call (docs/protocol.md "Calls"): CallKit for the system's call
//  UI and the audio session, PushKit so a call rings a locked or closed phone, the in-app call
//  screen and the phone button of the chat header. The call itself is `TaoCallEngine`.
//
//  The Simulator has no CallKit: there the call screen answers and declines too, and LiveKit runs the
//  audio session on its own. The pictures of a video call are in TaoIOSCallVideo.swift.
//

import AVFoundation
import CallKit
import LiveKit
import PushKit
import SwiftUI
import UIKit

@MainActor
final class TaoIOSCallCenter: NSObject, TaoCallPlatform {
    static let shared = TaoIOSCallCenter()

    #if targetEnvironment(simulator)
    static let usesCallKit = false
    #else
    static let usesCallKit = true
    #endif

    /// docs/client.md "Several accounts": one call on the device; its account's model, else the shown one.
    private var model: TaoIOSModel? { TaoAccountsHost.current?.callModel }
    private var engine: TaoCallEngine? { model?.calls }

    private var provider: CXProvider?
    private let callController = CXCallController()
    private var pushRegistry: PKPushRegistry?
    private var pendingVoipToken: String?
    /// Incoming calls already shown to CallKit: a PushKit wake-up and the next poll name the same call.
    private var reportedCalls: Set<UUID> = []
    /// Calls CallKit itself ended (the red button, the lock screen): they are not reported back.
    private var endedByCallKit: Set<UUID> = []
    /// CallKit owns the audio session; LiveKit's engine may run only while it is active.
    private var isAudioSessionActive = false
    /// The calls CallKit knows as video calls.
    private var reportedVideo: Set<UUID> = []
    let audio = TaoIOSCallAudioRoute()
    let picture = TaoIOSCallPictureInPicture()
    private lazy var cameraGuard = TaoIOSCallCameraGuard(picture: picture)

    /// Called once at launch by the app delegate, for a standard (never a hermetic) launch: CallKit
    /// and PushKit must be ready before a VoIP push can be delivered.
    func start() {
        guard Self.usesCallKit, provider == nil else { return }
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        // The Phone app's Recents is backed up and synced to the account's other Apple
        // devices; a TaoS call has no business there (docs/client.md "Calls", iPhone).
        configuration.includesCallsInRecents = false
        let provider = CXProvider(configuration: configuration)
        provider.setDelegate(self, queue: nil)
        self.provider = provider

        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        pushRegistry = registry
    }

    /// The model, once it has loaded its account. It gets the call engine's platform and the token.
    func attach(model: TaoIOSModel) {
        model.calls.platform = self
        cameraGuard.watch(model.calls)
        // The ringback plays in the call's audio session, which CallKit activates.
        model.calls.ringback.isAudioSessionReady = !Self.usesCallKit || isAudioSessionActive
        if let pendingVoipToken, model.account != nil { Task { await model.registerVoipToken(pendingVoipToken) } }
    }

    /// For the ringback of every account: the one that has the call may have ended it already.
    private func audioSessionIsReady(_ isReady: Bool) {
        for model in TaoAccountsHost.current?.models ?? [] { model.calls.ringback.isAudioSessionReady = isReady }
    }

    // MARK: In-app controls

    /// `withCamera`: only where the app draws the ringing itself. CallKit's one Answer has no camera.
    func answer(withCamera: Bool = false) {
        guard let session = engine?.session else { return }
        if Self.usesCallKit {
            request(CXAnswerCallAction(call: session.uuid))
        } else {
            Task { await engine?.answer(withCamera: withCamera) }
        }
    }

    func hangUp() {
        guard let session = engine?.session else { return }
        if Self.usesCallKit, session.phase != .ended {
            request(CXEndCallAction(call: session.uuid))
        } else {
            engine?.hangUp()
        }
    }

    func setMuted(_ muted: Bool) {
        guard let session = engine?.session else { return }
        if Self.usesCallKit {
            request(CXSetMutedCallAction(call: session.uuid, muted: muted))
        } else {
            engine?.setMuted(muted)
        }
    }

    /// Settings › TaoS, where the microphone switch is.
    static func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func request(_ action: CXCallAction) {
        callController.request(CXTransaction(action: action)) { error in
            if let error {
                Task { @MainActor in self.model?.status = String(localized: "Call action failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason") }
            }
        }
    }

    // MARK: TaoCallPlatform

    func callDidStartOutgoing(_ session: TaoCallSession) {
        guard Self.usesCallKit else { return }
        let action = CXStartCallAction(call: session.uuid, handle: CXHandle(type: .generic, value: session.peerAccountID))
        action.contactIdentifier = session.peerName
        action.isVideo = session.isVideoInvite
        if session.isVideoInvite { reportedVideo.insert(session.uuid) }
        request(action)
    }

    func callDidReceiveIncoming(_ session: TaoCallSession) {
        guard Self.usesCallKit, let provider else { return }
        guard !reportedCalls.contains(session.uuid) else {
            // The push rang before the sealed invite could be read; its word is the one that counts.
            reportVideo(session.isVideoInvite, of: session, to: provider)
            return
        }
        reportedCalls.insert(session.uuid)
        if session.isVideoInvite { reportedVideo.insert(session.uuid) }
        provider.reportNewIncomingCall(with: session.uuid, update: Self.update(for: session.peerName,
                                                                               accountID: session.peerAccountID,
                                                                               hasVideo: session.isVideoInvite)) { error in
            guard error != nil else { return }
            // CallKit refused it (Do Not Disturb, a blocked caller): this phone does not ring.
            Task { @MainActor in self.engine?.decline() }
        }
    }

    func callDidConnect(_ session: TaoCallSession) {
        guard Self.usesCallKit, session.isOutgoing, let provider else { return }
        provider.reportOutgoingCall(with: session.uuid, connectedAt: Date())
    }

    /// The first camera makes it a video call for CallKit too; a picture moves the sound to the
    /// speaker and keeps the screen awake.
    func callVideoDidChange(_ session: TaoCallSession) {
        audio.pictureChanged(session.hasPicture) {
            if Self.usesCallKit { configureAudioSession() }
        }
        UIApplication.shared.isIdleTimerDisabled = session.hasPicture
        // With the pictures on, a hand over the sensor must not turn the screen off.
        if session.hasPicture { UIDevice.current.isProximityMonitoringEnabled = false }
        if let provider, session.phase != .ended, session.media == TaoCalls.video {
            reportVideo(true, of: session, to: provider)
        }
    }

    private func reportVideo(_ hasVideo: Bool, of session: TaoCallSession, to provider: CXProvider) {
        guard reportedVideo.contains(session.uuid) != hasVideo else { return }
        if hasVideo { reportedVideo.insert(session.uuid) } else { reportedVideo.remove(session.uuid) }
        let update = CXCallUpdate()
        update.hasVideo = hasVideo
        provider.reportCall(with: session.uuid, updated: update)
    }

    func callDidEnd(_ session: TaoCallSession) {
        audio.callEnded()
        reportedVideo.remove(session.uuid)
        guard Self.usesCallKit, let provider else { return }
        if endedByCallKit.remove(session.uuid) != nil { return }
        provider.reportCall(with: session.uuid, endedAt: Date(), reason: Self.endedReason(session.outcome))
    }

    /// A phone answered on its lock screen cannot show the prompt; it asks once it is opened.
    var canAskForMicrophone: Bool { UIApplication.shared.applicationState == .active }

    func callWillJoinRoom() {
        guard Self.usesCallKit else { return }
        try? AudioManager.shared.setEngineAvailability(isAudioSessionActive ? .default : .none)
    }

    private static func update(for name: String, accountID: String, hasVideo: Bool) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: accountID)
        update.localizedCallerName = name
        update.hasVideo = hasVideo
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private static func endedReason(_ outcome: String?) -> CXCallEndedReason {
        switch outcome {
        case "answered_elsewhere": .answeredElsewhere
        case "missed": .unanswered
        case "failed": .failed
        default: .remoteEnded
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions
        if #available(iOS 26.0, *) {
            options = [.allowBluetoothHFP]
        } else {
            options = [.allowBluetooth]
        }
        try? session.setCategory(.playAndRecord, mode: audio.mode, options: options)
    }

    // MARK: PushKit

    fileprivate func received(voipToken: Data) {
        pendingVoipToken = voipToken.map { String(format: "%02x", $0) }.joined()
        uploadVoipTokenIfPossible()
    }

    private func uploadVoipTokenIfPossible() {
        guard let token = pendingVoipToken else { return }
        for model in TaoAccountsHost.current?.models ?? [] where model.account != nil { Task { await model.registerVoipToken(token) } }
    }

    /// iOS asks that every VoIP push become a CallKit call before `completion`, even one that has
    /// ended meanwhile: report it, then let the engine ring or end it.
    fileprivate func receivedVoipPush(_ payload: [AnyHashable: Any], completion: @escaping () -> Void) {
        guard let provider else {
            completion()
            return
        }
        let call = (payload["call"] as? [String: Any])
            .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { try? JSONDecoder().decode(TaoCallPayload.self, from: $0) }
        let uuid = call.flatMap { UUID(uuidString: $0.callID) } ?? UUID()
        // The name this iPhone knows the caller by — the contact's, else the notification
        // directory's (a cold launch has no contacts yet) — and the push's own only as a fallback.
        let callerID = call?.callerAccountID
        // The account it rings: the tag's, else the callee's.
        let called = TaoAccountsHost.current.flatMap { host in
            host.model(ofPush: payload) ?? call.flatMap { host.model(holding: $0.calleeAccountID) }
        }
        let name = TaoCallerName.forCallKit(
            contactName: callerID.flatMap { called?.callPeer(accountID: $0)?.name },
            directoryName: callerID.flatMap { called?.scope.notificationDirectory.load()?.entry(for: $0)?.name },
            pushName: payload["caller_display_name"] as? String
        )
        // docs/client.md "Blocking and reporting": PushKit wants every VoIP push reported to CallKit,
        // so a blocked caller's call is reported and ended at once, never handed to the engine.
        let blocked = callerID.map { isBlockedCaller($0, in: called) } ?? false
        // docs/client.md "Account spaces": so is a call to an account that left this iPhone.
        let isGone = TaoAccountsHost.isGone(payload)
        let alreadyReported = reportedCalls.contains(uuid)
        reportedCalls.insert(uuid)
        let hasVideo = call.map { ringsAsVideo($0, for: called) } ?? false
        if hasVideo { reportedVideo.insert(uuid) }
        provider.reportNewIncomingCall(with: uuid, update: Self.update(for: name, accountID: callerID ?? "", hasVideo: hasVideo)) { error in
            completion()
            Task { @MainActor in
                guard error == nil || alreadyReported, let call, !blocked, !isGone else {
                    provider.reportCall(with: uuid, endedAt: nil, reason: blocked ? .remoteEnded : .failed)
                    if blocked { self.model?.status = "Ignored a call from \(shortAccount(call?.callerAccountID ?? "")), who is blocked." }
                    return
                }
                await self.deliverPushed(call, uuid: uuid, to: called)
            }
        }
    }

    /// The sealed invite's word when this phone can read it already; on a cold launch the broker's, until
    /// the engine has opened the invite (`callDidReceiveIncoming`).
    private func ringsAsVideo(_ call: TaoCallPayload, for host: TaoIOSModel?) -> Bool {
        guard let host, let account = host.callAccount,
              let key = host.callPeer(accountID: call.callerAccountID)?.signingPublicKey,
              let invite = TaoCallInvitePayload.opened(from: call, account: account, signingPublicKey: key,
                                                          chains: host.scope.keyChains) else {
            return call.media == TaoCalls.video
        }
        return invite.media == TaoCalls.video
    }

    /// The model's block list once it has its account; before that (a cold launch) the copy the app
    /// keeps sealed on disk (`TaoBlockList`).
    private func isBlockedCaller(_ accountID: String, in model: TaoIOSModel?) -> Bool {
        if let model, let owner = model.account?.accountID {
            return model.isBlocked(accountID)
                || TaoBlockList.isBlocked(accountID, ownAccountID: owner, blocked: model.scope.loadBlockList(for: owner) ?? [])
        }
        guard let scope = model?.scope, let owner = scope.pushContext.load()?.accountID else { return false }
        return TaoBlockList.isBlocked(accountID, ownAccountID: owner, blocked: scope.loadBlockList(for: owner) ?? [])
    }

    /// Hands a pushed call to the engine once the model has its account (a cold launch is still
    /// reading it); ends the CallKit call when the engine does not take it. The push is one call, not
    /// the account's list: `applyPushed` never ends the call in progress for not naming it.
    private func deliverPushed(_ call: TaoCallPayload, uuid: UUID, to model: TaoIOSModel?) async {
        for _ in 0..<25 {
            if let engine = model?.calls, engine.host?.callAccount != nil {
                engine.applyPushed(call)
                if engine.session?.id == call.callID { return }
                break
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        let reason: CXCallEndedReason = call.isActive ? .answeredElsewhere : call.isEnded ? .remoteEnded : .failed
        provider?.reportCall(with: uuid, endedAt: nil, reason: reason)
    }
}

extension TaoIOSCallCenter: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            reportedCalls.removeAll()
            reportedVideo.removeAll()
            engine?.hangUp()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated {
            configureAudioSession()
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            if let name = action.contactIdentifier {
                let update = CXCallUpdate()
                update.localizedCallerName = name
                provider.reportCall(with: action.callUUID, updated: update)
            }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated {
            configureAudioSession()
            Task { await engine?.answer() }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            if engine?.session?.uuid == action.callUUID, engine?.session?.phase != .ended {
                endedByCallKit.insert(action.callUUID)
                engine?.hangUp()
            }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            engine?.setMuted(action.isMuted)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            isAudioSessionActive = true
            audio.sessionActivated()
            try? AudioManager.shared.setEngineAvailability(.default)
            audioSessionIsReady(true)
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            isAudioSessionActive = false
            try? AudioManager.shared.setEngineAvailability(.none)
            audioSessionIsReady(false)
        }
    }
}

extension TaoIOSCallCenter: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials,
                                  for type: PKPushType) {
        let token = pushCredentials.token
        MainActor.assumeIsolated { received(voipToken: token) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                                  for type: PKPushType, completion: @escaping () -> Void) {
        let dictionary = payload.dictionaryPayload
        MainActor.assumeIsolated { receivedVoipPush(dictionary, completion: completion) }
    }
}

// MARK: - The call screen

/// The call screen of the account that has the call, else of the one shown: another account on the
/// screen changes nothing about a call (docs/client.md "Several accounts").
struct TaoIOSAccountCallScreen: View {
    let host: TaoAccountsHost

    var body: some View {
        let model = host.callModel
        TaoIOSCallScreen(model: model)
            .id(model.scope.slot)
            .environment(\.taoScope, model.scope)
            .animation(.easeInOut(duration: 0.2), value: model.calls.session?.phase)
    }
}

/// Covers the app while a call is on. With CallKit a ringing call is the system's to show; the
/// screen comes up once it is answered, and for every call this iPhone places.
struct TaoIOSCallScreen: View {
    @Bindable var model: TaoIOSModel
    @Environment(\.scenePhase) private var scenePhase
    private var center: TaoIOSCallCenter { .shared }

    var body: some View {
        Group {
            if let session = model.calls.session,
               !(session.phase == .ringing && TaoIOSCallCenter.usesCallKit) {
                Group {
                    if session.showsVideo {
                        TaoIOSCallVideoScreen(model: model, session: session) {
                            status(session)
                        } microphoneNotice: {
                            if let notice = session.microphoneNotice {
                                microphoneNotice(notice, isOwn: session.isMicrophoneUnavailable)
                            }
                        }
                    } else if session.showsAgentLayout {
                        agentScreen(session)
                    } else {
                        screen(session)
                    }
                }
                .transition(.opacity)
            }
        }
        // Its own view: two alerts on one view keep only the last.
        .background {
            Color.clear.taoCallCameraAlert(engine: model.calls, isActive: true, openSettings: { TaoIOSCallCenter.openSettings() })
        }
        // Back from Settings, or opened after answering on the lock screen: try the microphone again.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await model.calls.retryMicrophone() }
        }
        .alert(
            String(localized: "Microphone access is off", comment: "Alert title: a call cannot start without the microphone"),
            isPresented: Bindable(model.calls).isMicrophoneAccessAlertPresented
        ) {
            Button(String(localized: "Open Settings", comment: "Alert button: opens the app's settings")) {
                TaoIOSCallCenter.openSettings()
            }
            Button(String(localized: "Cancel", comment: "Alert button"), role: .cancel) {}
        } message: {
            Text(String(localized: "TaoS needs the microphone for calls. Turn it on in Settings › TaoS › Microphone, then call again.",
                        comment: "Alert message: how to allow the microphone on an iPhone"))
        }
    }

    private func screen(_ session: TaoCallSession) -> some View {
        VStack(spacing: 18) {
            Spacer(minLength: 40)
            avatar(session)
            Text(session.peerName)
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            status(session)
                .font(.headline)
                .foregroundStyle(.secondary)
            if let notice = session.microphoneNotice {
                microphoneNotice(notice, isOwn: session.isMicrophoneUnavailable)
            }
            TaoCallVideoNoticeLine(session: session)
            if let error = model.calls.lastError, session.phase == .ended {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            controls(session)
                .padding(.bottom, 48)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaoUIColor.chatBackground.ignoresSafeArea())
        .accessibilityElement(children: .contain)
    }

    /// A call with an agent: a smaller avatar whose ring says
    /// what the agent does, its captions, and what it showed, over the same controls.
    private func agentScreen(_ session: TaoCallSession) -> some View {
        VStack(spacing: 12) {
            TaoIOSCallAgentAvatar(model: model, session: session)
                .padding(.top, 24)
            Text(session.peerName)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(1)
            agentStatus(session)
                .font(.headline)
                .foregroundStyle(.secondary)
            if let notice = session.microphoneNotice {
                microphoneNotice(notice, isOwn: session.isMicrophoneUnavailable)
            }
            if let error = model.calls.lastError, session.phase == .ended {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let agent = session.agent, agent.heard != nil || agent.saying != nil {
                Divider()
                agentCaptions(agent)
            }
            if session.artifacts.isEmpty {
                Spacer()
            } else {
                Divider()
                TaoIOSCallArtifactList(model: model, session: session)
            }
            controls(session)
                .padding(.top, 8)
                .padding(.bottom, 32)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaoUIColor.chatBackground.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        // The tiles open the viewer, Quick Look and the share sheet over the call screen.
        .taoIOSMediaHost(model: model, contactID: session.peerAccountID)
    }

    /// "0:42 · Listening".
    @ViewBuilder
    private func agentStatus(_ session: TaoCallSession) -> some View {
        if session.phase == .talking, let since = session.talkingSince, let agent = session.agent {
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(verbatim: TaoCallRecord.durationText(milliseconds: Int(context.date.timeIntervalSince(since) * 1000))
                     + " · " + agent.stateText)
                    .monospacedDigit()
            }
        } else {
            status(session)
        }
    }

    /// What the agent heard (one line, secondary) and what it says (two lines). Not announced on their
    /// own: VoiceOver reads them when it reaches them.
    private func agentCaptions(_ agent: TaoCallAgent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let heard = agent.heard {
                Text(TaoCallAgentStrings.heard(heard))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let saying = agent.saying {
                Text(saying)
                    .font(.body)
                    .lineLimit(2)
            }
            if agent.wasInterrupted {
                Text(TaoCallAgentStrings.interrupted)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// docs/client-ui.md §4.19.1: why somebody cannot be heard. This side's own missing access comes
    /// with the way to fix it.
    private func microphoneNotice(_ text: String, isOwn: Bool) -> some View {
        VStack(spacing: 10) {
            Label {
                Text(text)
                    .multilineTextAlignment(.center)
            } icon: {
                Image(systemName: "mic.slash.fill")
                    .foregroundStyle(TaoUIColor.warning)
            }
            .font(.callout)
            if isOwn {
                Button(String(localized: "Open Settings", comment: "Call notice button: opens the app's settings")) {
                    TaoIOSCallCenter.openSettings()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
    }

    private func avatar(_ session: TaoCallSession) -> some View {
        TaoIOSCallAvatar(model: model, session: session, size: 120)
    }

    @ViewBuilder
    private func status(_ session: TaoCallSession) -> some View {
        if session.phase == .talking, !session.isPeerAway, let since = session.talkingSince {
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(verbatim: TaoCallRecord.durationText(milliseconds: Int(context.date.timeIntervalSince(since) * 1000)))
                    .monospacedDigit()
            }
        } else {
            Text(session.statusText)
        }
    }

    @ViewBuilder
    private func controls(_ session: TaoCallSession) -> some View {
        switch session.phase {
        case .ringing:
            HStack(spacing: session.isVideoInvite ? 32 : 64) {
                roundButton(symbol: "phone.down.fill", fill: .red,
                            label: String(localized: "Decline", comment: "Call button: refuse an incoming call")) {
                    model.calls.decline()
                }
                roundButton(symbol: "phone.fill", fill: .green,
                            label: String(localized: "Answer", comment: "Call button: take an incoming call")) {
                    center.answer()
                }
                if session.isVideoInvite {
                    roundButton(symbol: "video.fill", fill: .green, label: TaoCallVideoStrings.answerWithVideo) {
                        center.answer(withCamera: true)
                    }
                }
            }
        case .calling, .connecting, .talking:
            HStack(spacing: model.calls.offersCamera ? 18 : 36) {
                if model.calls.offersCamera {
                    TaoIOSCallCameraButton(engine: model.calls, session: session, size: 64)
                }
                roundButton(symbol: session.isMuted ? "mic.slash.fill" : "mic.fill",
                            fill: session.isMuted ? .white : Color.secondary.opacity(0.25),
                            foreground: session.isMuted ? .black : .primary,
                            label: session.isMuted
                                ? String(localized: "Unmute", comment: "Call button: turn the microphone back on")
                                : String(localized: "Mute", comment: "Call button: turn the microphone off")) {
                    center.setMuted(!session.isMuted)
                }
                roundButton(symbol: center.audio.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.fill",
                            fill: center.audio.isSpeakerOn ? .white : Color.secondary.opacity(0.25),
                            foreground: center.audio.isSpeakerOn ? .black : .primary,
                            label: String(localized: "Speaker", comment: "Call button: play the call through the loudspeaker")) {
                    center.audio.setSpeaker(!center.audio.isSpeakerOn)
                }
                roundButton(symbol: "phone.down.fill", fill: .red,
                            label: String(localized: "Hang Up", comment: "Call button: end the call")) {
                    center.hangUp()
                }
            }
        case .ended:
            Button(String(localized: "Close", comment: "Call screen button that closes the ended call")) {
                model.calls.dismissEnded()
            }
            .buttonStyle(.bordered)
        }
    }

    private func roundButton(symbol: String, fill: Color, foreground: Color = .white, label: String,
                             action: @escaping () -> Void) -> some View {
        TaoIOSCallRoundButton(symbol: symbol, fill: fill, foreground: foreground,
                              size: model.calls.offersCamera ? 64 : 72, label: label, action: action)
    }
}

// MARK: - A call with an agent

/// The 72 pt avatar of an agent with its ring: still while it listens, a slow pulse while it thinks,
/// a quicker one while it speaks (none with Reduce Motion). A tap while it thinks or speaks cuts it off.
private struct TaoIOSCallAgentAvatar: View {
    let model: TaoIOSModel
    let session: TaoCallSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var state: TaoCallAgentState { session.agent?.state ?? .listening }
    private var canInterrupt: Bool { session.phase == .talking && (session.agent?.canInterrupt ?? false) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || state == .listening)) { context in
            avatar
                .padding(6)
                .overlay(
                    // The ring follows the avatar: a bot's is a rounded square (`TaoUIAvatarShape`).
                    ringShape
                        .stroke(TaoUIColor.accent, lineWidth: 2)
                        .padding(1)
                        .scaleEffect(ringScale(at: context.date))
                        .opacity(session.agent == nil ? 0 : 1)
                )
        }
        .contentShape(Circle())
        .onTapGesture {
            guard canInterrupt else { return }
            model.calls.interrupt()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(session.peerName))
        .accessibilityValue(Text(session.agent?.stateText ?? ""))
        .modifier(TaoIOSInterruptAction(isEnabled: canInterrupt) { model.calls.interrupt() })
    }

    @ViewBuilder
    private var avatar: some View {
        if let contact = model.contacts.first(where: { $0.accountID == session.peerAccountID }) {
            TaoIOSContactAvatar(contact: contact, size: 72, accessibilityHidden: true)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 66))
                .foregroundStyle(.secondary)
        }
    }

    private var ringShape: AnyShape {
        let isBot = model.contacts.first { $0.accountID == session.peerAccountID }?.isBot ?? false
        return (isBot ? TaoUIAvatarShape.squircle : .circle).shape(size: 84)
    }

    private func ringScale(at date: Date) -> CGFloat {
        guard !reduceMotion else { return 1 }
        let (period, depth): (Double, Double) = switch state {
        case .listening: (1, 0)
        case .thinking: (1.2, 0.06)
        case .speaking: (0.5, 0.1)
        }
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
        return 1 + CGFloat(depth * (0.5 - 0.5 * cos(phase * 2 * .pi)))
    }
}

/// "Interrupt" as an accessibility action, only while there is something to cut off.
private struct TaoIOSInterruptAction: ViewModifier {
    let isEnabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityAction(named: Text(TaoCallAgentStrings.interrupt), action)
        } else {
            content
        }
    }
}

/// What the agent showed, newest at the bottom, scrolled to it as one arrives.
private struct TaoIOSCallArtifactList: View {
    let model: TaoIOSModel
    let session: TaoCallSession

    private var tileCount: Int {
        session.artifacts.reduce(0) { $0 + $1.tiles.count + $1.hiddenTileCount }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(session.artifacts) { artifact in
                        ForEach(artifact.tiles) { tile in
                            TaoIOSCallTileView(model: model, artifact: artifact, tile: tile)
                                .id(tile.id)
                        }
                        if artifact.hiddenTileCount > 0 {
                            Text(TaoCallAgentStrings.more(artifact.hiddenTileCount))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .onAppear { scrollToNewest(proxy, animated: false) }
            .onChange(of: tileCount) { scrollToNewest(proxy, animated: true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(TaoCallAgentStrings.sharedDuringCall(count: tileCount)))
    }

    private func scrollToNewest(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = session.artifacts.last?.tiles.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(last, anchor: .bottom) }
        } else {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }
}

/// One tile (§6.2): a photo full width, a file or a link as a 56 pt row, the text as a card. The
/// Walkie-Talkie draws its tiles with it too (§4.19 "Tiles").
struct TaoIOSCallTileView: View {
    let model: TaoIOSModel
    let artifact: TaoCallArtifact
    let tile: TaoCallTile
    @Environment(\.taoIOSMedia) private var media
    @Environment(\.openURL) private var openURL
    @State private var remoteImage: TaoIOSImageAttachment?
    @State private var isCardPresented = false

    private var message: TaoIOSChatMessage? { model.callArtifactMessage(artifact) }

    var body: some View {
        Button(action: open) {
            face
        }
        .buttonStyle(.plain)
        .contextMenu { menu }
        .accessibilityLabel(Text(tile.label))
        .accessibilityValue(Text(tile.detail ?? ""))
        .sheet(isPresented: $isCardPresented) {
            if let message {
                TaoIOSCallCardSheet(model: model, message: message)
            }
        }
    }

    // MARK: Face

    @ViewBuilder
    private var face: some View {
        switch tile.kind {
        case .image(let index):
            if let image = image(at: index), let blob = image.blob {
                TaoLazyRemoteAttachment(model: model, reference: blob, filename: image.filename) { bytes in
                    picture(image.resolved(with: bytes).image)
                }
            } else {
                picture(image(at: index)?.image)
            }
        case .remoteImage(let url):
            picture(remoteImage?.image)
                .task(id: url) { remoteImage = await Self.download(url, settings: model.scope.settings) }
        case .file, .link:
            row
        case .card(let body, let isTruncated, let buttons):
            card(body: body, isTruncated: isTruncated, buttons: buttons)
        }
    }

    private func picture(_ image: UIImage?) -> some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 200)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .accessibilityIgnoresInvertColors()
                } else {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var row: some View {
        HStack(spacing: 12) {
            Image(systemName: tile.iconName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(TaoUIColor.accent)
                .frame(width: 40, height: 40)
                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(tile.label)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = tile.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    private func card(body: [String], isTruncated: Bool, buttons: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tile.label)
                .font(.body.weight(.semibold))
                .lineLimit(1)
            ForEach(Array(body.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.callout)
                    .lineLimit(1)
            }
            if isTruncated {
                Text(verbatim: "…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !buttons.isEmpty {
                cardButtons
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// The message's buttons, which answer as they do in the chat; a Mini App's is left to the chat.
    @ViewBuilder
    private var cardButtons: some View {
        if let message {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(message.parsedMessage.buttons.filter { !$0.opensMiniApp }) { button in
                        Button(button.title) {
                            _ = model.sendButtonReply(button, contactID: message.contactID, sourceMessageID: message.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(message.areButtonsDisabled)
                    }
                }
            }
        }
    }

    // MARK: What it does

    private func image(at index: Int) -> TaoIOSImageAttachment? {
        guard let images = message?.images, images.indices.contains(index) else { return nil }
        return images[index]
    }

    private func open() {
        switch tile.kind {
        case .image(let index):
            guard let message, let image = image(at: index) else { return }
            media.openViewer(TaoIOSMediaViewerTarget(
                contactID: message.contactID, messageID: message.id, attachment: image,
                albumIndex: index, sourceURL: nil, sourceID: nil
            ))
        case .remoteImage(let url):
            guard let remoteImage else { openURL(url); return }
            media.openViewer(TaoIOSMediaViewerTarget(
                contactID: artifact.contactID, messageID: artifact.messageID, pagesOverChat: false,
                attachment: remoteImage, sourceURL: url, sourceID: nil
            ))
        case .file(let index):
            guard let message else { return }
            let target = model.callTileAttachment(message, fileIndex: index)
            if let audio = target.audio {
                media.openQuickLook(audio, model: model, contactID: message.contactID)
            } else if let file = target.file {
                media.openQuickLook(file, model: model, contactID: message.contactID)
            }
        case .link(let url):
            // A call goes on in CallKit, its green pill bringing the call screen back; the walkie
            // is still up when the app is.
            openURL(url)
        case .card:
            isCardPresented = true
        }
    }

    @ViewBuilder
    private var menu: some View {
        switch tile.kind {
        case .image(let index):
            if let image = image(at: index) {
                Button {
                    media.saveToPhotos(image, model: model, contactID: artifact.contactID)
                } label: {
                    Label(String(localized: "Save Image", comment: "Call screen tile menu: save a photo to Photos"),
                          systemImage: "square.and.arrow.down")
                }
                Button {
                    copy(image)
                } label: {
                    Label(String(localized: "Copy", comment: "Message context menu item"), systemImage: "doc.on.doc")
                }
                Button {
                    media.shareImage(image, model: model, contactID: artifact.contactID)
                } label: {
                    Label(String(localized: "Share…", comment: "Call screen tile menu: share"), systemImage: "square.and.arrow.up")
                }
            }
        case .remoteImage(let url), .link(let url):
            Button {
                UIPasteboard.general.url = url
            } label: {
                Label(TaoCallAgentStrings.copyLink, systemImage: "link")
            }
            Button {
                media.shareLink(url)
            } label: {
                Label(String(localized: "Share…", comment: "Call screen tile menu: share"), systemImage: "square.and.arrow.up")
            }
        case .file(let index):
            Button {
                guard let message else { return }
                let target = model.callTileAttachment(message, fileIndex: index)
                if let audio = target.audio {
                    media.shareAudio(audio, model: model, contactID: message.contactID)
                } else if let file = target.file {
                    media.shareFile(file, model: model, contactID: message.contactID)
                }
            } label: {
                Label(String(localized: "Share…", comment: "Call screen tile menu: share"), systemImage: "square.and.arrow.up")
            }
        case .card:
            Button {
                if let message { UIPasteboard.general.string = message.parsedMessage.text }
            } label: {
                Label(String(localized: "Copy", comment: "Message context menu item"), systemImage: "doc.on.doc")
            }
        }
    }

    private func copy(_ image: TaoIOSImageAttachment) {
        Task { @MainActor in
            guard let resolved = try? await model.imageForInteraction(image), let picture = resolved.image else { return }
            UIPasteboard.general.image = picture
        }
    }

    /// An inline https image, fetched for its tile only with link previews on and only through the
    /// preview fetcher's guarded path (the address checked at every hop, no cookies, a byte cap);
    /// the viewer opens it once it is here. With previews off the tile stays a placeholder.
    private static func download(_ url: URL, settings: TaoAccountSettingsCenter) async -> TaoIOSImageAttachment? {
        guard settings.linkPreviews,
              let data = await TaoLinkPreviewFetcher.guardedImage(url.absoluteString),
              UIImage(data: data) != nil else { return nil }
        let name = url.lastPathComponent.nilIfEmpty ?? "image"
        return TaoIOSImageAttachment(filename: name, mimeType: "image", data: data)
    }
}

/// A card's whole text and its buttons, over the call screen.
private struct TaoIOSCallCardSheet: View {
    let model: TaoIOSModel
    let message: TaoIOSChatMessage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(Self.markdown(message.parsedMessage.text))
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    let buttons = (model.message(withID: message.id)?.parsedMessage.buttons ?? message.parsedMessage.buttons)
                        .filter { !$0.opensMiniApp }
                    if !buttons.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(buttons) { button in
                                Button(button.title) {
                                    if model.sendButtonReply(button, contactID: message.contactID, sourceMessageID: message.id) {
                                        dismiss()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.message(withID: message.id)?.areButtonsDisabled ?? message.areButtonsDisabled)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", comment: "Button that closes a sheet")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// The phone button of the chat header.
struct TaoIOSCallButton: View {
    let model: TaoIOSModel
    let contact: TaoIOSContact

    var body: some View {
        Group {
            if model.canVideoCall(contact) {
                Menu {
                    Button {
                        model.startCall(to: contact)
                    } label: {
                        Label(TaoCallVideoStrings.voiceCall, systemImage: "phone")
                    }
                    Button {
                        model.startCall(to: contact, video: true)
                    } label: {
                        Label(TaoCallVideoStrings.videoCall, systemImage: "video")
                    }
                } label: {
                    icon
                }
                .accessibilityLabel(Text(String(localized: "Call", comment: "Chat header button that starts a voice call")))
            } else {
                Button {
                    model.startCall(to: contact)
                } label: {
                    icon
                }
                .accessibilityLabel(Text(TaoCallVideoStrings.voiceCall))
            }
        }
        .taoGlassButtonStyle()
        .frame(minHeight: TaoUIMetrics.minHitTarget)
        .disabled(!model.calls.isFreeToCall)
    }

    private var icon: some View {
        Image(systemName: "phone.fill")
            .font(.subheadline.weight(.semibold))
            .frame(width: 36, height: 36)
    }
}
