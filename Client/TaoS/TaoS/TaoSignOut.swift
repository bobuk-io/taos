//
//  TaoSignOut.swift
//  TaoS, TaoSiOS
//
//  docs/client.md "Signing out" (docs/protocol.md "Signing out"): this device leaves the account.
//  The owner confirms, the list of devices says how hard the warning must be, the server forgets the
//  device, and only then the space is erased — its request key last, because a lost answer means that
//  the request is made again.
//

import SwiftUI

nonisolated enum TaoSignOut {
    static let capability = "device-sign-out"
    /// Set before the request goes: from then on `403 device_signed_out` is the answer to it.
    static let flagKey = "taos.signing-out"

    static func wasSent(_ defaults: TaoScopedDefaults) -> Bool { defaults.object(forKey: flagKey) as? Bool == true }

    struct Request: Encodable {
        /// The person was told that no other device has the account, and wants it all the same.
        var isLastDevice: Bool

        enum CodingKeys: String, CodingKey { case lastDevice = "last_device" }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if isLastDevice { try container.encode(true, forKey: .lastDevice) }
        }
    }

    struct Answer: Decodable {
        var signedOut: Bool
        enum CodingKeys: String, CodingKey { case signedOut = "signed_out" }
    }

    /// `sign_out_text`.
    static var consequences: String {
        String(localized: "Its keys and messages are erased from this device. To come back you need another device with this account. Without one the account is lost.", comment: "sign_out_text")
    }

    /// The server did not answer at all, so it cannot have refused.
    static func isUnreachable(_ error: any Error) -> Bool { error is URLError }
}

/// Where a sign-out stands; one per space, so another account's settings never show it.
@MainActor @Observable
final class TaoSignOutState {
    enum Step: Equatable {
        case idle
        case working
        /// `sign_out_text`; `isOnlyDevice` is the hard warning, the only one that sends `last_device`.
        case warning(isOnlyDevice: Bool)
        /// `sign_out_offline`: erase here and leave the device in the account's list.
        case offline
        case failed(String)
    }

    var step = Step.idle
}

extension TaoSharedSecurityModel {
    /// A broker without the route is shown no action (docs/client.md "Signing out").
    var supportsSignOut: Bool { serverCapabilities.contains(TaoSignOut.capability) && account != nil }

    func beginSignOut() async {
        let state = scope.signOut
        guard supportsSignOut, state.step == .idle, await ownerCheck.confirm(.signOut) else { return }
        state.step = .working
        // The route takes only the device's own request key: an unbound device claims its id first.
        await registerDeviceKeyIfNeeded()
        do {
            let list: TaoDevicesPayload = try await signedRequest(method: "GET", path: "/v1/devices", body: Data())
            state.step = .warning(isOnlyDevice: !list.devices.contains { $0.deviceID != deviceID && $0.wipe == nil })
        } catch {
            noteSignOutFailure(error)
        }
    }

    /// After the warning. `isOnlyDevice` is what the person was shown, not what is guessed here.
    func confirmSignOut(isOnlyDevice: Bool) async {
        let state = scope.signOut
        guard let owner = account?.accountID, let device = taoPathSegment(deviceID), state.step != .working else { return }
        state.step = .working
        scope.defaults.set(true, forKey: TaoSignOut.flagKey)
        do {
            let _: TaoSignOut.Answer = try await signedJSON(
                method: "POST", path: "/v1/devices/\(device)/sign-out", payload: TaoSignOut.Request(isLastDevice: isOnlyDevice)
            )
            guard account?.accountID == owner else { return }
            finishSignOut()
        } catch {
            guard account?.accountID == owner else { return }
            noteSignOutFailure(error)
        }
    }

    private func noteSignOutFailure(_ error: any Error) {
        let state = scope.signOut
        if TaoSignOut.isUnreachable(error) {
            // It may have arrived all the same: the flag stays, and `403 device_signed_out` ends it.
            state.step = .offline
            return
        }
        if case TaoClientError.deviceSignedOut = error, TaoSignOut.wasSent(scope.defaults) || scope.isHermetic {
            finishSignOut()
            return
        }
        scope.defaults.removeObject(forKey: TaoSignOut.flagKey)
        switch error {
        case TaoClientError.lastDevice: state.step = .warning(isOnlyDevice: true)
        // These have a screen of their own.
        case TaoClientError.accountFrozen, TaoClientError.deviceWiped, TaoClientError.accountDeleted, TaoClientError.keysLeftOut:
            state.step = .idle
        default: state.step = .failed(taoServerErrorText(error))
        }
    }

    /// `sign_out_offline`, confirmed: the server keeps the device until another one erases it.
    func signOutWithoutServer() {
        guard scope.signOut.step == .offline else { return }
        finishSignOut()
    }

    /// The server forgot this device, or the person did not wait for it: the space goes.
    func finishSignOut() {
        guard let owner = account?.accountID, !scope.isRetired else { return }
        scope.signOut.step = .idle
        let host = accountsHost
        let notice = String(localized: "You signed out of “\(spaceTitle)” on this device.", comment: "After Sign Out; the account's name")
        scope.retire()
        leaveDeletedAccount(owner, reason: .signedOut)
        scope.erase(keepsIdentityToTheEnd: true)
        host?.didLeave(self, notice: notice)
    }
}

/// Settings › Account: the row and everything it asks.
struct TaoSignOutRow<Model: TaoSharedSecurityModel>: View {
    let model: Model

    private var state: TaoSignOutState { model.scope.signOut }

    var body: some View {
        if model.supportsSignOut {
            Button(role: .destructive) {
                Task { await model.beginSignOut() }
            } label: {
                HStack {
                    Text("Sign Out…", comment: "sign_out")
                    if state.step == .working {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(state.step == .working)
            .alert(title, isPresented: isAsking) { buttons } message: { Text(message) }
        }
    }

    private var isAsking: Binding<Bool> {
        Binding(
            get: { state.step != .idle && state.step != .working },
            // A button of the alert has set the next step already.
            set: { if !$0, state.step != .working { state.step = .idle } }
        )
    }

    private var title: String {
        if case .failed = state.step { return String(localized: "Could not sign out", comment: "Title of an alert; its text is the reason") }
        return String(localized: "Sign out of \(model.spaceTitle)?", comment: "sign_out_title; the account's name")
    }

    private var message: String {
        let consequences = TaoSignOut.consequences
        switch state.step {
        case .warning(isOnlyDevice: false): return consequences
        case .warning(isOnlyDevice: true):
            return String(localized: "This is the only device with this account. If you sign out, the account and its messages are lost for good: nobody can open it again, and the server cannot help.", comment: "sign_out_last_device: the hard warning of Sign Out")
        case .offline:
            return consequences + "\n\n" + String(localized: "The server can't be reached. This device stays in the account's list until you erase it from another device.", comment: "sign_out_offline")
        case .failed(let reason): return reason
        case .idle, .working: return ""
        }
    }

    @ViewBuilder private var buttons: some View {
        switch state.step {
        case .warning(let isOnlyDevice):
            Button(isOnlyDevice
                ? String(localized: "Lose the Account", comment: "Sign Out on the account's only device: the destructive button")
                : String(localized: "Sign Out", comment: "The destructive button of the Sign Out question"), role: .destructive) {
                Task { await model.confirmSignOut(isOnlyDevice: isOnlyDevice) }
            }
            Button("Cancel", role: .cancel) { state.step = .idle }
        case .offline:
            Button(String(localized: "Sign Out Anyway", comment: "Sign Out while the server cannot be reached"), role: .destructive) { model.signOutWithoutServer() }
            Button("Cancel", role: .cancel) { state.step = .idle }
        default:
            Button("OK", role: .cancel) { state.step = .idle }
        }
    }
}
