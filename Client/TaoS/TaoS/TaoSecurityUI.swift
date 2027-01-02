//
//  TaoSecurityUI.swift
//  TaoS
//
//  The security block's screens that both Apple apps share (docs/client-ui.md §4.22): the report
//  sheet, Devices with Erase…, the Blocked list, the erased screen, the block confirmation, the
//  frozen notice and a frozen contact's marks. Behaviour is docs/client.md "Remote wipe", "Blocking
//  and reporting" and "Frozen accounts"; every string is an id of its "Strings" table.
//

import Foundation
import SwiftUI

// MARK: - What the screens work on

/// Who a report is about, and where its messages come from.
struct TaoReportTarget: Identifiable, Equatable {
    var id = UUID()
    /// The reported account: a person, a bot, or a Mini App's bot.
    var accountID: String
    var name: String
    /// The chat whose messages the sheet offers (`nil` for a Mini App: no messages).
    var chatID: String?
    var miniAppInstanceID: String?
    /// Opened from a message's menu: that message (its transport id) starts checked.
    var checkedMessageID: String?
}

/// One message the report may include: its transport id, its time and a one-line preview.
struct TaoReportCandidate: Identifiable, Equatable {
    var id: String
    var time: Date
    var preview: String
}

struct TaoBlockedEntry: Identifiable, Equatable {
    var accountID: String
    var name: String
    var id: String { accountID }
}

enum TaoReportOutcome {
    /// `report_too_many` for a `429`, else `report_failed` with the reason.
    static func failureMessage(_ error: Error) -> String {
        if case TaoClientError.server(let body) = error, body.contains("too many reports") {
            return String(localized: "Too many reports today. Try again tomorrow.", comment: "report_too_many")
        }
        return String(localized: "Couldn't send the report: \(taoServerErrorText(error))", comment: "report_failed")
    }
}

/// What the shared screens need of a model; both `TaoClientModel` and `TaoIOSModel` provide it.
@MainActor protocol TaoSecurityHost: TaoScopedHost {
    var supportsBlocks: Bool { get }
    var supportsReports: Bool { get }
    var supportsDeviceWipe: Bool { get }
    var devicesList: TaoDevicesPayload? { get }
    var blockedEntries: [TaoBlockedEntry] { get }
    var reportTarget: TaoReportTarget? { get set }
    func isBlocked(_ accountID: String) -> Bool
    @discardableResult func setBlocked(_ accountID: String, _ blocked: Bool) async -> Bool
    func refreshBlocks() async
    func reportCandidates(for target: TaoReportTarget) -> [TaoReportCandidate]
    func sendReport(_ target: TaoReportTarget, reason: TaoReportReason, comment: String, messageIDs: [String], alsoBlock: Bool) async -> String?
    func loadDevices() async -> String?
    func eraseDevice(_ device: TaoDeviceEntry) async -> String?
    /// docs/client.md "Key rotation": the broker lists `key-rotation`.
    var supportsKeyRotation: Bool { get }
    /// The labels of the devices a reissue now reaches and leaves behind, `erasing` aside.
    func keyRecipients(erasing: TaoDeviceEntry?) -> (reached: [String], leftBehind: [String])
    /// Reissues the account's keys; nil when done, else what to show.
    func reissueKeys() async -> String?
    /// docs/client.md "Confirming the device's owner": the check before Erase and Reissue Keys.
    var ownerCheck: TaoOwnerCheck { get }
    /// Devices › Reissue Keys…: the owner check, then `reissueKeys()`. nil when done or refused.
    func reissueKeysByOwner() async -> String?
}

// MARK: - A blocked member's message (client-ui.md §4.22.10)

/// In We and groups a blocked member's message keeps its place, so threads and replies hold, but
/// is drawn as this line until tapped (docs/client.md "Blocking and reporting").
struct TaoBlockedMessageNotice: View {
    var maxWidth: CGFloat
    var alignment: Alignment = .leading
    var show: () -> Void

    var body: some View {
        Button(action: show) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised")
                Text(String(localized: "Message from a blocked person", comment: "blocked_message_collapsed"))
                Text(String(localized: "Show", comment: "blocked_message_show"))
                    .fontWeight(.semibold)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: maxWidth, alignment: alignment)
        .accessibilityLabel(Text(String(localized: "Message from a blocked person", comment: "blocked_message_collapsed")))
        .accessibilityHint(Text(String(localized: "Shows the message.", comment: "blocked_message_show_hint")))
    }
}

// MARK: - Block confirmation (client-ui.md §4.22.4)

extension View {
    /// `block_confirm_title` / `block_confirm_body` with **Block** as the destructive button.
    func taoBlockConfirmation(name: String?, isPresented: Binding<Bool>, block: @escaping () -> Void) -> some View {
        let shown = name ?? ""
        return alert(
            String(localized: "Block \(shown)?", comment: "block_confirm_title"),
            isPresented: isPresented
        ) {
            Button(String(localized: "Block", comment: "block_button"), role: .destructive, action: block)
            Button(String(localized: "Cancel", comment: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(
                localized: "Messages, calls and contact requests from \(shown) will stop reaching you, and \(shown) will be told so on the next try. You can unblock at any time.",
                comment: "block_confirm_body"
            ))
        }
    }
}

enum TaoSecurityStrings {
    static func block(_ name: String) -> String { String(localized: "Block \(name)", comment: "block_contact") }
    static func unblock(_ name: String) -> String { String(localized: "Unblock \(name)", comment: "unblock_contact") }
    static func reportContact(_ name: String) -> String { String(localized: "Report \(name)…", comment: "report_contact") }
    static var reportMessage: String { String(localized: "Report…", comment: "report_message") }
    static var reportApp: String { String(localized: "Report This App…", comment: "report_app") }
    static var blockButton: String { String(localized: "Block", comment: "block_button") }
    static var unblockButton: String { String(localized: "Unblock", comment: "unblock_button") }
    static func blockedComposer(_ name: String) -> String { String(localized: "You blocked \(name).", comment: "blocked_composer") }
    static func blockedByPeer(_ name: String) -> String { String(localized: "Not delivered: \(name) has blocked you.", comment: "blocked_by_peer") }
    static var blockedTitle: String { String(localized: "Blocked", comment: "blocked_list_title") }
    static var frozenBadge: String { String(localized: "Switched off", comment: "frozen_contact_badge") }
    static var frozenContactInfo: String { String(localized: "The server's administrator switched this account off. Nothing you send reaches it.", comment: "frozen_contact_info") }
    static var frozenComposer: String { String(localized: "This account is switched off.", comment: "frozen_composer") }
    static var frozenPeer: String { String(localized: "Not delivered: this account is switched off.", comment: "frozen_peer") }
    static var devicesTitle: String { String(localized: "Devices", comment: "devices_title") }
    // docs/client.md "Signed orders" (client-ui.md §4.22.13).
    static var orderUnconfirmedStatus: String { String(localized: "Stopped: the server's order is not signed.", comment: "order_unconfirmed_status") }
    static var keyRotatedUnproven: String { String(localized: "The server said this account's keys were reissued elsewhere, without proof. Nothing was changed.", comment: "key_rotated_unproven") }
}

// MARK: - The report sheet (client-ui.md §4.22.3)

struct TaoReportSheet: View {
    let host: any TaoSecurityHost
    let target: TaoReportTarget
    @Environment(\.dismiss) private var dismiss
    @State private var reason: TaoReportReason?
    @State private var comment = ""
    @State private var checked: Set<String> = []
    @State private var alsoBlock = true
    @State private var isSending = false
    @State private var problem: String?
    @State private var candidates: [TaoReportCandidate] = []

    init(host: any TaoSecurityHost, target: TaoReportTarget) {
        self.host = host
        self.target = target
        _checked = State(initialValue: target.checkedMessageID.map { [$0] } ?? [])
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            form
                .navigationTitle(String(localized: "Report to the Server's Administrator", comment: "report_title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Cancel", comment: "Cancel")) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) { sendButton }
                }
        }
        #else
        VStack(spacing: 0) {
            Text(String(localized: "Report to the Server's Administrator", comment: "report_title"))
                .font(.headline)
                .padding(.top, TaoUIMetrics.space[6])
            form
            HStack {
                Spacer()
                Button(String(localized: "Cancel", comment: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                sendButton
                    .keyboardShortcut(.defaultAction)
            }
            .padding(TaoUIMetrics.space[6])
        }
        .frame(width: 480)
        .frame(minHeight: 420)
        #endif
    }

    private var form: some View {
        Form {
            Section(String(localized: "Reason", comment: "report_reason_header")) {
                Picker(String(localized: "Reason", comment: "report_reason_header"), selection: $reason) {
                    ForEach(TaoReportReason.allCases) { reason in
                        Text(reason.title).tag(Optional(reason))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                TextField(String(localized: "What happened? (optional)", comment: "report_comment"), text: $comment, axis: .vertical)
                    .lineLimit(2...6)
                    .onChange(of: comment) { _, value in
                        if value.count > TaoReportRequestPayload.maxComment { comment = String(value.prefix(TaoReportRequestPayload.maxComment)) }
                    }
            }
            if !candidates.isEmpty {
                Section {
                    ForEach(candidates) { candidate in
                        Button {
                            if checked.contains(candidate.id) { checked.remove(candidate.id) } else { checked.insert(candidate.id) }
                        } label: {
                            HStack(spacing: TaoUIMetrics.space[4]) {
                                Image(systemName: checked.contains(candidate.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked.contains(candidate.id) ? TaoUIColor.accent : .secondary)
                                Text(candidate.time.formatted(date: .omitted, time: .shortened))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(candidate.preview)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(checked.contains(candidate.id) ? .isSelected : [])
                    }
                } header: {
                    Text(String(localized: "Messages to include", comment: "report_messages_header"))
                } footer: {
                    Text(String(localized: "The administrator receives the key of each message you check and can read all of it — text, attachments, quotes and location. Nothing else from this chat is sent.", comment: "report_messages_footer"))
                }
            }
            if host.supportsBlocks {
                Section {
                    Toggle(String(localized: "Also block \(target.name)", comment: "report_also_block"), isOn: $alsoBlock)
                } footer: {
                    if let problem {
                        Text(problem).foregroundStyle(TaoUIColor.destructive)
                    }
                }
            } else if let problem {
                Section { Text(problem).foregroundStyle(TaoUIColor.destructive) }
            }
        }
        .formStyle(.grouped)
        .onAppear { candidates = host.reportCandidates(for: target) }
    }

    private var sendButton: some View {
        Button {
            send()
        } label: {
            if isSending {
                ProgressView().controlSize(.small)
            } else {
                Text(String(localized: "Send Report", comment: "report_send"))
            }
        }
        .disabled(reason == nil || isSending)
    }

    private func send() {
        guard let reason, !isSending else { return }
        isSending = true
        problem = nil
        let ids = candidates.map(\.id).filter { checked.contains($0) }
        Task { @MainActor in
            let failure = await host.sendReport(target, reason: reason, comment: comment, messageIDs: ids,
                                                alsoBlock: alsoBlock && host.supportsBlocks)
            isSending = false
            if let failure { problem = failure } else { dismiss() }
        }
    }
}

// MARK: - Devices (client-ui.md §4.22.5)

/// Devices as a screen of its own (iOS: Settings › Privacy & Security › Devices).
struct TaoDevicesList: View {
    let host: any TaoSecurityHost

    var body: some View {
        Form {
            TaoDevicesSections(host: host)
        }
        .formStyle(.grouped)
        #if os(iOS)
        .refreshable { _ = await host.loadDevices() }
        #endif
    }
}

/// The sections of Devices, for a form of the caller's (the Mac's Settings › Account).
struct TaoDevicesSections: View {
    let host: any TaoSecurityHost
    @State private var confirming: TaoDeviceEntry?
    @State private var confirmingReissue = false
    @State private var problem: String?

    var body: some View {
        Group {
            let devices = host.devicesList?.devices ?? []
            if let own = devices.first(where: \.isThisDevice) {
                Section(String(localized: "This device", comment: "devices_this")) {
                    LabeledContent(own.name) {
                        Text(String(localized: "This device", comment: "devices_this")).foregroundStyle(.secondary)
                    }
                }
            }
            let others = devices.filter { !$0.isThisDevice }
            if !others.isEmpty {
                Section(String(localized: "Other Devices", comment: "devices_others")) {
                    ForEach(others) { device in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                if device.wipe != nil {
                                    Text(String(localized: "Erasing — waiting for the device to come online", comment: "devices_erasing"))
                                        .font(.caption)
                                        .foregroundStyle(TaoUIColor.warning)
                                } else if let seen = device.lastSeenAt {
                                    Text(String(localized: "Last active \(Self.relative(seen))", comment: "devices_last_seen"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if device.wipe == nil {
                                Button(String(localized: "Erase…", comment: "devices_erase"), role: .destructive) {
                                    confirming = device
                                }
                                #if os(iOS)
                                .buttonStyle(.borderless)
                                #endif
                            }
                        }
                    }
                }
            }
            let wiped = host.devicesList?.wiped ?? []
            if !wiped.isEmpty {
                Section(String(localized: "Erased", comment: "devices_erased_header")) {
                    ForEach(wiped) { device in
                        LabeledContent(device.name) {
                            Text(String(localized: "Erased \(Self.day(device.acknowledgedAt ?? device.orderedAt ?? 0))", comment: "devices_erased"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                if host.supportsKeyRotation {
                    Button(String(localized: "Reissue Keys…", comment: "keys_reissue"), role: .destructive) {
                        confirmingReissue = true
                    }
                    #if os(iOS)
                    .buttonStyle(.borderless)
                    #endif
                }
            } footer: {
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                    Text(String(localized: "Lost a device? Erase it here: TaoS on it erases the account, messages and files the next time it goes online.", comment: "devices_footer"))
                    if host.supportsKeyRotation {
                        Text(String(localized: "If a device or a transfer code may be in the wrong hands, erase that device and reissue the keys: your other devices get new ones, and whatever still holds the old keys loses the account.", comment: "keys_reissue_footer"))
                    }
                    if let problem { Text(problem).foregroundStyle(TaoUIColor.destructive) }
                }
            }
        }
        .task { problem = await host.loadDevices() }
        .taoOwnerCheckWarning(host.ownerCheck, for: [.eraseDevice, .reissueKeys])
        .alert(
            String(localized: "Reissue the account's keys?", comment: "keys_reissue_confirm_title"),
            isPresented: $confirmingReissue
        ) {
            Button(String(localized: "Reissue", comment: "keys_reissue_button"), role: .destructive) {
                Task { @MainActor in problem = await host.reissueKeysByOwner() }
            }
            Button(String(localized: "Cancel", comment: "Cancel"), role: .cancel) {}
        } message: {
            let recipients = host.keyRecipients(erasing: nil)
            let names = recipients.reached.joined(separator: ", ")
            Text(String(localized: "The new keys go to: \(names). Any other device keeps only the old keys and can no longer use the account. Contacts take the new keys without a notice.", comment: "keys_reissue_confirm_body")
                + Self.leftBehind(recipients.leftBehind))
        }
        .alert(
            String(localized: "Erase “\(confirming?.name ?? "")”?", comment: "devices_erase_confirm_title"),
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { device in
            Button(String(localized: "Erase", comment: "devices_erase_button"), role: .destructive) {
                Task { @MainActor in problem = await host.eraseDevice(device) }
            }
            Button(String(localized: "Cancel", comment: "Cancel"), role: .cancel) {}
        } message: { device in
            Text(String(localized: "Everything TaoS keeps on that device — the account, messages and files — will be erased as soon as it is online. This can't be undone.", comment: "devices_erase_confirm_body")
                + "\n\n" + String(localized: "Only this account is erased there. Other accounts on that device stay.", comment: "erase_one_account_note")
                // docs/client.md "Key rotation": erasing reissues the keys at once.
                + (host.supportsKeyRotation ? Self.leftBehind(host.keyRecipients(erasing: device).leftBehind) : ""))
        }
    }

    /// The paragraph a confirmation gains when a reissue would leave devices without the keys.
    static func leftBehind(_ names: [String]) -> String {
        guard !names.isEmpty else { return "" }
        let list = names.joined(separator: ", ")
        return "\n\n" + String(localized: "The account's keys will change. These devices won't get the new ones and will have to be connected again: \(list).", comment: "keys_left_behind")
    }

    static func relative(_ milliseconds: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000).formatted(.relative(presentation: .named))
    }

    static func day(_ milliseconds: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000).formatted(.dateTime.day().month())
    }
}

// MARK: - Blocked (client-ui.md §4.22.4)

struct TaoBlockedList: View {
    let host: any TaoSecurityHost

    var body: some View {
        Form {
            TaoBlockedSections(host: host)
        }
        .formStyle(.grouped)
    }
}

/// The rows of the Blocked list, for a form of the caller's.
struct TaoBlockedSections: View {
    let host: any TaoSecurityHost

    var body: some View {
        Group {
            let entries = host.blockedEntries
            if entries.isEmpty {
                Text(String(localized: "Nobody is blocked.", comment: "blocked_list_empty"))
                    .foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(entries) { entry in
                        HStack {
                            Text(entry.name)
                            Spacer()
                            Button(TaoSecurityStrings.unblockButton) {
                                Task { await host.setBlocked(entry.accountID, false) }
                            }
                            #if os(iOS)
                            .buttonStyle(.borderless)
                            #endif
                        }
                        #if os(iOS)
                        .swipeActions {
                            Button(TaoSecurityStrings.unblockButton) {
                                Task { await host.setBlocked(entry.accountID, false) }
                            }
                        }
                        #endif
                    }
                }
            }
        }
        .task { await host.refreshBlocks() }
    }
}

// MARK: - The erased screen (client-ui.md §4.22.5)

struct TaoWipedContent: View {
    let marker: TaoWipe.Marker

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            Image(systemName: "xmark.shield")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "This device was erased", comment: "wiped_title"))
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(marker.byKeys
                 ? String(localized: "The account's keys were reissued on another device, and this device did not get the new ones. The account, its messages and files are no longer here.", comment: "wiped_body_keys")
                 : marker.byAccount
                 ? String(localized: "TaoS on this device was erased from another device of your account. The account, its messages and files are no longer here.", comment: "wiped_body_account")
                 : String(localized: "The server's administrator erased TaoS on this device. The account, its messages and files are no longer here.", comment: "wiped_body_admin"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(localized: "To use TaoS here again, transfer your account from another device or use a new invitation.", comment: "wiped_next"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    static var continueTitle: String { String(localized: "Continue", comment: "wiped_continue") }
}

// MARK: - Unreadable keys (docs/client.md "Account spaces", "When an identity is missing")

enum TaoDamagedSpace {
    static var title: String {
        String(localized: "This account's keys can't be read on this device.", comment: "space_damaged: nothing was erased, nothing is saved")
    }
}

/// This device holds an account's data without its keys, and other records say the account should be
/// here: nothing was touched, and the person decides (client-ui.md §4.22.16).
struct TaoDamagedSpaceContent: View {
    let remove: () -> Void
    @State private var isConfirming = false

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            Image(systemName: "key.slash")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(TaoDamagedSpace.title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(localized: "Nothing was changed. Restart the device and open TaoS again. If that does not help, remove the account here and transfer it from another device.", comment: "space_damaged: what to do"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(String(localized: "Remove Account from This Device…", comment: "space_damaged: erases the local data"), role: .destructive) {
                isConfirming = true
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .confirmationDialog(
            String(localized: "Remove the account and its messages from this device?", comment: "space_damaged: the question before the erase"),
            isPresented: $isConfirming, titleVisibility: .visible
        ) {
            Button(String(localized: "Remove", comment: "space_damaged: confirms the erase"), role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(String(localized: "What only this device holds, such as drafts and unsent messages, is lost. The server keeps the account.", comment: "space_damaged: what the erase costs"))
        }
    }
}

// MARK: - A blocked contact's chat (client-ui.md §4.22.4)

/// The composer's place in the chat of a contact this account blocks: `blocked_composer` and a
/// bordered **Unblock**.
struct TaoBlockedComposerBar: View {
    let host: any TaoSecurityHost
    let accountID: String
    let name: String

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[3]) {
            Label {
                Text(TaoSecurityStrings.blockedComposer(name))
            } icon: {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            Button(TaoSecurityStrings.unblockButton) {
                Task { await host.setBlocked(accountID, false) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.vertical, TaoUIMetrics.space[4])
        .background(TaoUIColor.chatBackground)
        .accessibilityIdentifier("blocked-composer")
    }
}

// MARK: - Frozen accounts (client-ui.md §4.22.7)

/// The frozen notice's state: `frozen_at` when the check gave it, whether Check Again is asking, and
/// whether the last answer it asked for was still `frozen: true`.
struct TaoFrozenNotice: Equatable {
    var frozenAt: Int?
    var isChecking = false
    var stillFrozen = false
}

/// The frozen notice, with the erased screen's layout: `pause.circle`, `frozen_title`, `frozen_body`,
/// `frozen_since` when the date is known and a bordered **Check Again** with its spinner and
/// `frozen_still`. Each app fills its whole window with it.
struct TaoFrozenContent: View {
    let notice: TaoFrozenNotice
    let check: () -> Void

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            Image(systemName: "pause.circle")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "Your account was switched off by the server's administrator", comment: "frozen_title"))
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(localized: "Your messages and files are kept, but you can't send or receive anything. TaoS checks from time to time and opens again as soon as the administrator switches the account back on.", comment: "frozen_body"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let since = TaoFreeze.sinceText(notice.frozenAt) {
                Text(String(localized: "Switched off \(since)", comment: "frozen_since"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: TaoUIMetrics.space[3]) {
                Button(action: check) {
                    ZStack {
                        Text(String(localized: "Check Again", comment: "frozen_check"))
                            .opacity(notice.isChecking ? 0 : 1)
                        if notice.isChecking {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(notice.isChecking)
                .accessibilityIdentifier("frozen-check")
                if notice.stillFrozen, !notice.isChecking {
                    Text(String(localized: "The account is still switched off.", comment: "frozen_still"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.top, TaoUIMetrics.space[4])
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("frozen-notice")
    }
}

// MARK: - Left out of a key rotation (client-ui.md §4.22.8)

/// The texts of a contact's keys in a chat (docs/client.md "Key pinning and the safety code", "Key rotation").
enum TaoKeyPinText {
    static func reissued(_ name: String) -> String {
        String(localized: "\(name) reissued their keys. Compare the safety code again to mark them verified.", comment: "key_reissued_footnote")
    }
    static var reissuedOK: String { String(localized: "OK", comment: "key_reissued_ok") }
    static func unsignedFootnote(_ name: String) -> String {
        String(localized: "\(name) has no signed key yet. Sending is paused until you compare the safety code or accept the key.", comment: "key_unsigned_footnote")
    }
    static func unsignedToast(_ name: String) -> String {
        String(localized: "\(name) has no signed key yet.", comment: "key_unsigned_toast")
    }
    static var acceptKey: String { String(localized: "Accept Key", comment: "key_unsigned_accept") }
}

/// The screen of a device another device left out of a key rotation: what happened, and the two
/// answers — erase this device (it was the person), or what to do when it was not. Each app fills
/// its whole window with it, as with the frozen notice.
struct TaoKeysLeftOutContent: View {
    let notice: TaoKeysLeftOutNotice
    let erase: () -> Void
    let notMe: () -> Void
    /// client-ui.md §4.22.13, an unconfirmed order: Erase This Device / Remove from This Device, and Keep.
    var confirmOrder: () -> Void = {}
    var keep: () -> Void = {}

    var body: some View {
        switch notice.kind {
        case .leftOut:
            leftOut
        case .unconfirmedWipe(let by):
            unconfirmedOrder(
                title: String(localized: "The server asks to erase this device", comment: "order_unconfirmed_wipe_title"),
                text: String(localized: "The order is signed neither by your account nor by the server's administrator. Nothing was erased: your keys and messages stay on this device, and TaoS has stopped talking to the server for this account.", comment: "order_unconfirmed_wipe_body"),
                names: by == "account"
                    ? String(localized: "The server names another of your devices.", comment: "order_unconfirmed_by_account")
                    : String(localized: "The server names its administrator.", comment: "order_unconfirmed_by_admin"),
                action: String(localized: "Erase This Device", comment: "order_unconfirmed_erase")
            )
        case .unconfirmedDeletion:
            unconfirmedOrder(
                title: String(localized: "The server says this account was deleted", comment: "order_unconfirmed_delete_title"),
                text: String(localized: "The server gives no deletion signed by your account or by the server's administrator. Nothing was removed: your keys and messages stay on this device, and TaoS has stopped talking to the server for this account.", comment: "order_unconfirmed_delete_body"),
                names: nil,
                action: String(localized: "Remove from This Device", comment: "order_unconfirmed_remove")
            )
        }
    }

    private func unconfirmedOrder(title: String, text: String, names: String?, action: String) -> some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            Image(systemName: "exclamationmark.shield")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let names {
                Text(names)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: TaoUIMetrics.space[3]) {
                Button(role: .destructive, action: confirmOrder) {
                    Text(action)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("order-unconfirmed-erase")
                Button(action: keep) {
                    Text(String(localized: "Keep", comment: "order_unconfirmed_keep"))
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("order-unconfirmed-keep")
            }
            .padding(.top, TaoUIMetrics.space[4])
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("order-unconfirmed")
    }

    private var leftOut: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            Image(systemName: "key.slash")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "This account's keys were reissued on another device", comment: "keys_left_out_title"))
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(localized: "This device did not get the new keys, so it has stopped connecting. Its messages and keys stay here until you choose.", comment: "keys_left_out_body"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: TaoUIMetrics.space[3]) {
                Button(role: .destructive, action: erase) {
                    Text(String(localized: "It was me — erase this device", comment: "keys_left_out_erase"))
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("keys-left-out-erase")
                Button(action: notMe) {
                    Text(String(localized: "It wasn't me", comment: "keys_left_out_not_me"))
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(notice.showsNotMe)
                .accessibilityIdentifier("keys-left-out-not-me")
                if notice.showsNotMe {
                    Text(String(localized: "Someone else may have this account. On another device of yours that still works, reissue the keys again (Settings › Devices › Reissue Keys…) and erase the devices you don't recognise. If you have no other device, contact this server's administrator.", comment: "keys_left_out_not_me_body"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("keys-left-out-not-me-body")
                }
            }
            .padding(.top, TaoUIMetrics.space[4])
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("keys-left-out")
    }
}

/// docs/client.md "Device request keys": another installation bound this device's id first. What
/// happened, and the one way on — a new id for this device. Each app fills its whole window with it,
/// as with the keys-left-out screen.
struct TaoDeviceKeyBoundContent: View {
    let notice: TaoDeviceKeyBoundNotice
    let move: () -> Void

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            Image(systemName: "exclamationmark.shield")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "This device's ID is taken by another installation", comment: "device_key_bound_title"))
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(localized: "Another installation of TaoS registered this device's ID on the server first. If it isn't yours, someone may have this account's keys. Move this device to a new ID, then erase the old one in Settings › Devices; that reissues the keys.", comment: "device_key_bound_body"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: TaoUIMetrics.space[3]) {
                Button(action: move) {
                    Text(String(localized: "Move to a New ID", comment: "device_key_bound_move"))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(notice.isMoving)
                .accessibilityIdentifier("device-key-bound-move")
                if notice.isMoving {
                    ProgressView()
                        .controlSize(.small)
                }
                if let failure = notice.failure {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("device-key-bound-failure")
                }
            }
            .padding(.top, TaoUIMetrics.space[4])
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("device-key-bound")
    }
}

/// The chat's note after a contact reissued its keys along its chain (docs/client.md "Key
/// rotation"): over the timeline until **OK** or a new comparison of the safety code.
struct TaoKeysReissuedBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: TaoUIMetrics.space[3]) {
            Label {
                Text(text)
            } icon: {
                Image(systemName: "key.horizontal")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(TaoKeyPinText.reissuedOK, action: dismiss)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.vertical, TaoUIMetrics.space[3])
        .background(TaoUIColor.chatBackground)
        .accessibilityIdentifier("keys-reissued-banner")
    }
}

/// `frozen_contact_badge` as a small grey capsule after a frozen contact's name.
struct TaoFrozenBadge: View {
    var body: some View {
        Text(TaoSecurityStrings.frozenBadge)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.15), in: Capsule())
            .accessibilityIdentifier("frozen-badge")
    }
}

/// The composer's place in a frozen contact's chat: `frozen_composer`, and no button — only the
/// admin can switch the account back on.
struct TaoFrozenComposerBar: View {
    var body: some View {
        Label {
            Text(TaoSecurityStrings.frozenComposer)
        } icon: {
            Image(systemName: "pause.circle")
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.vertical, TaoUIMetrics.space[5])
        .background(TaoUIColor.chatBackground)
        .accessibilityIdentifier("frozen-composer")
    }
}
