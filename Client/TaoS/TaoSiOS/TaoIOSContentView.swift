//
//  TaoIOSContentView.swift
//  TaoSiOS
//
//  The root of a window (design-spec §3.1, §3.6, §3.7): the onboarding / roster screen switch, the
//  iPhone-or-iPad choice, this window's sheet router, the presentation host for the scanner and the
//  QR pickers, and the observer that keeps a navigation event from landing behind a sheet.
//
//  Navigation itself is model state (G-29); only the sheets and the presentation hosts are view
//  state, one set per window (spec §3.6 "Sheets are view state").
//

import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import PhotosUI
import Speech
import SwiftUI
import Textual
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// What is left of the pre-redesign palette: the composer (I5) and the walkie cover (I5) still use
/// it. The bubble tokens went with step I3, which put the bubbles on `TaoUIColor` — and with them the
/// last way to reach `systemBlue` by accident.
enum TaoIOSStyle {
    static let composerRadius: CGFloat = 20

    static var inputBackground: Color {
        Color(uiColor: .tertiarySystemFill)
    }

    static var chatBackground: Color {
        Color(uiColor: .secondarySystemGroupedBackground)
    }
}

struct TaoIOSContentView: View {
    @Bindable var model: TaoIOSModel

    /// This window's sheet. Every window has its own, which is why it is not model state.
    @State private var activeSheet: TaoIOSSheet?
    /// Decided once per window from the device idiom, never from the size class: a Slide Over or
    /// Stage Manager resize must not swap the root view and lose its state (spec §3.1).
    private let idiom = UIDevice.current.userInterfaceIdiom

    /// The root for where the account stands: onboarding, or the chats.
    @ViewBuilder
    private var screen: some View {
        switch model.screen {
        case .keys where model.wipeMarker != nil:
            // docs/client.md "Remote wipe": the erased screen, once, before the first run.
            TaoIOSWipedView(model: model)
        case .keys where model.isSpaceDamaged:
            // docs/client.md "Account spaces": data without its keys; the person decides.
            ScrollView {
                TaoDamagedSpaceContent { model.removeDamagedSpace() }
                    .frame(maxWidth: 460)
                    .padding(.horizontal, TaoUIMetrics.space[7])
                    .padding(.vertical, TaoUIMetrics.space[9])
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center)
            .background(TaoUIColor.chatBackground.ignoresSafeArea())
        case .keys:
            TaoIOSKeysOnboardingView(model: model)
        case .bundle:
            TaoIOSBundleOnboardingView(model: model)
        case .roster:
            if idiom == .pad {
                TaoIOSPadRoot(model: model, activeSheet: $activeSheet)
            } else {
                TaoIOSPhoneRoot(model: model, activeSheet: $activeSheet)
            }
        }
    }

    var body: some View {
        Group {
            if let notice = model.frozenNotice, model.account != nil {
                // docs/client.md "Frozen accounts": the frozen notice covers the whole app, with no
                // way past it but the unfreeze; the app lock still comes first.
                TaoIOSFrozenView(model: model, notice: notice)
            } else if let notice = model.keysLeftOutNotice, notice.isShown, model.account != nil {
                // docs/client.md "Key rotation" (client-ui.md §4.22.8): left out of a rotation, or an
                // order the server gave unsigned (§4.22.13), the app asks before anything else; the
                // app lock still comes first.
                TaoIOSKeysLeftOutView(model: model, notice: notice)
            } else if let notice = model.deviceKeyBoundNotice, model.account != nil {
                // docs/client.md "Device request keys": another installation bound this phone's id.
                ScrollView {
                    TaoDeviceKeyBoundContent(notice: notice, move: { Task { await model.moveToNewDeviceID() } })
                        .frame(maxWidth: 460)
                        .padding(.horizontal, TaoUIMetrics.space[7])
                        .padding(.vertical, TaoUIMetrics.space[9])
                        .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.center)
                .background(TaoUIColor.chatBackground.ignoresSafeArea())
            } else {
                screen
            }
        }
        .sheet(item: $activeSheet) { sheet in
            sheetContent(sheet)
        }
        // §3.6: presented from the root like every other sheet, but the request lives on the model
        // (G-21) — "Forward…" is raised from a lazy bubble row, in a chat or in a thread.
        .sheet(item: $model.forwardRequest) { request in
            TaoIOSForwardPicker(model: model, request: request) { contactID in
                guard let contactID else {
                    model.cancelForward()
                    return
                }
                model.completeForward(request, to: contactID)
            }
            .taoIOSFormSheetOnPad(idiom == .pad)
        }
        // "Enter secret": same §3.6 root presentation as Forward… — the request lives on the model
        // because the tap comes from a lazy bubble row.
        .sheet(item: $model.secretEntryRequest) { request in
            // docs/protocol.md "Account trust": a server-trusted bot's request asks before it sends.
            let serverReads = model.secretAnswerIsReadByServer(contactID: request.contactID)
            let recipient = model.contacts.first { $0.id == request.contactID }
            TaoIOSSecretEntrySheet(
                request: request, serverReadsSecret: serverReads,
                recipientLine: recipient.map { TaoSecretAnswers.recipientLine(name: $0.displayName, accountID: $0.accountID) }
            ) { text in
                model.sendSecretResponse(
                    requestID: request.requestID, text: text, to: request.contactID, serverReadsConfirmed: serverReads
                )
            }
            .taoIOSFormSheetOnPad(idiom == .pad)
        }
        // The report sheet (client-ui.md §4.22.3): raised from Contact Info, a message's menu or a
        // contact request, so the request lives on the model like Forward….
        .sheet(item: $model.reportTarget) { target in
            TaoReportSheet(host: model, target: target)
                .taoIOSFormSheetOnPad(idiom == .pad)
        }
        // Groups (docs/group-chats.md §6.4): New Group, the admin's Group Info outside a chat, and
        // the Leave Group… confirmation.
        .modifier(TaoIOSGroupPresentations(model: model, isPad: idiom == .pad))
        // A secret response is shown once, here, and lands nowhere else.
        .taoIOSSecretAlert(model: model)
        // docs/client.md "Sharing into TaoS": what the Share extension left comes up in the picker.
        .taoIOSIncomingShare(model: model, activeSheet: $activeSheet)
        .modifier(TaoIOSShareSuggestionsNotice(model: model))
        // §3.7: exactly one host per window is active — this one while no sheet is up, the sheet's
        // own otherwise. Each presenter sits on its own zero-size background view.
        .taoQRPresenters(
            model: model,
            isTopmost: activeSheet == nil && model.forwardRequest == nil
                && model.secretEntryRequest == nil && model.reportTarget == nil
        )
        // §4.18 / §3.6: a sheet belongs to the root it was presented from, and the root can be
        // swapped out from under it — a transfer import with **zero** contacts sets
        // `didFinishOnboarding = false` and lands on onboarding ③ (spec §4.18: "The Settings sheet
        // or tab disappears with the root swap; this is the specified landing, not an error"), and a
        // `taos://transfer-account` link does the same while any root sheet is up. None of those
        // paths raises a navigation event, so `handleNavigationEvent` never sees them; without this
        // the Settings form sheet (or Add Contact / New Chat / My QR Code) stays presented over the
        // onboarding wizard. Clearing here also hands `taoQRPresenters` back to the root.
        .onChange(of: model.screen) {
            activeSheet = nil
            model.cancelForward()
            model.cancelSecretEntry()
        }
        .onChange(of: model.selectedQRPhotoItem) {
            Task { await model.readSelectedQRPhotoItem() }
        }
        .onChange(of: model.navigationEvent) { _, event in
            handleNavigationEvent(event)
        }
        #if DEBUG
        .taoIOSDemoRoute(model: model, idiom: idiom, activeSheet: $activeSheet)
        #endif
    }

    @ViewBuilder
    private func sheetContent(_ sheet: TaoIOSSheet) -> some View {
        switch sheet {
        case .newChat:
            TaoIOSContactsDirectory(model: model, mode: .sheet, activeSheet: $activeSheet)
                .taoIOSFormSheetOnPad(idiom == .pad)
        case .addContact:
            TaoIOSAddContactsSheet(model: model)
                .taoIOSFormSheetOnPad(idiom == .pad)
        case .shareContact:
            TaoIOSShareContactSheet(model: model)
                .taoIOSFormSheetOnPad(idiom == .pad)
        case .settings:
            TaoIOSSettingsRoot(model: model, activeSheet: $activeSheet, isSheet: true)
                .presentationSizing(.form)
        }
    }

    /// A navigation event means something outside this window's chrome decided where to go — a
    /// notification tap, a `taos://` link, a search result, the Contacts tab or a demo route. The
    /// window gets out of its own way, and on iPad opens the Settings sheet when that is the
    /// target (spec §3.6).
    private func handleNavigationEvent(_ event: TaoIOSNavigationEvent?) {
        guard let event else { return }
        if idiom == .pad, case .settings = event.target {
            activeSheet = .settings
        } else {
            activeSheet = nil
        }
    }
}

extension View {
    /// The one-time alert of a live secret response ("Copy" / "Close", then gone). A
    /// modifier, not an inline modifier chain on the root body: one more `.alert` there tipped the
    /// body over the type-checker's limit.
    func taoIOSSecretAlert(model: TaoIOSModel) -> some View {
        modifier(TaoIOSSecretAlertModifier(model: model))
    }
}

extension View {
    /// Raises the Send to picker for a share from another app (docs/client.md "Sharing into TaoS").
    /// The picker is the forward sheet of the root, and one sheet is up at a time: this window's own
    /// sheet is closed first, and given a moment to go.
    func taoIOSIncomingShare(model: TaoIOSModel, activeSheet: Binding<TaoIOSSheet?>) -> some View {
        modifier(TaoIOSIncomingShareModifier(model: model, activeSheet: activeSheet))
    }
}

private struct TaoIOSIncomingShareModifier: ViewModifier {
    @Bindable var model: TaoIOSModel
    @Binding var activeSheet: TaoIOSSheet?

    func body(content: Content) -> some View {
        content.task(id: model.pendingIncomingShare?.id) {
            guard model.pendingIncomingShare != nil else { return }
            if activeSheet != nil {
                activeSheet = nil
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
            }
            model.presentPendingShare()
        }
    }
}

private struct TaoIOSSecretAlertModifier: ViewModifier {
    @Bindable var model: TaoIOSModel

    func body(content: Content) -> some View {
        content.alert(
            Text(verbatim: model.incomingSecret?.senderName ?? ""),
            isPresented: Binding(
                get: { model.incomingSecret != nil },
                set: { if !$0 { model.incomingSecret = nil } }
            ),
            actions: {
                Button(String(localized: "Copy", comment: "Secret alert button")) {
                    // The action runs before dismissal clears `incomingSecret`.
                    if let secret = model.incomingSecret {
                        model.copyIncomingSecret(secret)
                    }
                }
                Button(String(localized: "Close", comment: "Secret alert button"), role: .cancel) {}
            },
            message: {
                Text(verbatim: model.incomingSecret?.text ?? "")
            }
        )
    }
}

extension View {
    /// The three model-driven presenters of spec §3.7, each on its **own** zero-size background
    /// view — stacking presentations on one view breaks them (the bug behind M-SET-01).
    ///
    /// `isTopmost` decides which host in this window is live: the root while no sheet is up, the
    /// sheet's own content while one is. The model flags stay the single source of truth and every
    /// binding's setter writes `false` back to its flag.
    func taoQRPresenters(model: TaoIOSModel, isTopmost: Bool) -> some View {
        background {
            Color.clear
                .frame(width: 0, height: 0)
                // §4.5.2: a **full-screen cover** with its own ✕, viewfinder, torch and denied state.
                .fullScreenCover(isPresented: model.taoIOSScanningBinding(isTopmost: isTopmost)) {
                    TaoIOSQRScannerCover { value in
                        // I-QR-03 kept: the flag is cleared **before** the payload is routed, so the
                        // one-shot flow stays one shot and a wrong type closes the cover.
                        model.isScanningQRCode = false
                        Task { await model.handleScannedQRCode(value) }
                    } onClose: {
                        model.isScanningQRCode = false
                    }
                    // The replacement question below waits for the cover to be gone.
                    .onAppear { model.isQRScannerCoverOnScreen = true }
                    .onDisappear { model.isQRScannerCoverOnScreen = false }
                }
        }
        .background {
            // docs/protocol.md "Account transfer v2": the new device's code and its wait, from the
            // topmost host once the scanner cover has gone.
            Color.clear
                .frame(width: 0, height: 0)
                .taoTransferV2JoinSheet(model.transferV2, place: .main, isEnabled: isTopmost && !model.isQRScannerCoverOnScreen)
        }
        .background {
            // docs/protocol.md "Account Transfer QR" ("Confirmation"): a transfer link or QR that
            // would change the account, its keys or its server on this iPhone — or a link opened with
            // no account here — asks first — Replace (or Continue) or Cancel — from the topmost host,
            // once the scanner has gone.
            Color.clear
                .frame(width: 0, height: 0)
                .alert(
                    model.pendingAccountReplacement?.title ?? "",
                    isPresented: model.taoIOSReplacingAccountBinding(isTopmost: isTopmost),
                    presenting: model.pendingAccountReplacement
                ) { request in
                    if request.question.isReplacement {
                        Button(String(localized: "Replace", comment: "Replaces the account on this device with the transferred one"), role: .destructive) {
                            model.confirmAccountReplacement()
                        }
                    } else {
                        Button(String(localized: "Continue", comment: "Imports the transferred account after the question")) {
                            model.confirmAccountReplacement()
                        }
                    }
                    Button(String(localized: "Cancel", comment: "Keeps the account on this device"), role: .cancel) {
                        model.cancelAccountReplacement()
                    }
                } message: { request in
                    Text(request.message)
                }
        }
        .taoQRPickers(model: model, isTopmost: isTopmost)
    }

    /// The other half of `taoQRPresenters`: as one expression a slower Mac's compiler gives up on it.
    private func taoQRPickers(model: TaoIOSModel, isTopmost: Bool) -> some View {
        background {
            Color.clear
                .frame(width: 0, height: 0)
                .photosPicker(
                    isPresented: model.taoIOSChoosingPhotoBinding(isTopmost: isTopmost),
                    selection: Binding(
                        get: { model.selectedQRPhotoItem },
                        set: { model.selectedQRPhotoItem = $0 }
                    ),
                    matching: .images
                )
        }
        .background {
            Color.clear
                .frame(width: 0, height: 0)
                .fileImporter(
                    isPresented: model.taoIOSChoosingFileBinding(isTopmost: isTopmost),
                    allowedContentTypes: [.image],
                    allowsMultipleSelection: false
                ) { result in
                    switch result {
                    case .success(let urls):
                        if let url = urls.first {
                            Task { await model.readQRCodeFile(from: url) }
                        }
                    case .failure(let error):
                        model.report(String(localized: "QR file picker failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
                    }
                }
        }
        .background {
            // docs/client.md "We's signed member list": the admin says yes before this iPhone signs
            // people into We; docs/protocol.md "Handing over to a new admin": an earlier server admin
            // says yes before it hands its groups and We over — from the topmost host, so a Server
            // Admin sheet does not hide them.
            TaoIOSAdminQuestions(model: model, isTopmost: isTopmost)
        }
    }

    /// iPad presents these sheets at form size (spec §3.2); iPhone keeps the full-height sheet.
    @ViewBuilder
    func taoIOSFormSheetOnPad(_ isPad: Bool) -> some View {
        if isPad {
            presentationSizing(.form)
        } else {
            self
        }
    }
}

extension TaoIOSModel {
    /// A presenter binding that is only ever `true` on the topmost host of this window, and whose
    /// setter writes the model flag back — so dismissing the cover clears the flag exactly once.
    func taoIOSScanningBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.isScanningQRCode },
            set: { if !$0 { self.isScanningQRCode = false } }
        )
    }

    /// The replacement question's presenter: only on the topmost host, and only once the scanner
    /// cover has gone. Its dismissal by any means but the buttons is a Cancel.
    func taoIOSReplacingAccountBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.pendingAccountReplacement != nil && !self.isQRScannerCoverOnScreen },
            set: { if !$0, self.pendingAccountReplacement != nil { self.cancelAccountReplacement() } }
        )
    }

    func taoIOSSigningWeBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.pendingWeSigning != nil && !self.isQRScannerCoverOnScreen },
            set: { if !$0, self.pendingWeSigning != nil { self.declineWeSigning() } }
        )
    }

    /// The contact link's question, from the topmost host once the scanner cover has gone.
    func taoIOSAddingContactBundleBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.pendingContactBundle != nil && !self.isQRScannerCoverOnScreen },
            set: { if !$0, self.pendingContactBundle != nil { self.cancelContactBundle() } }
        )
    }

    /// client-ui.md §4.22.14: the admin's order to sign, after We's signing and the hand-over.
    func taoIOSSigningOrderBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: {
                isTopmost && self.pendingOrderSigning != nil && self.pendingWeSigning == nil
                    && self.pendingHandOver == nil && !self.isQRScannerCoverOnScreen
            },
            set: { if !$0, self.pendingOrderSigning != nil { self.declineOrderSigning() } }
        )
    }

    func taoIOSHandingOverBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.pendingHandOver != nil && self.pendingWeSigning == nil && !self.isQRScannerCoverOnScreen },
            set: { if !$0, self.pendingHandOver != nil { self.declineHandOver() } }
        )
    }

    func taoIOSChoosingPhotoBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.isChoosingQRPhoto },
            set: { if !$0 { self.isChoosingQRPhoto = false } }
        )
    }

    func taoIOSChoosingFileBinding(isTopmost: Bool) -> Binding<Bool> {
        Binding(
            get: { isTopmost && self.isChoosingQRFile },
            set: { if !$0 { self.isChoosingQRFile = false } }
        )
    }
}

// MARK: - The frozen notice (client-ui.md §4.22.7)

/// docs/client.md "Frozen accounts": full-screen, the erased screen's layout, Check Again in it.
struct TaoIOSFrozenView: View {
    let model: TaoIOSModel
    let notice: TaoFrozenNotice

    var body: some View {
        ScrollView {
            TaoFrozenContent(notice: notice) {
                Task { await model.checkFreeze(userInitiated: true) }
            }
            .frame(maxWidth: 460)
            .padding(.horizontal, TaoUIMetrics.space[7])
            .padding(.vertical, TaoUIMetrics.space[9])
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
        .background(TaoUIColor.chatBackground.ignoresSafeArea())
        .tint(TaoUIColor.accentText)
        .taoIOSDemoStage("frozen")
    }
}

// MARK: - Left out of a key rotation (client-ui.md §4.22.8)

/// docs/client.md "Key rotation": full-screen, the frozen notice's layout, the two answers in it.
struct TaoIOSKeysLeftOutView: View {
    let model: TaoIOSModel
    let notice: TaoKeysLeftOutNotice

    var body: some View {
        ScrollView {
            TaoKeysLeftOutContent(notice: notice, erase: { model.eraseAfterKeysLeftOut() },
                                  notMe: { model.showKeysLeftOutNotMe() },
                                  confirmOrder: { Task { await model.confirmUnconfirmedOrder() } },
                                  keep: { model.keepUnconfirmedOrder() })
                .taoOwnerCheckWarning(model.ownerCheck, for: [.eraseThisDevice, .deleteAccount])
                .frame(maxWidth: 460)
                .padding(.horizontal, TaoUIMetrics.space[7])
                .padding(.vertical, TaoUIMetrics.space[9])
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
        .background(TaoUIColor.chatBackground.ignoresSafeArea())
    }
}

/// The group sheets and the leave confirmation, presented from the root like every other sheet.
struct TaoIOSGroupPresentations: ViewModifier {
    @Bindable var model: TaoIOSModel
    let isPad: Bool

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear
                    .frame(width: 0, height: 0)
                    .sheet(isPresented: $model.isPresentingNewGroup) {
                        TaoGroupMemberPicker(host: model, mode: .create)
                            .taoIOSFormSheetOnPad(isPad)
                    }
            )
            .background(
                Color.clear
                    .frame(width: 0, height: 0)
                    .sheet(item: Binding(
                        get: { model.groupInfoID.map(TaoGroupSheetID.init) },
                        set: { model.groupInfoID = $0?.id }
                    )) { item in
                        TaoGroupInfoView(host: model, groupID: item.id) { model.groupInfoID = nil }
                    }
            )
            .confirmationDialog(
                TaoGroupText.leaveTitle(model.leaveGroupRequestID.flatMap { model.groupRecord($0)?.title } ?? ""),
                isPresented: Binding(
                    get: { model.leaveGroupRequestID != nil },
                    set: { if !$0 { model.leaveGroupRequestID = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(TaoGroupText.leave, role: .destructive) {
                    guard let groupID = model.leaveGroupRequestID else { return }
                    Task { await model.leaveGroup(groupID) }
                }
                Button(String(localized: "Cancel", comment: "Cancel button"), role: .cancel) {
                    model.leaveGroupRequestID = nil
                }
            } message: {
                Text(TaoGroupText.leaveMessage)
            }
    }
}


/// The server admin's questions, each on a background view of its own: signing people into We, and
/// handing groups and We over to the new admin.
private struct TaoIOSAdminQuestions: View {
    let model: TaoIOSModel
    let isTopmost: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                TaoWeSigned.questionTitle,
                isPresented: model.taoIOSSigningWeBinding(isTopmost: isTopmost),
                presenting: model.pendingWeSigning
            ) { _ in
                Button(TaoWeSigned.sign) { model.confirmWeSigning() }
                Button(TaoWeSigned.notNow, role: .cancel) { model.declineWeSigning() }
            } message: { request in
                Text(TaoWeSigned.questionMessage(
                    added: TaoWeSigned.names(request.added),
                    removed: request.removed.map(model.groupMemberName).joined(separator: ", ")
                ))
            }
            .background {
                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        TaoHandOver.title,
                        isPresented: model.taoIOSHandingOverBinding(isTopmost: isTopmost),
                        presenting: model.pendingHandOver
                    ) { _ in
                        Button(TaoHandOver.handOver) { model.confirmHandOver() }
                        Button(TaoWeSigned.notNow, role: .cancel) { model.declineHandOver() }
                    } message: { request in
                        Text(TaoHandOver.message(request))
                    }
            }
            .background {
                // docs/client.md "Signed orders" (client-ui.md §4.22.14).
                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        model.pendingOrderSigning?.title ?? "",
                        isPresented: model.taoIOSSigningOrderBinding(isTopmost: isTopmost),
                        presenting: model.pendingOrderSigning
                    ) { request in
                        Button(TaoOrderSigningRequest.sign) { model.confirmOrderSigning(request) }
                        Button(TaoOrderSigningRequest.notNow, role: .cancel) { model.declineOrderSigning() }
                    } message: { request in
                        Text(verbatim: request.message)
                    }
                    .taoOwnerCheckWarning(model.ownerCheck, for: [.signOrder])
            }
            .background {
                // docs/client.md "Contact Requests", "Links ask first".
                Color.clear
                    .frame(width: 0, height: 0)
                    .alert(
                        TaoContactBundleQuestion.title,
                        isPresented: model.taoIOSAddingContactBundleBinding(isTopmost: isTopmost),
                        presenting: model.pendingContactBundle
                    ) { question in
                        Button(TaoContactBundleQuestion.add) { model.confirmContactBundle(question) }
                        Button(TaoContactBundleQuestion.cancel, role: .cancel) { model.cancelContactBundle() }
                    } message: { question in
                        Text(verbatim: question.message)
                    }
            }
    }
}
