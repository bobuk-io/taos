//
//  TaoOwnerCheck.swift
//  TaoS, TaoSiOS
//
//  docs/client.md "Confirming the device's owner": right before the
//  actions that hand the account away or end it — showing the account transfer QR, erasing another
//  device, reissuing the keys, deleting the account — the device's own authentication
//  (`LAContext.evaluatePolicy(.deviceOwnerAuthentication)`: Face ID, Touch ID or the passcode on
//  iOS, Touch ID or the login password on the Mac) asks who is holding it. The app lock's interval
//  does not count here: every such action asks. On the Mac, which has no app lock, this is the only
//  barrier. A device without a passcode cannot ask: it says so, and the action goes on only after an
//  explicit "Show Anyway" / "Continue Anyway".
//
//  The models hold one `TaoOwnerCheck`; its `authenticator` is the seam tests replace, so hermetic
//  tests never reach the real LocalAuthentication. The views attach `taoOwnerCheckWarning` for the
//  actions they start.
//

import Foundation
import LocalAuthentication
import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#else
import AppKit
#endif

/// The actions behind the check.
nonisolated enum TaoOwnerAction: String, CaseIterable, Sendable {
    case showTransferQR
    case eraseDevice
    case reissueKeys
    case deleteAccount
    /// docs/client.md "Several accounts": this device leaves the account.
    case signOut
    /// docs/client.md "Signed orders": erasing this device on an order the server gave unsigned.
    case eraseThisDevice
    /// The server admin signs an order it made (client-ui.md §4.22.14).
    case signOrder

    /// The system prompt's reason. The Mac says "“TaoS” is trying to <reason>.", so its reasons are
    /// verb phrases; the phone shows one sentence under the biometry glyph.
    var reason: String {
        #if os(macOS)
        switch self {
        case .eraseThisDevice:
            String(localized: "erase this device", comment: "owner_check_reason_erase_this (macOS: “TaoS” is trying to …)")
        case .signOrder:
            String(localized: "sign an order as the server's administrator", comment: "owner_check_reason_sign_order (macOS: “TaoS” is trying to …)")
        case .showTransferQR:
            String(localized: "show the account transfer code", comment: "owner_check_reason_transfer (macOS: “TaoS” is trying to …)")
        case .eraseDevice:
            String(localized: "erase another device", comment: "owner_check_reason_erase (macOS: “TaoS” is trying to …)")
        case .reissueKeys:
            String(localized: "reissue the account's keys", comment: "owner_check_reason_reissue (macOS: “TaoS” is trying to …)")
        case .signOut:
            String(localized: "sign out of the account", comment: "owner_check_reason_sign_out (macOS: “TaoS” is trying to …)")
        case .deleteAccount:
            String(localized: "delete the account", comment: "owner_check_reason_delete (macOS: “TaoS” is trying to …)")
        }
        #else
        String(localized: "Confirm it's you to continue.", comment: "owner_check_reason")
        #endif
    }

    /// The warning's button on a device without a passcode.
    var proceedAnywayTitle: String {
        self == .showTransferQR
            ? String(localized: "Show Anyway", comment: "owner_check_show_anyway")
            : String(localized: "Continue Anyway", comment: "owner_check_continue_anyway")
    }
}

/// What the device's authentication answered.
nonisolated enum TaoOwnerCheckOutcome: Equatable, Sendable {
    /// The owner confirmed it.
    case confirmed
    /// The device has no passcode (`LAError.passcodeNotSet`): nothing can ask.
    case noPasscode
    /// Cancelled, failed, or the system could not ask.
    case refused
}

/// The warning shown on a device without a passcode, waiting for the person's answer.
struct TaoOwnerCheckWarning: Identifiable {
    let id = UUID()
    let action: TaoOwnerAction
    fileprivate let answer: CheckedContinuation<Bool, Never>
}

@MainActor
@Observable
final class TaoOwnerCheck {
    typealias Authenticator = @MainActor (TaoOwnerAction) async -> TaoOwnerCheckOutcome

    /// The device's authentication; tests and hermetic launches put their own here.
    @ObservationIgnored var authenticator: Authenticator
    /// The no-passcode warning while it is up.
    private(set) var warning: TaoOwnerCheckWarning?
    @ObservationIgnored private var isChecking = false

    init(authenticator: @escaping Authenticator = TaoOwnerCheck.deviceAuthentication) {
        self.authenticator = authenticator
    }

    /// A hermetic launch (demo, the test host) holds a throwaway identity and must never put up a
    /// system prompt: it confirms at once.
    static func hermetic() -> TaoOwnerCheck {
        TaoOwnerCheck { _ in .confirmed }
    }

    /// Asks, right now, whether the device's owner wants `action`: true once confirmed, or once the
    /// person chose to go on despite a missing passcode. A second check while one is up is refused.
    func confirm(_ action: TaoOwnerAction) async -> Bool {
        guard !isChecking else { return false }
        isChecking = true
        defer { isChecking = false }
        switch await authenticator(action) {
        case .confirmed:
            return true
        case .refused:
            return false
        case .noPasscode:
            return await withCheckedContinuation { continuation in
                warning = TaoOwnerCheckWarning(action: action, answer: continuation)
            }
        }
    }

    /// The person's answer to the no-passcode warning.
    func answerWarning(proceed: Bool) {
        guard let current = warning else { return }
        warning = nil
        current.answer.resume(returning: proceed)
    }

    /// `LAError.passcodeNotSet`, the one answer that means "this device cannot ask".
    nonisolated static func isNoPasscode(_ error: Error?) -> Bool {
        guard let error else { return false }
        let ns = error as NSError
        return ns.domain == LAError.errorDomain && ns.code == LAError.Code.passcodeNotSet.rawValue
    }

    /// `evaluatePolicy(.deviceOwnerAuthentication)`; biometry falls back to the passcode (or the
    /// Mac's password) by itself.
    static let deviceAuthentication: Authenticator = { action in
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return isNoPasscode(error) ? .noPasscode : .refused
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: action.reason) ? .confirmed : .refused
        } catch {
            return isNoPasscode(error) ? .noPasscode : .refused
        }
    }
}

extension View {
    /// The no-passcode warning for the actions this view starts: "This device has no passcode",
    /// what that means, the action's "… Anyway" and Cancel.
    func taoOwnerCheckWarning(_ check: TaoOwnerCheck, for actions: Set<TaoOwnerAction>) -> some View {
        let shown = check.warning.flatMap { actions.contains($0.action) ? $0 : nil }
        return alert(
            String(localized: "This device has no passcode", comment: "owner_check_no_passcode_title"),
            // A dismissal without a button counts as Cancel — after the button's own answer, if any.
            isPresented: Binding(get: { shown != nil }, set: { if !$0 { Task { @MainActor in check.answerWarning(proceed: false) } } }),
            presenting: shown
        ) { warning in
            Button(warning.action.proceedAnywayTitle, role: .destructive) { check.answerWarning(proceed: true) }
            Button(String(localized: "Cancel", comment: "Cancel"), role: .cancel) { check.answerWarning(proceed: false) }
        } message: { _ in
            Text(String(
                localized: "Anyone holding this device can do this. Set a passcode in the system settings to protect your account.",
                comment: "owner_check_no_passcode_body"
            ))
        }
    }
}

// MARK: - Secrets on the pasteboard

/// A secret (the answer to a secret request) copied to the pasteboard (docs/client.md "Secret
/// requests"): on this device only — never to Universal Clipboard — and
/// for 60 seconds. The iPhone's pasteboard expires it by itself; the Mac's has no expiry, so TaoS
/// clears it after 60 seconds if nothing else was copied meanwhile, and marks it concealed so
/// clipboard managers skip it.
@MainActor
enum TaoSecretPasteboard {
    static let lifetime: TimeInterval = 60

    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(lifetime)]
        )
        #else
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // nspasteboard.org: the password managers' marker, honoured by clipboard history tools.
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let copied = pasteboard.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(lifetime))
            clearIfUnchanged(pasteboard, since: copied)
        }
        #endif
    }

    #if os(macOS)
    /// Clears the pasteboard only while it still holds what TaoS put there.
    static func clearIfUnchanged(_ pasteboard: NSPasteboard, since changeCount: Int) {
        guard pasteboard.changeCount == changeCount else { return }
        pasteboard.clearContents()
    }
    #endif
}
