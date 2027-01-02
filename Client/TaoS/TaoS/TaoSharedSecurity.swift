//
//  TaoSharedSecurity.swift
//  TaoS
//
//  Shared security block for both macOS (`TaoClientModel`) and iOS (`TaoIOSModel`):
//  `leavingIfDeleted`, server address following (`public_url`), remote wipe, frozen accounts,
//  devices list & erase, key rotation, blocking, and reporting.
//

import Foundation
import os

/// What `uploadPushTokenIfPossible` and `registerVoipToken` sent, and for whom.
struct TaoTokenUpload<Payload: Equatable>: Equatable {
    var accountID: String
    var deviceID: String
    var serverURL: String
    var payload: Payload
}

/// Shared security surface that both `TaoClientModel` and `TaoIOSModel` conform to.
@MainActor
protocol TaoSharedSecurityModel: TaoSecurityHost {
    associatedtype Contact: TaoSharedContact
    associatedtype Message: TaoSharedMessage
    associatedtype ContactRequest: TaoSharedContactRequest

    static var deviceDisplayKind: String { get }

    var isHermeticLaunch: Bool { get }
    var account: TaoAccount? { get set }
    var calls: TaoCallEngine { get }
    var serverURL: String { get set }
    var deviceID: String { get set }
    var status: String { get set }
    var contacts: [Contact] { get }
    var messagesByContact: [String: [Message]] { get set }
    var serverClient: TaoServerClient { get }
    var fileVault: TaoFileVaultController { get }

    var serverCapabilities: Set<String> { get set }
    var publicURLChecks: Set<String> { get set }
    var leftAccount: TaoLeftAccount? { get set }
    var wipeMarker: TaoWipe.Marker? { get set }
    /// docs/client.md "Account spaces": data of an account without its keys, and other records that say
    /// the account should be here. Nothing is saved until the person decides.
    var isSpaceDamaged: Bool { get set }
    /// The space was erased: what the launch held back may be written again.
    func didRemoveDamagedSpace()
    var isDeletingAccount: Bool { get set }
    var frozenNotice: TaoFrozenNotice? { get set }
    /// docs/client.md "Key rotation": another device reissued the keys and left this one out.
    var keysLeftOutNotice: TaoKeysLeftOutNotice? { get set }
    /// docs/client.md "Device request keys": another installation bound this device's id first.
    var deviceKeyBoundNotice: TaoDeviceKeyBoundNotice? { get set }
    /// The label `POST /v1/devices` gives this device.
    var deviceRegistrationLabel: String { get }
    var frozenContactIDs: Set<String> { get set }
    var freezeWatchTask: Task<Void, Never>? { get set }
    var freezeEpoch: Int { get set }
    var startupSyncTask: Task<Void, Never>? { get set }
    var inboxPollTask: Task<Int, any Error>? { get set }
    var keyPackageTask: Task<Void, Error>? { get set }
    var lastDueReissue: Date? { get set }
    var blockedAccountIDs: Set<String> { get set }
    var devicesList: TaoDevicesPayload? { get set }
    var reportTarget: TaoReportTarget? { get set }
    /// docs/client.md "Signed orders": the server admin this device pinned (groups and We), whose
    /// signature an admin order needs.
    var pinnedServerAdminAccountID: String? { get }
    /// When `key_rotated_unproven` was last said (at most once a minute).
    var lastUnprovenKeyRotation: Date? { get set }
    /// The daily re-check while an unconfirmed order stands.
    var orderWatchTask: Task<Void, Never>? { get set }

    func didReadServerInfo(_ info: ServerInfoPayload)
    /// docs/client.md "Muted chats": a chat was muted or unmuted, here or on another device (the
    /// phone rewrites the notification extension's list).
    func mutesDidChange()
    /// `GET /v1/devices` answered (docs/client.md "App lock": the phone takes its exemption from it).
    func didLoadDevices(_ list: TaoDevicesPayload)
    func didFinishWipeInMemory(by: String)
    func didAdoptIdentity(_ next: TaoAccount)
    func leaveDeletedAccount(_ accountID: String, reason: TaoLeftAccount)
    func markClientOffline()
    /// The name this account goes by: its profile's, else its short id.
    var accountName: String { get }
    /// The outbox and the history load stop with the rest (`TaoSharedMessagingEngineModel`).
    func stopMessagingWork()
    func startClientSession() async
    func saveSnapshot()
    func persistSnapshot(synchronously: Bool)
    func signedRequest<T: Decodable>(method: String, path: String, body: Data, query: String) async throws -> T
    func signedJSON<T: Decodable, U: Encodable>(method: String, path: String, payload: U) async throws -> T
    func signingKey(for accountID: String) async -> String?
    func declineContactRequest(_ request: ContactRequest) async
    func dropContactRequest(_ accountID: String)
    func reportShared(_ message: String, kind: TaoSharedFeedbackKind, contactID: String?)
}

extension TaoSharedSecurityModel {
    func didReadServerInfo(_ info: ServerInfoPayload) {}
    func mutesDidChange() {}
    func didLoadDevices(_ list: TaoDevicesPayload) {}

    func reportShared(_ message: String, kind: TaoSharedFeedbackKind) {
        reportShared(message, kind: kind, contactID: nil)
    }

    func signedRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        try await signedRequest(method: method, path: path, body: body, query: "")
    }

    // MARK: Capabilities

    var supportsBlocks: Bool { serverCapabilities.contains(TaoServerClient.blocksCapability) }
    var supportsReports: Bool { serverCapabilities.contains(TaoServerClient.reportsCapability) }
    var supportsDeviceWipe: Bool { serverCapabilities.contains(TaoServerClient.deviceWipeCapability) }
    var supportsAccountFreeze: Bool { serverCapabilities.contains(TaoFreeze.capability) }
    var supportsKeyRotation: Bool { serverCapabilities.contains(TaoServerClient.keyRotationCapability) }
    /// docs/client.md "Device request keys": the broker takes certificates v2 and binds request keys.
    var supportsDeviceKeysV2: Bool { serverCapabilities.contains(TaoRequestClock.deviceKeysV2Capability) }
    /// docs/client.md "Key pinning and the safety code", step 2: first keys need a signed bundle.
    var requiresKeyBundle: Bool { serverCapabilities.contains(TaoKeyPinning.bundleCapability) }
    /// docs/client.md "We's signed member list": nothing is sealed in We before a signed list applies.
    var requiresSignedWeList: Bool { serverCapabilities.contains(TaoWeSigned.capability) }

    // MARK: Signed request lifecycle guards

    /// docs/client.md "Key rotation": a `401 key_rotated` means another device reissued the keys:
    /// this device takes its package and sends the request again, once, with the new keys — when the
    /// broker's chain proves it ("Signed orders"; a broker without `signed-orders` sends none).
    func leavingIfDeleted<T>(_ request: () async throws -> T) async throws -> T {
        do {
            return try await leavingIfDeletedOnce(request)
        } catch TaoClientError.keyRotated(let refusal) {
            // docs/client.md "Device request keys": a generation this device already holds means only
            // its certificate is stale; it recertifies with the keys it has, which needs no proof.
            if !certificateOnlyStale(refusal) {
                guard keyRotationProven(refusal) else {
                    noteUnprovenKeyRotation()
                    throw TaoClientError.keyRotated(refusal)
                }
            }
            try await takeReissuedKeys(generation: refusal.generation)
            return try await leavingIfDeletedOnce(request)
        }
    }

    /// A 410 on a request this account signed: the account was deleted elsewhere — from another
    /// device or by the server admin. This device leaves it only on a signed statement, else it stops
    /// and asks (docs/client.md "Deleting the account", "Signed orders"). A `403 device_wiped` the
    /// same with the wipe order. The caller still sees the error.
    func leavingIfDeletedOnce<T>(_ request: () async throws -> T) async throws -> T {
        let signer = account?.accountID
        do {
            return try await request()
        } catch TaoClientError.accountDeleted(let proof) {
            if let signer { followDeletion(of: signer, proof: proof) }
            throw TaoClientError.accountDeleted(proof)
        } catch TaoClientError.deviceWiped(let refusal) {
            // docs/client.md "Remote wipe": a 403 device_wiped from any request.
            if signer != nil, account?.accountID == signer { followWipe(refusal) }
            throw TaoClientError.deviceWiped(refusal)
        } catch TaoClientError.deviceSignedOut {
            // docs/client.md "Signing out": the answer to this device's own sign-out was lost. Without
            // one asked for here the server's word erases nothing.
            if signer != nil, account?.accountID == signer, TaoSignOut.wasSent(scope.defaults) { finishSignOut() }
            throw TaoClientError.deviceSignedOut
        } catch TaoClientError.accountFrozen(let frozen) {
            // docs/client.md "Frozen accounts": this account (the notice) or the one it reached.
            if signer != nil, account?.accountID == signer { noteAccountFrozen(frozen) }
            throw TaoClientError.accountFrozen(frozen)
        }
    }

    // MARK: The server's address

    /// Startup step 1a: what the broker lists, and its `public_url` followed when it changed — after
    /// the new address answers `server-info` naming itself and a signed `GET /v1/accounts/{me}`.
    func readServerInfoAndFollowPublicURL() async {
        guard !isHermeticLaunch, let account else { return }
        let owner = account.accountID
        let server = serverURL
        guard let info = try? await serverClient.serverInfo(),
              self.account?.accountID == owner,
              serverURL == server else { return }
        serverCapabilities = Set(info.capabilities ?? [])
        noteMuteSupport(serverCapabilities)
        didReadServerInfo(info)
        guard case .check(let next) = TaoPublicURLFollow.decide(stored: server, publicURL: info.publicURL),
              !publicURLChecks.contains(next) else { return }
        publicURLChecks.insert(next)
        let confirmed = await TaoPublicURLFollow.confirm(next, account: account, deviceID: deviceID, scope: scope)
        guard self.account?.accountID == owner, serverURL == server else { return }
        guard confirmed else {
            status = "The server names \(next) as its address, which did not answer as this server; staying on \(server)."
            return
        }
        followServer(to: next)
    }

    /// Steps 3 and 4: the local state keyed by the address moves, then the address is stored.
    func followServer(to next: String) {
        guard let owner = account?.accountID, let target = TaoServerAddress.normalized(next) else { return }
        TaoServerMove.moveLocalState(from: serverURL, to: target, accountID: owner, deviceID: deviceID,
                                     vaultIDs: fileVault.configuration.map { [$0.accountID] } ?? [],
                                     appSupport: scope.layout.root, store: scope.store)
        serverURL = target
        persistSnapshot(synchronously: true)
        status = String(localized: "Server moved to \(TaoServerAddress.displayHost(target)).", comment: "server_moved")
    }

    // MARK: Remote wipe

    /// A `403 device_wiped` while running: sign the acknowledgement, leave the account in memory,
    /// shred the keys, erase everything, write the marker, then send. Hermetic launches never wipe.
    func wipeThisDevice(by: String) {
        guard !scope.isHermetic, wipeMarker == nil else { return }
        let scope = scope
        // What names the account, before it is gone.
        let title = spaceTitle
        let notifications = TaoSpaceNotifications(scope), keepingOthers = scope.mayHaveOtherAccounts()
        // docs/client.md "Several accounts": the order is for this account; another one here keeps all
        // it has, and the space is then nobody's.
        let host = accountsHost, retires = host?.retires(self) == true
        if retires { scope.retire() }
        let acknowledgement = account.flatMap { TaoWipe.acknowledgement(account: $0, deviceID: deviceID, serverURL: serverURL, clock: scope.clock) }
        // A wipe outranks a freeze (docs/protocol.md "Frozen accounts") and ends a left-out question.
        clearFrozenState()
        TaoKeysLeftOut.clearFlag(scope.sharedDefaults)
        keysLeftOutNotice = nil
        if let owner = account?.accountID {
            isDeletingAccount = false
            leaveDeletedAccount(owner, reason: .deletedElsewhere)
        }
        let send = TaoWipeSteps(
            signAcknowledgement: { acknowledgement },
            shredKeys: { scope.shredKeys(keepingOthers: keepingOthers) },
            eraseEverything: { TaoDeviceErase.eraseEverything(scope: scope, keepingOthers: keepingOthers, notifications: notifications) },
            writeMarker: { scope.finishErase(by: by, title: title, keepingOthers: keepingOthers) },
            sendAcknowledgement: { await TaoWipe.send($0) }
        ).run()
        didFinishWipeInMemory(by: by)
        if retires {
            host?.didLeave(self, notice: nil)
            host?.tellErased()
        }
        // The acknowledgement goes once WebKit has removed the Mini Apps' storage too.
        Task { @MainActor in
            await TaoDeviceErase.websiteDataRemoved()
            await send()
        }
    }

    /// Clears the wipe marker without preparing a fresh store key.
    func clearWipeMarker() {
        guard wipeMarker != nil || TaoWipe.readMarker(scope.sharedDefaults) != nil else { return }
        if !isHermeticLaunch { TaoWipe.clearMarker(scope.sharedDefaults) }
        wipeMarker = nil
    }

    /// The erased screen's Continue: the marker goes and the first run follows.
    func continueAfterWipe() {
        if !isHermeticLaunch {
            TaoWipe.clearMarker(scope.sharedDefaults)
            // The wipe erased the store key; the next account needs one to keep anything.
            _ = try? scope.store.prepareKey()
        }
        wipeMarker = nil
    }

    // MARK: Account spaces (docs/client.md "Account spaces")

    /// The accounts of this device, when this model is one of them.
    var accountsHost: TaoAccountsHost? {
        TaoAccountsHost.current.flatMap { host in host.running.contains { $0 === self } ? host : nil }
    }

    /// What this account is called here.
    var spaceTitle: String {
        guard let host = accountsHost, let model = host.running.first(where: { $0 === self }) else { return scope.title ?? "" }
        return host.title(of: model)
    }

    /// The account was deleted, here or elsewhere: its space is erased with it, unless it is the last
    /// one's `primary`, which goes on with the first run.
    func leaveAccount(_ owner: String, reason: TaoLeftAccount, notice: String) {
        guard account?.accountID == owner, !(reason == .deletedElsewhere && isDeletingAccount) else { return }
        guard !scope.isHermetic, let host = accountsHost, host.retires(self) else {
            leaveDeletedAccount(owner, reason: reason)
            return
        }
        // Retired first: the registry's entry is needed to tell which notifications were this account's.
        scope.retire()
        leaveDeletedAccount(owner, reason: reason)
        scope.erase()
        host.didLeave(self, notice: notice)
    }

    /// Every save names the account of this space for the extension and the registry.
    func recordSpace(owner: String) {
        scope.pushContext.save(TaoPushContext(serverURL: serverURL, accountID: owner, deviceID: deviceID,
                                              serverAdminAccountID: pinnedServerAdminAccountID))
        scope.record(serverURL: serverURL, accountID: owner, deviceID: deviceID, name: accountName)
        accountsHost?.didRecord(self)
    }

    /// The tag this space's pushes carry, for a broker that lists `push-tags`; nil otherwise, and when
    /// the registry cannot be written: an untagged push goes to the one space here.
    var pushTag: String? {
        guard serverCapabilities.contains(TaoServerClient.pushTagsCapability), let owner = account?.accountID else { return nil }
        return scope.record(serverURL: serverURL, accountID: owner, deviceID: deviceID)?.pushTag
    }

    /// The broker took this space's push token, with its tag or without: an untagged push is then asked
    /// about, or not.
    func notePushTagTaken(_ isTagged: Bool) { scope.registry.updateSpace(scope.slot) { $0.isTagged = isTagged } }

    /// A token as this device last sent it: another account, device id, server or tag sends it again.
    func tokenUpload<Payload>(_ payload: Payload) -> TaoTokenUpload<Payload> {
        TaoTokenUpload(accountID: account?.accountID ?? "", deviceID: deviceID, serverURL: serverURL, payload: payload)
    }

    /// The person gave the unreadable space up: it is erased like a wiped one, without a marker.
    func removeDamagedSpace() {
        guard isSpaceDamaged else { return }
        if let host = accountsHost, host.retires(self) {
            scope.erase()
            host.didLeave(self, notice: nil)
            return
        }
        let keepingOthers = scope.mayHaveOtherAccounts()
        scope.shredKeys(keepingOthers: keepingOthers)
        TaoDeviceErase.eraseEverything(scope: scope, keepingOthers: keepingOthers)
        _ = try? scope.store.prepareKey()
        isSpaceDamaged = false
        didRemoveDamagedSpace()
    }

    // MARK: Signed orders (docs/client.md "Signed orders", client-ui.md §4.22.13)

    /// What this device holds that an order is checked against.
    func orderHolder(_ account: TaoAccount) -> TaoSignedOrders.Holder {
        TaoSignedOrders.holder(account: account, deviceID: deviceID, pinnedAdmin: pinnedServerAdminAccountID, chains: scope.keyChains)
    }

    /// A `410`: leave the account on a statement it signed or the pinned admin signed; otherwise stop
    /// and ask.
    func followDeletion(of owner: String, proof: TaoDeletionProof) {
        guard let account, account.accountID == owner else { return }
        if let problem = TaoSignedOrders.deletionStatementProblem(proof.statement, signer: proof.signer, holder: orderHolder(account)) {
            TaoSignedOrders.log.notice("account deletion not confirmed: \(problem, privacy: .public)")
            noteUnconfirmedOrder(.unconfirmedDeletion)
            return
        }
        clearUnconfirmedOrder()
        leaveAccount(owner, reason: .deletedElsewhere, notice: TaoLeftAccount.deletedElsewhere.notice)
    }

    /// A `403 device_wiped`: erase on an order the account or the pinned admin signed; otherwise stop
    /// and ask.
    func followWipe(_ refusal: TaoWipeRefusal) {
        guard let account else { return }
        if let problem = TaoSignedOrders.wipeOrderProblem(refusal.order, signer: refusal.signer, holder: orderHolder(account)) {
            TaoSignedOrders.log.notice("wipe not confirmed: \(problem, privacy: .public)")
            noteUnconfirmedOrder(.unconfirmedWipe(by: refusal.by))
            return
        }
        wipeThisDevice(by: refusal.order?.orderedBy ?? refusal.by)
    }

    /// The broker refuses this account but gives no order this device can check: everything stops as
    /// for a freeze, nothing is erased, and the screen asks (the keys-left-out screen with this kind).
    func noteUnconfirmedOrder(_ kind: TaoKeysLeftOut.Kind, at now: Date = Date()) {
        guard let owner = account?.accountID else { return }
        let isNew = keysLeftOutNotice?.kind != kind
        if isNew { keysLeftOutNotice = TaoKeysLeftOutNotice(at: Int(now.timeIntervalSince1970 * 1000), kind: kind) }
        freezeEpoch += 1
        startupSyncTask?.cancel(); startupSyncTask = nil
        inboxPollTask?.cancel()
        stopMessagingWork()
        markClientOffline()
        status = keysLeftOutNotice?.isKept == true ? TaoSecurityStrings.orderUnconfirmedStatus : ""
        guard !isHermeticLaunch else { return }
        TaoKeysLeftOut.writeFlag(TaoKeysLeftOut.Flag(accountID: owner, at: keysLeftOutNotice?.at ?? 0, kind: kind), scope.sharedDefaults)
        if isNew || orderWatchTask == nil { startOrderWatch() }
    }

    /// The screen's Erase This Device / Remove from This Device: the owner check, then what a signed
    /// order would have done.
    func confirmUnconfirmedOrder() async {
        guard let notice = keysLeftOutNotice, let owner = account?.accountID else { return }
        switch notice.kind {
        case .leftOut:
            return
        case .unconfirmedWipe(let by):
            guard await ownerCheck.confirm(.eraseThisDevice), keysLeftOutNotice?.kind == notice.kind else { return }
            guard !isHermeticLaunch else {
                keysLeftOutNotice = nil
                return
            }
            orderWatchTask?.cancel(); orderWatchTask = nil
            wipeThisDevice(by: by)
        case .unconfirmedDeletion:
            guard await ownerCheck.confirm(.deleteAccount), keysLeftOutNotice?.kind == notice.kind,
                  account?.accountID == owner else { return }
            clearUnconfirmedOrder()
            leaveAccount(owner, reason: .deletedElsewhere, notice: TaoLeftAccount.deletedElsewhere.notice)
        }
    }

    /// Keep: the screen goes until the next launch; the account stays stopped.
    func keepUnconfirmedOrder() {
        guard keysLeftOutNotice?.kind.isUnconfirmedOrder == true else { return }
        keysLeftOutNotice?.isKept = true
        status = TaoSecurityStrings.orderUnconfirmedStatus
    }

    /// The question and its flag go (the order was followed, or the broker lifted the refusal).
    func clearUnconfirmedOrder() {
        orderWatchTask?.cancel(); orderWatchTask = nil
        guard keysLeftOutNotice?.kind.isUnconfirmedOrder == true else { return }
        keysLeftOutNotice = nil
        if !isHermeticLaunch { TaoKeysLeftOut.clearOrderFlag(scope.sharedDefaults) }
    }

    /// At launch and once a day while the question stands: one signed request. A signed order that
    /// arrived meanwhile is followed (`leavingIfDeletedOnce`); an answer means the broker lifted the
    /// refusal, so the question goes and the account starts again.
    func startOrderWatch() {
        guard !isHermeticLaunch, keysLeftOutNotice?.kind.isUnconfirmedOrder == true else { return }
        orderWatchTask?.cancel()
        orderWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.keysLeftOutNotice?.kind.isUnconfirmedOrder == true else { return }
                await self.recheckUnconfirmedOrder()
                try? await Task.sleep(for: .seconds(TaoSignedOrders.recheckInterval))
            }
        }
    }

    func recheckUnconfirmedOrder() async {
        guard !isHermeticLaunch, let account, keysLeftOutNotice?.kind.isUnconfirmedOrder == true else { return }
        let owner = account.accountID
        do {
            _ = try await leavingIfDeletedOnce {
                try await serverClient.devices(account: account, deviceID: deviceID)
            }
        } catch {
            return
        }
        guard self.account?.accountID == owner, keysLeftOutNotice?.kind.isUnconfirmedOrder == true else { return }
        let watch = orderWatchTask
        orderWatchTask = nil
        keysLeftOutNotice = nil
        TaoKeysLeftOut.clearOrderFlag(scope.sharedDefaults)
        status = ""
        Task { [weak self] in await self?.startClientSession() }
        watch?.cancel()
    }

    // MARK: key_rotated with a chain (docs/client.md "Signed orders")

    /// Whether a `401 key_rotated` is to be acted on: always from a broker without `signed-orders`;
    /// otherwise only when its chain proves a rotation past the keys this device holds.
    func keyRotationProven(_ refusal: TaoKeyRotatedRefusal) -> Bool {
        guard serverCapabilities.contains(TaoSignedOrders.capability) else { return true }
        guard let account, let chain = refusal.keyChain else { return false }
        let held = TaoSignedOrders.heldChain(known: scope.keyChains.chain(for: account.accountID),
                                             keyGeneration: account.keyGeneration, signingPublicKey: account.signingPublicKey)
        guard TaoSignedOrders.keyRotatedProven(accountID: account.accountID, signingPublicKey: account.signingPublicKey,
                                               keyGeneration: account.keyGeneration, heldChain: held, keyChain: chain) else {
            return false
        }
        scope.keyChains.register(account.accountID, chain)
        return true
    }

    /// docs/client.md "Device request keys": a `key_rotated` naming a generation this bound device
    /// already holds — its certificate is from before, its keys are not.
    func certificateOnlyStale(_ refusal: TaoKeyRotatedRefusal) -> Bool {
        guard let account, account.requestKey != nil else { return false }
        return refusal.generation > 0 && account.keyGeneration >= refusal.generation
    }

    /// Nothing changes; the status and the activity say so, at most once a minute.
    func noteUnprovenKeyRotation(at now: Date = Date()) {
        if let last = lastUnprovenKeyRotation, now.timeIntervalSince(last) < 60 { return }
        lastUnprovenKeyRotation = now
        reportShared(TaoSecurityStrings.keyRotatedUnproven, kind: .error)
    }

    // MARK: Frozen accounts (docs/client.md "Frozen accounts")

    /// Whether the server admin has switched this contact off, as far as this device knows.
    func isFrozenContact(_ accountID: String) -> Bool { frozenContactIDs.contains(accountID) }

    /// A `403 account_frozen` this account signed for: this account means the notice, any other id
    /// marks that contact until the next roster read.
    func noteAccountFrozen(_ frozenAccountID: String) {
        guard !isHermeticLaunch else { return }
        applyAccountFrozen(frozenAccountID, frozenAt: nil, persist: true)
    }

    func applyAccountFrozen(_ frozenAccountID: String, frozenAt: Int?, persist: Bool) {
        guard let owner = account?.accountID else { return }
        switch TaoFreeze.subject(of: frozenAccountID, ownAccountID: owner) {
        case .contact(let contactID):
            frozenContactIDs.insert(contactID)
        case .thisAccount:
            let isNew = frozenNotice == nil
            var notice = frozenNotice ?? TaoFrozenNotice()
            if let frozenAt { notice.frozenAt = frozenAt }
            frozenNotice = notice
            guard isNew else {
                if persist { TaoFreeze.writeFlag(TaoFreeze.Flag(accountID: owner, frozenAt: notice.frozenAt), scope.sharedDefaults) }
                return
            }
            // Everything stops: no sync, inbox loop, history paging, sends or retries. Nothing is
            // erased; the outbox keeps what it holds.
            freezeEpoch += 1
            startupSyncTask?.cancel(); startupSyncTask = nil
            inboxPollTask?.cancel()
            stopMessagingWork()
            calls.endForAccount()
            markClientOffline()
            status = ""
            guard persist else { return }
            TaoFreeze.writeFlag(TaoFreeze.Flag(accountID: owner, frozenAt: notice.frozenAt), scope.sharedDefaults)
            // Its first check brings the date for `frozen_since`.
            startFreezeWatch()
        }
    }

    /// While the notice is up: a check every 5 minutes (`TaoFreeze.checkInterval`).
    func startFreezeWatch() {
        guard !isHermeticLaunch, frozenNotice != nil else { return }
        freezeWatchTask?.cancel()
        freezeWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.frozenNotice != nil else { return }
                await self.checkFreeze(userInitiated: false)
                try? await Task.sleep(for: .seconds(TaoFreeze.checkInterval))
            }
        }
    }

    /// `GET /v1/accounts/me/freeze`: at launch while the flag is kept, in the foreground, every 5
    /// minutes and on Check Again (`frozen_still` when it is still `frozen: true`).
    func checkFreeze(userInitiated: Bool = false) async {
        guard !isHermeticLaunch, var notice = frozenNotice, !notice.isChecking,
              let account else { return }
        let owner = account.accountID
        notice.isChecking = true
        if userInitiated { notice.stillFrozen = false }
        frozenNotice = notice
        defer {
            if frozenNotice != nil { frozenNotice?.isChecking = false }
        }
        do {
            let state = try await leavingIfDeleted {
                guard let current = self.account else { throw TaoClientError.missingAccount }
                return try await serverClient.freezeState(account: current, deviceID: deviceID)
            }
            guard self.account?.accountID == owner, frozenNotice != nil else { return }
            if state.frozen {
                frozenNotice?.frozenAt = state.frozenAt ?? frozenNotice?.frozenAt
                if userInitiated { frozenNotice?.stillFrozen = true }
                TaoFreeze.writeFlag(TaoFreeze.Flag(accountID: owner, frozenAt: frozenNotice?.frozenAt), scope.sharedDefaults)
            } else {
                applyUnfrozen(restart: true)
            }
        } catch {
            // Offline, or a broker that does not answer yet: the notice stays and the next check asks
            // again. A 410 or a wipe has already been dealt with by `leavingIfDeleted`.
            if userInitiated, frozenNotice != nil { frozenNotice?.stillFrozen = true }
        }
    }

    /// `frozen: false`: the notice goes, the flag is cleared and the startup sequence runs again from
    /// step 1 — the inbox and history catch up and the outbox is sent.
    func applyUnfrozen(restart: Bool) {
        guard frozenNotice != nil else { return }
        clearFrozenState()
        guard restart, !isHermeticLaunch, account != nil else { return }
        status = ""
        Task { [weak self] in await self?.startClientSession() }
    }

    /// The notice and the flag go (a resume, a wipe, a deleted account).
    func clearFrozenState() {
        freezeWatchTask?.cancel(); freezeWatchTask = nil
        if frozenNotice != nil { frozenNotice = nil }
        if !isHermeticLaunch { TaoFreeze.clearFlag(scope.sharedDefaults) }
    }

    /// Startup step 4: the roster says who is frozen now; a mark it no longer gives goes.
    func applyRosterFrozenMarks(_ entries: [RosterContactPayload]) {
        let frozen = Set(entries.filter { $0.frozen == true }.map(\.accountID))
        if frozen != frozenContactIDs { frozenContactIDs = frozen }
    }

    /// `GET /v1/accounts/{id}` says whether the account is frozen now.
    func noteFrozenMark(_ publicAccount: AccountPublicPayload) {
        guard publicAccount.accountID != account?.accountID else { return }
        if publicAccount.frozen == true {
            frozenContactIDs.insert(publicAccount.accountID)
        } else if frozenContactIDs.contains(publicAccount.accountID) {
            frozenContactIDs.remove(publicAccount.accountID)
        }
    }

    /// Contact Info asks for the contact's state as it opens, so a freeze since the launch shows.
    func refreshFrozenMark(for accountID: String) async {
        guard !isHermeticLaunch, supportsAccountFreeze, accountID != account?.accountID,
              let segment = taoPathSegment(accountID) else { return }
        guard let publicAccount: AccountPublicPayload = try? await signedRequest(
            method: "GET", path: "/v1/accounts/\(segment)", body: Data()
        ), publicAccount.accountID == accountID else { return }
        noteFrozenMark(publicAccount)
    }

    /// `403 account_frozen` for the contact on a send: not delivered, out of the outbox for good.
    func markFrozenPeer(messageID: UUID) {
        for (chat, rows) in messagesByContact {
            guard let index = rows.firstIndex(where: { $0.id == messageID }) else { continue }
            messagesByContact[chat]?[index].deliveryState = .frozenPeer
            frozenContactIDs.insert(chat)
            status = TaoSecurityStrings.frozenPeer
            saveSnapshot()
            return
        }
    }

    // MARK: Devices

    func loadDevices() async -> String? {
        guard !isHermeticLaunch, account != nil else { return nil }
        do {
            devicesList = try await leavingIfDeleted {
                guard let account = self.account else { throw TaoClientError.missingAccount }
                return try await serverClient.devices(account: account, deviceID: deviceID)
            }
            if let account, scope.keyChains.register(account.accountID, devicesList?.keyChain) == .conflict {
                // docs/client.md "Retired keys", Chains: for the own account a second chain is an
                // Activity line, nothing else; the held chain stays.
                status = "The broker named a key chain for this account that does not continue the one this device holds; kept the held one."
            }
            if let devicesList { didLoadDevices(devicesList) }
            return nil
        } catch {
            return taoServerErrorText(error)
        }
    }

    func keyRecipients(erasing: TaoDeviceEntry?) -> (reached: [String], leftBehind: [String]) {
        TaoServerClient.keyRecipients(devicesList, account: account, erasing: erasing)
    }

    func eraseDevice(_ device: TaoDeviceEntry) async -> String? {
        // docs/client.md "Confirming the device's owner": the person holding this device confirms
        // right before another is erased (and its keys reissued below without asking again).
        guard account != nil, !device.isThisDevice, await ownerCheck.confirm(.eraseDevice) else { return nil }
        guard !isHermeticLaunch else { return nil }
        do {
            _ = try await leavingIfDeleted {
                guard let current = self.account else { throw TaoClientError.missingAccount }
                return try await serverClient.wipeDevice(device.deviceID, account: current, deviceID: deviceID)
            }
            // docs/client.md "Key rotation": the erased device is left without the account's keys.
            if supportsKeyRotation { _ = await reissueKeys() }
            _ = await loadDevices()
            return nil
        } catch {
            let message = taoServerErrorText(error)
            reportShared(message, kind: .error)
            return message
        }
    }

    // MARK: Key rotation (docs/client.md "Key rotation")

    /// The identity this device holds from now on: kept in memory and persisted at once.
    func adoptIdentity(_ next: TaoAccount) {
        guard account?.accountID == next.accountID else { return }
        account = next
        didAdoptIdentity(next)
    }

    /// Start-up, after the device is registered: this device's own key, made once and certified by
    /// the current signing key, and the own chain of an account that reissued its keys.
    func registerDeviceKeyIfNeeded() async {
        guard !isHermeticLaunch, account != nil else { return }
        await readServerCapabilitiesIfUnknown()
        guard supportsKeyRotation || supportsDeviceKeysV2 else { return }
        ensureDeviceKeys()
        let device = deviceID
        let v2 = supportsDeviceKeysV2
        do {
            try await leavingIfDeleted {
                guard let account = self.account else { throw TaoClientError.missingAccount }
                try await serverClient.registerDeviceKey(account: account, deviceID: device, deviceKeysV2: v2)
            }
            if let account, account.keyGeneration > 0, scope.keyChains.chain(for: account.accountID).isEmpty {
                let _: AccountPublicPayload? = try? await signedRequest(method: "GET", path: "/v1/accounts/\(account.accountID)", body: Data())
            }
        } catch TaoClientError.deviceKeyBound {
            noteDeviceKeyBound()
        } catch {
            status = "Device key not registered: \(error.localizedDescription)"
        }
    }

    /// The device key and the request key, made once and stored (docs/client.md "Key rotation",
    /// "Device request keys").
    func ensureDeviceKeys() {
        guard let current = account, current.deviceKey == nil || current.requestKey == nil else { return }
        adoptIdentity(current.withDeviceKey())
    }

    /// The broker's capabilities before the first `server-info` of this launch: the device key, the
    /// certificate and the canon depend on them. Only the capabilities (and the clock, which
    /// `serverInfo()` notes): the rest of `server-info` is read later in the start-up.
    func readServerCapabilitiesIfUnknown() async {
        guard !isHermeticLaunch, serverCapabilities.isEmpty, account != nil,
              let info = try? await serverClient.serverInfo() else { return }
        serverCapabilities = Set(info.capabilities ?? [])
        noteMuteSupport(serverCapabilities)
    }

    /// Start-up step 1: `POST /v1/devices` for this device, with its certificate v2 when the broker
    /// lists `device-keys-v2` (docs/client.md "Device request keys"); "device already exists" is
    /// done. `409 device_key_bound` stops everything and asks.
    func registerThisDevice() async throws {
        guard account != nil else { throw TaoClientError.missingAccount }
        if !isHermeticLaunch { await readServerCapabilitiesIfUnknown() }
        if supportsDeviceKeysV2 { ensureDeviceKeys() }
        guard let account else { throw TaoClientError.missingAccount }
        var request = DeviceRegistrationRequest(deviceID: deviceID, label: deviceRegistrationLabel)
        if supportsDeviceKeysV2, account.requestKey != nil, account.deviceKey != nil {
            request.deviceKey = try account.deviceKeyCertificateV2(deviceID: deviceID, issuedAt: scope.clock.sentAtNow())
        }
        let device = deviceID, server = serverURL
        do {
            let _: DeviceResponsePayload = try await signedJSON(method: "POST", path: "/v1/devices", payload: request)
            if request.deviceKey != nil {
                serverClient.clock.setBound(true, serverURL: server, accountID: account.accountID, deviceID: device)
            }
        } catch TaoClientError.server(let message) where message.contains("device already exists") {
            return
        } catch TaoClientError.deviceKeyBound {
            noteDeviceKeyBound()
            throw TaoClientError.deviceKeyBound
        }
    }

    /// docs/client.md "Device request keys": another installation bound this device's id first.
    /// Everything stops as for the keys-left-out screen — nothing is erased — and the person is
    /// offered a new id. Hermetic launches never show it.
    func noteDeviceKeyBound() {
        guard !isHermeticLaunch, account != nil else { return }
        if deviceKeyBoundNotice == nil { deviceKeyBoundNotice = TaoDeviceKeyBoundNotice() }
        freezeEpoch += 1
        startupSyncTask?.cancel(); startupSyncTask = nil
        inboxPollTask?.cancel()
        stopMessagingWork()
        markClientOffline()
        status = ""
    }

    /// **Move to a New ID**: a new device id, registered with a certificate v2 (signed with the
    /// account's key); everything this device holds stays and the session starts again under it. The
    /// old id is then one of the account's other devices, for the person to erase.
    func moveToNewDeviceID(newID: String = UUID().uuidString) async {
        guard deviceKeyBoundNotice != nil, deviceKeyBoundNotice?.isMoving == false else { return }
        deviceKeyBoundNotice?.isMoving = true
        deviceKeyBoundNotice?.failure = nil
        ensureDeviceKeys()
        do {
            guard let account else { throw TaoClientError.missingAccount }
            try await serverClient.registerDevice(
                account: account, deviceID: newID, label: deviceRegistrationLabel, deviceKeysV2: supportsDeviceKeysV2
            )
            deviceID = newID
            deviceKeyBoundNotice = nil
            saveSnapshot()
            status = String(localized: "This device has a new ID. Erase the old one in Settings › Devices.", comment: "device_key_bound_moved")
            reportShared(status, kind: .success)
            await startClientSession()
        } catch {
            deviceKeyBoundNotice?.isMoving = false
            deviceKeyBoundNotice?.failure = String(
                localized: "Couldn't move to a new ID: \(error.localizedDescription)", comment: "device_key_bound_failed"
            )
        }
    }

    /// docs/protocol.md "Account Transfer QR": the key chain a reissued account's transfer QR carries —
    /// the one this process holds, else the account's own from `GET /v1/accounts/{id}` — up to this
    /// device's generation; `[]` for an account that never reissued, or when the broker cannot be
    /// reached (the QR is then refused with `transferKeyChainUnknown`).
    func ownKeyChainForTransfer() async -> [TaoKeyRotationRecord] {
        guard let account, account.keyGeneration > 0 else { return [] }
        func holding() -> [TaoKeyRotationRecord]? {
            let chain = Array(scope.keyChains.chain(for: account.accountID).prefix(account.keyGeneration))
            return chain.count == account.keyGeneration && TaoKeyRotation.chainProblem(
                accountID: account.accountID, chain: chain,
                signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey
            ) == nil ? chain : nil
        }
        if let chain = holding() { return chain }
        guard !isHermeticLaunch else { return [] }
        let _: AccountPublicPayload? = try? await signedRequest(method: "GET", path: "/v1/accounts/\(account.accountID)", body: Data())
        return holding() ?? []
    }

    /// `401 key_rotated`: this device's package, taken once however many requests were refused. A
    /// device left out stops and asks the person (docs/client.md "Key rotation"); it erases itself
    /// only when the person says the rotation was theirs.
    ///
    /// docs/client.md "Device request keys": a bound device then recertifies its request key under
    /// the new keys; a `key_rotated` for a generation this device already holds (its certificate is
    /// stale, the keys are not) only recertifies.
    func takeReissuedKeys(
        generation: Int? = nil,
        recertify: TaoRecertification? = nil,
        fetchPackage: (@MainActor (TaoAccount, String) async throws -> TaoAccount)? = nil
    ) async throws {
        if let running = keyPackageTask { return try await running.value }
        let client = serverClient
        let fetch: @MainActor (TaoAccount, String) async throws -> TaoAccount = fetchPackage
            ?? { try await client.takeKeyPackage(account: $0, deviceID: $1) }
        let v2 = supportsDeviceKeysV2
        let recertifyWith: @MainActor (TaoAccount, String) async throws -> Void = recertify?.send
            ?? { try await client.registerDeviceKey(account: $0, deviceID: $1, deviceKeysV2: v2) }
        let task = Task { @MainActor [self] in
            guard let account else { throw TaoClientError.missingAccount }
            if let generation, generation > 0, account.keyGeneration >= generation, account.requestKey != nil {
                try await recertifyWith(account, deviceID)
                return
            }
            do {
                let installed = try await fetch(account, deviceID)
                adoptIdentity(installed)
                if installed.requestKey != nil, v2 || recertify != nil {
                    try? await recertifyWith(installed, deviceID)
                }
                status = String(localized: "This account's keys were reissued on another device; this \(Self.deviceDisplayKind) took the new ones.", comment: "Status line")
            } catch TaoClientError.keysLeftOut {
                noteKeysLeftOut()
                throw TaoClientError.keysLeftOut
            }
        }
        keyPackageTask = task
        defer { keyPackageTask = nil }
        try await task.value
    }

    /// This device was left out of a rotation: everything stops as for a freeze — no sync, inbox
    /// loop, sends or retries — nothing is erased, the old keys stay, and the person is asked
    /// (client-ui.md §4.22.8). Hermetic launches never keep the flag.
    func noteKeysLeftOut(at now: Date = Date()) {
        guard let owner = account?.accountID else { return }
        if keysLeftOutNotice == nil {
            keysLeftOutNotice = TaoKeysLeftOutNotice(at: Int(now.timeIntervalSince1970 * 1000))
        }
        freezeEpoch += 1
        startupSyncTask?.cancel(); startupSyncTask = nil
        inboxPollTask?.cancel()
        stopMessagingWork()
        markClientOffline()
        status = ""
        guard !isHermeticLaunch else { return }
        TaoKeysLeftOut.writeFlag(TaoKeysLeftOut.Flag(accountID: owner, at: keysLeftOutNotice?.at ?? 0), scope.sharedDefaults)
    }

    /// Start-up: a question this account left unanswered comes back.
    func restoreKeysLeftOut() {
        guard !isHermeticLaunch, let flag = TaoKeysLeftOut.readFlag(for: account?.accountID, scope.sharedDefaults) else { return }
        keysLeftOutNotice = TaoKeysLeftOutNotice(at: flag.at, kind: flag.kind)
        // docs/client.md "Signed orders": asked again at launch and once a day.
        if flag.kind.isUnconfirmedOrder { startOrderWatch() }
    }

    /// "It wasn't me": the screen explains what to do; nothing else changes.
    func showKeysLeftOutNotMe() {
        keysLeftOutNotice?.showsNotMe = true
    }

    /// "It was me — erase this device": the erase a left-out device used to do by itself, with the
    /// marker `{"by": "keys"}` and `wiped_body_keys`.
    func eraseAfterKeysLeftOut() {
        guard let notice = keysLeftOutNotice, notice.kind == .leftOut else { return }
        if isHermeticLaunch {
            keysLeftOutNotice = nil
            return
        }
        wipeThisDevice(by: "keys")
    }

    /// `key_rotation_due` from the inbox: reissue, at most once a minute.
    func reissueKeysWhenDue() {
        guard supportsKeyRotation, lastDueReissue.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        lastDueReissue = Date()
        Task { @MainActor in _ = await reissueKeys() }
    }

    /// Devices › Reissue Keys…: the owner confirms first (docs/client.md "Confirming the device's
    /// owner"); the automatic reissues (`key_rotation_due`, after an erase) do not ask.
    func reissueKeysByOwner() async -> String? {
        guard account != nil, await ownerCheck.confirm(.reissueKeys) else { return nil }
        return await reissueKeys()
    }

    /// docs/client.md "Key rotation", reissuing; nil when done (or another device was first).
    func reissueKeys() async -> String? {
        guard !isHermeticLaunch, account != nil else { return nil }
        do {
            let outcome = try await leavingIfDeleted {
                guard let current = self.account else { throw TaoClientError.missingAccount }
                return try await serverClient.reissueKeys(account: current, deviceID: deviceID)
            }
            if let outcome {
                adoptIdentity(outcome.account)
                reportShared(String(localized: "The account's keys were reissued.", comment: "keys_reissued"), kind: .success)
            }
            _ = await loadDevices()
            return nil
        } catch {
            let message = String(localized: "Could not reissue the keys: \(taoServerErrorText(error))", comment: "keys_reissue_failed")
            reportShared(message, kind: .error)
            return message
        }
    }

    // MARK: Blocking

    func isBlocked(_ accountID: String) -> Bool { blockedAccountIDs.contains(accountID) }

    /// docs/client.md "Blocking and reporting": an envelope signed by a blocked account that is
    /// dropped — every direct one (`TaoBlockList.drops`).
    func dropsAsBlocked(_ envelope: MessageEnvelopePayload) -> Bool {
        TaoBlockList.drops(envelope, ownAccountID: account?.accountID, blocked: blockedAccountIDs)
    }

    /// A We or group message whose author is blocked: drawn collapsed, never notified.
    func collapsesAsBlocked(authorAccountID: String?, chatID: String) -> Bool {
        TaoBlockList.collapses(authorAccountID: authorAccountID, chatID: chatID, ownAccountID: account?.accountID,
                               blocked: blockedAccountIDs)
    }

    /// Startup, before anything incoming is read: the list this device kept (`TaoBlockList`), so a
    /// blocked signer is dropped before `GET /v1/blocks` answers, or when it never does.
    func restoreKeptBlockList() {
        guard !isHermeticLaunch, let owner = account?.accountID,
              let kept = scope.loadBlockList(for: owner), kept != blockedAccountIDs else { return }
        blockedAccountIDs = kept
    }

    /// Kept sealed on this device after every change, for the next launch and the iPhone's
    /// notification extension.
    func keepBlockList() {
        guard !isHermeticLaunch, let owner = account?.accountID else { return }
        scope.saveBlockList(blockedAccountIDs, for: owner)
    }

    /// Step 4a and Contact Info: `GET /v1/blocks` into the cache. A failed read keeps the list there
    /// is — the one kept on this device at launch included.
    func refreshBlocks() async {
        guard !isHermeticLaunch, supportsBlocks, let owner = account?.accountID else { return }
        guard let list = try? await leavingIfDeleted({
            guard let current = self.account else { throw TaoClientError.missingAccount }
            return try await serverClient.blocks(account: current, deviceID: deviceID)
        }), self.account?.accountID == owner else { return }
        blockedAccountIDs = Set(list.blocks.map(\.accountID))
        keepBlockList()
    }

    /// `PUT` / `DELETE /v1/blocks/{id}`; the cache follows the broker's answer. False on failure,
    /// which is reported.
    @discardableResult
    func setBlocked(_ accountID: String, _ blocked: Bool) async -> Bool {
        guard !isHermeticLaunch, account != nil else { return false }
        do {
            if blocked {
                _ = try await leavingIfDeleted {
                    guard let current = self.account else { throw TaoClientError.missingAccount }
                    return try await serverClient.block(accountID, account: current, deviceID: deviceID)
                }
                blockedAccountIDs.insert(accountID)
            } else {
                _ = try await leavingIfDeleted {
                    guard let current = self.account else { throw TaoClientError.missingAccount }
                    return try await serverClient.unblock(accountID, account: current, deviceID: deviceID)
                }
                blockedAccountIDs.remove(accountID)
            }
            keepBlockList()
            return true
        } catch {
            reportShared(String(localized: "Couldn't change the block list: \(taoServerErrorText(error))", comment: "blocks_failed"), kind: .error)
            return false
        }
    }

    /// A contact request's **Block**: blocks, and the request goes (the broker drops a pending one).
    func blockContactRequest(_ request: ContactRequest) async {
        guard await setBlocked(request.id, true) else { return }
        await declineContactRequest(request)
        dropContactRequest(request.id)
    }

    /// The accounts the Blocked list shows, with a name when this device knows one.
    var blockedEntries: [TaoBlockedEntry] {
        blockedAccountIDs.map { id in
            TaoBlockedEntry(accountID: id, name: contacts.first { $0.accountID == id }?.displayName ?? shortAccount(id))
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func displayName(ofAccount accountID: String) -> String {
        contacts.first { $0.accountID == accountID }?.displayName ?? shortAccount(accountID)
    }

    // MARK: Reporting

    /// The report a message's menu opens: others' messages only, not one's own, not Saved, and only
    /// when the broker lists `reports`; in We the author is the reported account.
    func reportTarget(for message: Message) -> TaoReportTarget? {
        guard supportsReports, !message.isOutgoing, let transport = message.transportMessageID,
              message.contactID != account?.accountID else { return nil }
        let reported = TaoSharedChat.isShared(message.contactID) ? message.authorAccountID : message.contactID
        guard let reported, reported != account?.accountID else { return nil }
        return TaoReportTarget(accountID: reported, name: displayName(ofAccount: reported), chatID: message.contactID,
                               checkedMessageID: transport)
    }

    /// The last 20 messages `target.accountID` sent in `target.chatID`, newest first.
    func reportCandidates(for target: TaoReportTarget) -> [TaoReportCandidate] {
        guard let chat = target.chatID else { return [] }
        return (messagesByContact[chat] ?? [])
            .filter { message in
                !message.isOutgoing && message.transportMessageID != nil
                    && (TaoSharedChat.isShared(chat) ? message.authorAccountID == target.accountID : true)
            }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(TaoReportRequestPayload.maxMessages)
            .map { TaoReportCandidate(id: $0.transportMessageID ?? "", time: $0.timestamp, preview: Self.reportShownText($0)) }
    }

    func sendReport(_ target: TaoReportTarget, reason: TaoReportReason, comment: String, messageIDs: [String], alsoBlock: Bool) async -> String? {
        guard !isHermeticLaunch, account != nil else { return TaoClientError.missingAccount.localizedDescription }
        let rows = target.chatID.map { messagesByContact[$0] ?? [] } ?? []
        var messages: [TaoReportMessage] = []
        for id in messageIDs.prefix(TaoReportRequestPayload.maxMessages) {
            guard let row = rows.first(where: { $0.transportMessageID == id }) else { continue }
            let envelope = try? await leavingIfDeleted {
                guard let current = self.account else { throw TaoClientError.missingAccount }
                return try await serverClient.envelope(id, account: current, deviceID: deviceID)
            }
            var signing: String?
            if let envelope { signing = await signingKey(for: TaoEnvelopeVerification.signerAccountID(envelope)) }
            guard let currentAccount = self.account else { return TaoClientError.missingAccount.localizedDescription }
            messages.append(TaoReportMessage.make(
                messageID: id, plaintext: nil, shownText: Self.reportShownText(row),
                attachments: Self.reportAttachments(row), envelope: envelope, signingPublicKey: signing, account: currentAccount, chains: scope.keyChains))
        }
        let request = TaoReportRequestPayload(reportedAccountID: target.accountID, reason: reason, comment: comment,
                                              miniAppInstanceID: target.miniAppInstanceID, messages: messages)
        do {
            let _: TaoReportResponsePayload = try await signedJSON(method: "POST", path: "/v1/reports", payload: request)
        } catch {
            return TaoReportOutcome.failureMessage(error)
        }
        if alsoBlock { await setBlocked(target.accountID, true) }
        reportShared(String(localized: "Report sent to the server's administrator.", comment: "report_sent"), kind: .success)
        return nil
    }

    /// What the client shows for a message: its text, else the notification body by its kind.
    static func reportShownText(_ message: Message) -> String {
        if let location = message.location { return location.previewText }
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        if let card = message.contactCard { return TaoNotificationText.contact(card.name) }
        if message.image != nil { return TaoNotificationText.photo }
        if message.audio != nil { return TaoNotificationText.voiceMessage }
        if let file = message.file {
            return file.kind == "video" || file.mimeType.hasPrefix("video/") ? TaoNotificationText.video : TaoNotificationText.file
        }
        return ""
    }

    static func reportAttachments(_ message: Message) -> [TaoReportAttachment] {
        var result: [TaoReportAttachment] = []
        for image in message.images {
            result.append(TaoReportAttachment(kind: "image", filename: image.filename, mimeType: image.mimeType))
        }
        if let audio = message.audio {
            result.append(TaoReportAttachment(kind: "audio", filename: audio.filename, mimeType: audio.mimeType))
        }
        for file in message.files {
            result.append(TaoReportAttachment(kind: file.kind, filename: file.filename, mimeType: file.mimeType))
        }
        return result
    }

    /// `403 blocked` on a send: the message is not delivered and leaves the outbox for good.
    func markBlockedByPeer(messageID: UUID) {
        for (chat, rows) in messagesByContact {
            guard let index = rows.firstIndex(where: { $0.id == messageID }) else { continue }
            messagesByContact[chat]?[index].deliveryState = .blockedByPeer
            status = String(localized: "Not delivered: \(displayName(ofAccount: chat)) has blocked you.", comment: "blocked_by_peer")
            saveSnapshot()
            return
        }
    }
}
