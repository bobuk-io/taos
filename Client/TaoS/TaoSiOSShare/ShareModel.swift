//
//  ShareModel.swift
//  TaoSiOSShare
//
//  One share, from what the other app gave to the message at the broker (docs/client.md "Sharing into
//  TaoS"). The account's keys are read after Send, not when the window opens, and are gone with it.
//  What was shared comes from another app: only ImageIO and AVFoundation look inside, no link is
//  fetched, nothing is rendered as a page.
//

import AVFoundation
import Intents
import LocalAuthentication
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@MainActor
@Observable
final class ShareModel {
    /// An account of this phone with the chats the app wrote down for it.
    struct Space: Identifiable {
        let scope: TaoAccountScope
        let targets: TaoShareTargets
        var id: String { scope.slot }
    }

    enum Phase: Equatable {
        case preparing
        /// The app lock is due and the list of chats waits behind it.
        case locked
        case choosing
        case composing
        case sending
        case sent
        /// Nothing can go on here. `continuesInApp`: the app can.
        case stopped(message: String, continuesInApp: Bool)
        /// What was shared waits in TaoS, which did not open.
        case saved
    }

    struct Preview: Identifiable {
        let id: String
        let name: String
        let picture: UIImage?
    }

    private(set) var phase: Phase = .preparing
    private(set) var previews: [Preview] = []
    private(set) var spaces: [Space] = []
    private(set) var spaceID: String?
    private(set) var target: TaoShareTargets.Target?
    private(set) var progress = 0.0
    /// Whether the chat came from the share sheet itself.
    private(set) var isSuggested = false
    var caption = ""
    var search = ""

    @ObservationIgnored private weak var host: ShareViewController?
    @ObservationIgnored private var staging: URL?
    @ObservationIgnored private var files: [TaoShareInbox.File] = []
    @ObservationIgnored private var isUnlocked = false
    @ObservationIgnored private var sending: Task<Void, Never>?
    /// The record of this share, once Send was pressed.
    @ObservationIgnored private var current: (record: TaoShareRecord, claim: TaoShareClaim)?
    @ObservationIgnored private var isExpiring = false

    init(host: ShareViewController) {
        self.host = host
    }

    var space: Space? { spaces.first { $0.id == spaceID } }

    /// The chats of the picker: Saved Messages first, then by last use.
    var chats: [TaoShareTargets.Target] {
        let all = space?.targets.targets ?? []
        let ordered = all.filter { $0.kind == .saved } + all.filter { $0.kind != .saved }
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? ordered : ordered.filter { $0.name.localizedStandardContains(query) }
    }

    var canSend: Bool {
        phase == .composing && (!files.isEmpty || !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: Start

    func start() async {
        let places = TaoAccountPlaces.system()
        let registry = places.registry()
        let slots: [String] = if case .registry(let known) = registry.read() {
            known.spaces.sorted { $0.order < $1.order }.map(\.slot)
        } else {
            [TaoAccountSlot.primary]
        }
        let scopes = slots.map { TaoAccountScope(slot: $0, places: places, registry: registry) }
            .filter { ((try? $0.store.existingKey()) ?? nil) != nil && $0.pushContext.load() != nil }
        guard !scopes.isEmpty else {
            return stop(String(localized: "There is no account in TaoS on this iPhone.", comment: "Share extension"), continuesInApp: false)
        }
        spaces = scopes.compactMap { scope in scope.shareTargets.load().map { Space(scope: scope, targets: $0) } }
        spaceID = spaces.first?.id

        guard await collect() else { return }
        guard !spaces.isEmpty else {
            // The app has not been open since the update: it has written no list yet.
            return stop(String(localized: "This has to be sent from TaoS.", comment: "Share extension"), continuesInApp: true)
        }
        if let intent = host?.extensionContext?.intent as? INSendMessageIntent, let conversation = intent.conversationIdentifier {
            for space in spaces {
                guard let found = space.targets.target(conversation: conversation) else { continue }
                spaceID = space.id
                target = found
                isSuggested = true
                phase = .composing
                return
            }
        }
        if isLockDue { await unlockList() } else { phase = .choosing }
    }

    private func collect() async -> Bool {
        let items = host?.extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        do {
            let staging = try TaoShareInbox.makeStagingDirectory()
            self.staging = staging
            var collector = ShareCollector(directory: staging)
            for provider in items.flatMap({ $0.attachments ?? [] }) { await collector.collect(provider) }
            // Some apps put their text beside the attachments rather than in one.
            for item in items {
                if let text = item.attributedContentText?.string { collector.addText(text) }
            }
            files = Array(collector.files.prefix(TaoShareSender.maxFiles))
            caption = collector.text ?? ""
            guard !files.isEmpty || !caption.isEmpty else {
                stop(collector.failed
                    ? String(localized: "TaoS could not read what was shared.", comment: "Share extension, every item failed to load")
                    : String(localized: "There is nothing here TaoS can send.", comment: "Share extension, no usable item"),
                     continuesInApp: false)
                return false
            }
            for file in files { previews.append(await Self.preview(of: file, in: staging)) }
            return true
        } catch {
            stop(error.localizedDescription, continuesInApp: false)
            return false
        }
    }

    private nonisolated static func preview(of file: TaoShareInbox.File, in folder: URL) async -> Preview {
        let url = folder.appendingPathComponent(file.name)
        let type = UTType(file.type)
        var picture: CGImage?
        if type?.conforms(to: .image) == true {
            picture = autoreleasepool {
                CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
                    CGImageSourceCreateThumbnailAtIndex($0, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 600,
                    ] as CFDictionary)
                }
            }
        } else if TaoVideoTranscoder.isMovie(type) {
            picture = try? await TaoVideoTranscoder.firstFrame(AVURLAsset(url: url), maxPixel: 600)
        }
        let image = picture.map { UIImage(cgImage: $0) }
        return await Preview(id: file.name, name: file.name, picture: image)
    }

    // MARK: The chat

    func choose(_ target: TaoShareTargets.Target) {
        self.target = target
        phase = .composing
    }

    func chooseAgain() {
        guard !isSuggested else { return }
        target = nil
        phase = .choosing
    }

    func chooseSpace(_ id: String) { spaceID = id }

    // MARK: The lock (docs/client.md "App lock")

    /// The rule of a cold start; the strictest account decides.
    private var isLockDue: Bool {
        guard !isUnlocked else { return false }
        let isAvailable = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        let mark = TaoAppLockStorage.readMark()
        let boot = TaoAppLockPolicy.bootSession()
        let now = TaoAppLockPolicy.now()
        return spaces.contains { $0.targets.lock.isDue(isAvailable: isAvailable, mark: mark, boot: boot, now: now) }
    }

    func unlockList() async {
        phase = .locked
        if await authenticate() { phase = .choosing }
    }

    /// Covers this window only: no unlock time is written, TaoS itself stays locked.
    private func authenticate() async -> Bool {
        let reason = String(localized: "Unlock TaoS to send.", comment: "Share extension: the reason in the Face ID or passcode prompt")
        isUnlocked = (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
        return isUnlocked
    }

    // MARK: Send

    func send() {
        guard canSend, sending == nil, let space, let target else { return }
        sending = Task {
            defer { sending = nil }
            if isLockDue {
                guard await authenticate() else { return }
            }
            phase = .sending
            await send(to: target, in: space)
        }
    }

    private func send(to target: TaoShareTargets.Target, in space: Space) async {
        let scope = space.scope
        let caption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let context = scope.pushContext.load(), context.accountID == space.targets.accountID else { throw TaoShareProblem.noAccount }
            if TaoFreeze.readFlag(for: context.accountID, scope.sharedDefaults) != nil { throw TaoShareProblem.frozen }
            // Left out of a key change, or a contact blocked since the list was written: the app asks.
            guard TaoKeysLeftOut.readFlag(for: context.accountID, scope.sharedDefaults) == nil, target.canWrite,
                  scope.loadBlockList(for: context.accountID)?.contains(target.id) != true else { throw TaoShareProblem.needsApp }
            guard !target.keyChangePending else { throw TaoShareProblem.keyChanged }
            guard let addressed = TaoShareSender.addressedTo(caption, in: target, ownAccountID: context.accountID) else {
                throw TaoShareProblem.needsApp
            }
            guard let staging else { throw CocoaError(.fileNoSuchFile) }

            var record: TaoShareRecord
            let claim: TaoShareClaim
            if let current {
                (record, claim) = current
            } else {
                record = TaoShareRecord(
                    id: UUID().uuidString, accountID: context.accountID, chat: target.id, chatName: target.name,
                    clientMessageID: UUID().uuidString, createdMS: scope.clock.sentAtNow(), caption: caption
                )
                record.addressedTo = addressed
                record.files = try await prepareFiles(in: staging)
                claim = try TaoShareJournal(scope: scope, isApp: false).create(record, staging: staging)
                current = (record, claim)
                await remind(record.id)
            }
            // From here on nothing is lost: whatever ends this process, the app finds the record.
            guard let identity = scope.identity.load(), identity.accountID == context.accountID else { throw TaoShareProblem.noAccount }
            let sender = TaoShareSender(
                account: identity, deviceID: context.deviceID,
                requests: TaoSignedRequests(serverURL: context.serverURL, clock: scope.clock, keyChains: scope.keyChains),
                capabilities: Set(space.targets.capabilities)
            )
            defer { current = (record, claim) }
            try await expiring {
                try await sender.run(&record, claim: claim, target: target, requiresSignedWeList: space.targets.requiresSignedWeList,
                                     plaintext: { staging.appendingPathComponent($0.name) },
                                     progress: { value in Task { @MainActor in self.progress = value } })
            }
            claim.release()
            TaoShareJournal.postChanged()
            forget(record.id)
            suggest(target, in: scope)
            phase = .sent
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Sent", comment: "Share extension"))
            try? await Task.sleep(for: .milliseconds(500))
            finish()
        } catch {
            stopped(by: error, target: target, own: space.targets.accountID)
        }
    }

    private func stopped(by error: any Error, target: TaoShareTargets.Target, own: String) {
        let problem = (error as? ShareTooBig).map { _ in TaoShareProblem.needsApp } ?? TaoShareProblem.of(error, ownAccountID: own)
        if let current, problem == .offline || current.claim.read()?.mayHaveBeenSent == true || problem == .lost {
            // The app goes on with what is written down; nothing of it is sent anew.
            current.claim.release()
            self.current = nil
            TaoShareJournal.postChanged()
            return stop(String(localized: "No connection. TaoS will send this when you next open it with a connection.", comment: "Share extension"),
                        continuesInApp: false)
        }
        if problem == .offline {
            return stop(String(localized: "TaoS could not read what was shared.", comment: "Share extension, every item failed to load"), continuesInApp: false)
        }
        switch problem {
        case .frozen:
            stop(String(localized: "This account is switched off.", comment: "Share extension"), continuesInApp: false)
        case .noAccount:
            stop(String(localized: "There is no account in TaoS on this iPhone.", comment: "Share extension"), continuesInApp: false)
        case .keyChanged:
            stop(String(localized: "The keys of \(target.name) have changed. Open TaoS to check them.", comment: "Share extension; the argument is the contact's name"),
                 continuesInApp: true)
        default:
            stop(error is ShareTooBig
                ? String(localized: "This is too big to send from here.", comment: "Share extension")
                : String(localized: "This has to be sent from TaoS.", comment: "Share extension"), continuesInApp: true)
        }
    }

    private func stop(_ message: String, continuesInApp: Bool) {
        phase = .stopped(message: message, continuesInApp: continuesInApp)
    }

    private struct ShareTooBig: Error {}

    /// Photos of a format every client shows go as they are, any other becomes PNG; a movie becomes an
    /// MP4. The files keep their place in the folder under the names they are sent with.
    private func prepareFiles(in staging: URL) async throws -> [TaoShareRecord.File] {
        var prepared: [TaoShareRecord.File] = []
        for file in files {
            let url = staging.appendingPathComponent(file.name)
            let type = UTType(file.type) ?? .data
            let taken = Set(files.map(\.name) + prepared.map(\.name))
            if type.conforms(to: .image) {
                if TaoPasteRules.keptImageTypes.contains(where: { type.conforms(to: $0) }) {
                    prepared.append(.init(name: file.name, type: file.type, kind: .image, mimeType: type.preferredMIMEType ?? "image/jpeg",
                                          sizeBytes: try Self.size(url)))
                } else {
                    let name = TaoShareInbox.uniqueName((file.name as NSString).deletingPathExtension + ".png", taken: taken)
                    let png = staging.appendingPathComponent(name)
                    try Self.writePNG(of: url, to: png)
                    prepared.append(.init(name: name, type: UTType.png.identifier, kind: .image, mimeType: "image/png", sizeBytes: try Self.size(png)))
                }
            } else if TaoVideoTranscoder.isMovie(type) {
                let seconds = try await AVURLAsset(url: url).load(.duration).seconds
                guard seconds.isFinite, seconds <= TaoShareSender.maxVideoSeconds else { throw ShareTooBig() }
                let movie = try await TaoVideoTranscoder.prepareFile(url) { _ in }
                var name = file.name
                if movie.url != url {
                    name = TaoShareInbox.uniqueName(movie.filename, taken: taken)
                    try FileManager.default.moveItem(at: movie.url, to: staging.appendingPathComponent(name))
                }
                prepared.append(.init(
                    name: name, type: TaoVideoTranscoder.documentType, kind: .video, mimeType: TaoVideoTranscoder.mimeType,
                    sizeBytes: try Self.size(staging.appendingPathComponent(name)), poster: movie.details.posterPayload,
                    durationMS: movie.details.durationMS, width: movie.details.width, height: movie.details.height
                ))
            } else {
                prepared.append(.init(name: file.name, type: file.type, kind: .file, mimeType: type.preferredMIMEType ?? "application/octet-stream",
                                      sizeBytes: try Self.size(url)))
            }
        }
        guard prepared.reduce(0, { $0 + $1.sizeBytes }) <= TaoShareSender.maxBytes else { throw ShareTooBig() }
        return prepared
    }

    private static func size(_ url: URL) throws -> Int {
        guard let size = TaoVideoTranscoder.fileSize(url) else { throw CocoaError(.fileReadUnknown) }
        return size
    }

    private static func writePNG(of source: URL, to destination: URL) throws {
        try autoreleasepool {
            guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            CGImageDestinationAddImageFromSource(output, image, 0, nil)
            guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    /// Runs `body` with the time iOS gives an extension whose window went away; when that ends, the
    /// send stops between two steps and the app takes it over.
    private func expiring(_ body: () async throws -> Void) async throws {
        let over = DispatchSemaphore(value: 0)
        let work = sending
        ProcessInfo.processInfo.performExpiringActivity(withReason: "TaoS.share") { expired in
            if expired { work?.cancel() } else { over.wait() }
        }
        defer { over.signal() }
        try await body()
    }

    // MARK: After Send

    private func suggest(_ target: TaoShareTargets.Target, in scope: TaoAccountScope) {
        let defaults = TaoNotificationPrivacy.defaults
        guard TaoShareSuggestionRules.isOn(defaults), TaoShareSuggestionRules.isExplained(defaults),
              TaoShareSuggestionRules.suggests(target) else { return }
        scope.shareTargets.suggestions.donate(name: target.name, conversation: target.conversation, image: target.avatar)
    }

    /// Says in a quarter of an hour that this still waits, unless it was sent by then.
    private func remind(_ id: String) async {
        let content = UNMutableNotificationContent()
        content.title = "TaoS"
        content.body = String(localized: "What you shared has not been sent yet. Open TaoS to finish.", comment: "Notification, a quarter of an hour after a share")
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TaoShareReminder.delay, repeats: false)
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: TaoShareReminder.identifier(id), content: content, trigger: trigger)
        )
    }

    private func forget(_ id: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [TaoShareReminder.identifier(id)])
    }

    // MARK: The way out

    /// Cancel, or Done under a message: what was not sent and waits for nobody goes.
    func close() {
        sending?.cancel()
        if let current {
            if current.claim.read()?.mayHaveBeenSent == true {
                current.claim.release()
                TaoShareJournal.postChanged()
            } else {
                current.claim.remove()
                forget(current.record.id)
            }
            self.current = nil
        }
        removeStaging()
        if phase == .sent { host?.complete() } else { host?.cancel() }
    }

    private func finish() {
        removeStaging()
        host?.complete()
    }

    /// Hands the share to the app, with its chat: there it lands in the chat's composer and waits for
    /// Send.
    func continueInApp() async {
        let scope = space?.scope ?? TaoAccountScope(slot: TaoAccountSlot.primary, places: .system())
        guard let staging else { return }
        do {
            let share = try TaoShareInbox.makeDirectory()
            do {
                let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
                try TaoShareInbox.commit(
                    TaoShareInbox.Manifest(created: Date(), files: files, text: text.isEmpty ? nil : text, chat: target?.id),
                    id: share.id, in: share.directory, staging: staging, store: scope.store
                )
            } catch {
                TaoShareInbox.remove(id: share.id)
                throw error
            }
            if let current {
                current.claim.remove()
                forget(current.record.id)
                self.current = nil
            }
            if await host?.openApp(TaoShareInbox.link(for: share.id)) == true { finish() } else { phase = .saved }
        } catch {
            stop(error.localizedDescription, continuesInApp: false)
        }
    }

    /// The plaintext never outlives the window: only sealed copies stay.
    private func removeStaging() {
        if let staging { try? FileManager.default.removeItem(at: staging) }
        staging = nil
    }
}
