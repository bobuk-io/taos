import Foundation
import Intents
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let stateLock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?
    private var enrichmentTask: Task<Void, Never>?

    private func finish(with content: UNNotificationContent) {
        let handler: ((UNNotificationContent) -> Void)? = stateLock.withLock {
            let current = contentHandler
            contentHandler = nil
            bestAttemptContent = nil
            enrichmentTask = nil
            return current
        }
        handler?(content)
    }

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        let userInfo = request.content.userInfo
        // docs/protocol.md "What a push carries": every push names its kind; none is a message.
        let kind = Self.stringValue(userInfo["kind"]) ?? "message"
        // docs/client.md "Account spaces", Pushes: the tag names the space. One sent to an account that
        // left this device shows nothing; an order to erase is matched by its device id anyway.
        let places = TaoAccountPlaces.system()
        let registry = places.registry()
        let slot: String
        let route = TaoPushRoute.of(userInfo, registry: registry.read()) { slot, id in
            let directory = TaoAccountScope(slot: slot, places: places, registry: registry).notificationDirectory.load()
            return directory?.entry(for: id) != nil || directory?.groupTitles?[id] != nil
        }
        switch route {
        case .space(let named): slot = named
        case .unclear:
            // Several accounts and nothing that says whose it is: the neutral words, and no picture.
            let neutral = UNMutableNotificationContent()
            neutral.title = TaoNotificationText.appTitle
            neutral.body = kind == TaoSystemMessageText.kind ? TaoSystemMessageText.pushFallback : TaoNotificationText.newMessage
            neutral.sound = request.content.sound
            neutral.userInfo = ["kind": "unclear"]
            contentHandler(neutral)
            return
        case .gone where kind == "wipe": slot = TaoAccountSlot.primary
        case .gone:
            contentHandler(UNNotificationContent())
            return
        }
        let scope = TaoAccountScope(slot: slot, places: places, registry: registry)
        // docs/client.md "Several accounts": the broker's thread is the same for a sender two accounts
        // know, and with several the account's name stands under the title.
        content.threadIdentifier = TaoNotificationThread.scoped(content.threadIdentifier, slot: slot)
        if let account = scope.titleAmongSeveral {
            content.subtitle = TaoNotificationThread.subtitle(account: account, before: content.subtitle)
        }
        // The sender's sound, set before anything else so a timed-out extension still plays it; the
        // communication content made from this copy keeps it. A message knocks with the catalog sound
        // its push names, else Family (docs/client.md "Who knocks how"); any other alert (a call's)
        // keeps the push's own. A push sent quiet (the newest message of a burst, docs/protocol.md
        // "push_behavior") stays quiet, and so does a chat that knocked a moment ago.
        content.sound = request.content.sound != nil && Self.mayKnock(in: content.threadIdentifier)
            ? (kind == "message" ? Self.messageSound(for: userInfo) : request.content.sound)
            : nil
        stateLock.withLock {
            self.contentHandler = contentHandler
            self.bestAttemptContent = content
        }

        switch kind {
        case "wipe":
            content.sound = nil
            let task = Task { [weak self] in
                let wiped = await Self.wipe(content, userInfo: userInfo, scope: scope)
                self?.finish(with: wiped)
            }
            stateLock.withLock { self.enrichmentTask = task }
        case _ where Self.isAccountFrozen(scope):
            // docs/client.md "Frozen accounts": nothing shows for a frozen account (a wipe still runs).
            finish(with: UNNotificationContent())
        case TaoSystemMessageText.kind:
            // docs/client.md "System messages": "Message from the server" until the message itself
            // is read and worded here.
            content.body = TaoSystemMessageText.pushFallback
            let task = Task { [weak self] in
                let worded = await Self.systemContent(content, userInfo: userInfo, scope: scope)
                self?.finish(with: Self.isAccountFrozen(scope) ? UNNotificationContent() : worded)
            }
            stateLock.withLock { self.enrichmentTask = task }
        case "message" where Self.isFromBlockedAccount(Self.stringValue(userInfo["sender_account_id"]), scope):
            // docs/client.md "Blocking and reporting": nothing shows for someone this account blocked.
            finish(with: UNNotificationContent())
        case "message" where TaoNotificationSubject(userInfo: userInfo).isSilenced(isMuted: { chatID in
            scope.notificationDirectory.load()?.isMuted(chatID, at: scope.clock.now()) == true
        }):
            // docs/client.md "Muted chats": the push left the broker just before the mute reached it.
            finish(with: UNNotificationContent())
        case "message":
            let task = Task { [weak self] in
                let enriched = await Self.enrichedContent(content, userInfo: userInfo, scope: scope)
                // The envelope's fetch may have found the account frozen, or its signer blocked, just now.
                self?.finish(with: Self.isAccountFrozen(scope) ? UNNotificationContent() : enriched ?? UNNotificationContent())
            }
            stateLock.withLock { self.enrichmentTask = task }
        default:
            // A call's alert (an Apple device without a VoIP token) is shown as the broker wrote it.
            finish(with: content)
        }
    }

    /// The sender's wooden-fish (木鱼) figure, `tao-<id>.caf` in the app and this extension
    /// (docs/protocol.md "Notification sounds").
    private static func messageSound(for userInfo: [AnyHashable: Any]) -> UNNotificationSound {
        UNNotificationSound(named: UNNotificationSoundName(TaoNotificationSound.fileName(forPush: userInfo)))
    }

    /// A chat knocks at most once in this long: the rest of a burst still updates its notification,
    /// silently (docs/client.md "Notifications").
    private static let knockInterval: TimeInterval = 3
    private static let knockLock = NSLock()
    private static let lastKnocksKey = "taos.lastKnockByThread"

    /// Whether the chat of `thread` may knock now, remembering it when it may. Kept in the
    /// extension's own defaults, which outlive the process the system runs it in.
    private static func mayKnock(in thread: String, now: Date = Date()) -> Bool {
        knockLock.lock()
        defer { knockLock.unlock() }
        let defaults = UserDefaults.standard
        let current = now.timeIntervalSince1970
        // Only knocks within the interval still matter; a clock set back forgets them.
        var knocks = (defaults.dictionary(forKey: lastKnocksKey) as? [String: Double] ?? [:])
            .filter { current - $0.value < knockInterval && $0.value <= current }
        guard knocks[thread] == nil else { return false }
        knocks[thread] = current
        defaults.set(knocks, forKey: lastKnocksKey)
        return true
    }

    /// The app keeps the frozen flag in the App Group (`TaoFreeze`); the extension writes it too when
    /// a fetch answers `403 account_frozen` for this account.
    private static func isAccountFrozen(_ scope: TaoAccountScope) -> Bool {
        guard let context = scope.pushContext.load() else { return false }
        return TaoFreeze.readFlag(for: context.accountID, scope.sharedDefaults) != nil
    }

    /// The app keeps the account's block list in the App Group (`TaoBlockList`): a message whose
    /// sender or signer is on it shows nothing, in a direct chat, We or a group alike.
    private static func isFromBlockedAccount(_ accountID: String?, _ scope: TaoAccountScope) -> Bool {
        guard let accountID, let context = scope.pushContext.load(),
              let blocked = scope.loadBlockList(for: context.accountID) else { return false }
        return TaoBlockList.isBlocked(accountID, ownAccountID: context.accountID, blocked: blocked)
    }

    override func serviceExtensionTimeWillExpire() {
        let (task, handler, fallback): (Task<Void, Never>?, ((UNNotificationContent) -> Void)?, UNMutableNotificationContent?) = stateLock.withLock {
            let t = enrichmentTask
            let h = contentHandler
            let f = bestAttemptContent
            enrichmentTask = nil
            contentHandler = nil
            bestAttemptContent = nil
            return (t, h, f)
        }
        task?.cancel()
        if let handler, let fallback {
            handler(fallback)
        }
    }

    /// A message push carries no text (schema 27): the extension fetches the envelope by its
    /// `message_id`, checks its signature, decrypts it with the account's key from the shared
    /// Keychain group and writes title and body by the table of docs/client.md "Notification text
    /// comes from the device". Any step failing leaves the neutral "New message". nil when the
    /// envelope's signer is blocked: then nothing is shown.
    private static func enrichedContent(
        _ content: UNMutableNotificationContent,
        userInfo: [AnyHashable: Any],
        scope: TaoAccountScope
    ) async -> UNNotificationContent? {
        let senderAccountID = stringValue(userInfo["sender_account_id"]) ?? "taos-sender"
        // We, the server's shared chat (docs/protocol.md "We"): the title is "We" and the author the
        // subtitle; the conversation is We, not the author's chat.
        let chatID = stringValue(userInfo["chat_id"])
        // docs/group-chats.md §6.2: a group's copy is treated as We's — the group's title from the
        // device's own copy of the signed document, the author as the subtitle, no person intent.
        let groupID = chatID.flatMap { TaoGroups.isGroupID($0) ? $0 : nil }
        let isWe = chatID == "we" || groupID != nil
        let directory = scope.notificationDirectory.load()
        let knownName = directory?.entry(for: senderAccountID)?.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let senderName = knownName ?? TaoNotificationText.appTitle
        // The account's name goes before the author's where several accounts are here ("Work · Anna").
        let accountName = scope.titleAmongSeveral
        func subtitle(_ author: String) -> String {
            accountName.map { TaoNotificationThread.subtitle(account: $0, before: author) } ?? author
        }

        // What the system shows instead when it hides previews (locked, "Show Previews: Never"), and the
        // actions. Set before the fetch: an extension that runs out of time keeps them.
        let subject = TaoNotificationSubject(userInfo: userInfo)
        content.categoryIdentifier = directory?.category(chatID: subject.chatID, isSecret: false) ?? TaoMessageNotification.plainCategory

        // Never the server's word.
        content.userInfo[TaoMessageNotification.openedKey] = false

        // docs/client.md "Notifications": with "Hide message text in notifications" on, nothing is
        // fetched or decrypted — the sender and "New message" only.
        let opened = TaoNotificationPrivacy.hidesText() ? nil : await openMessage(userInfo: userInfo, directory: directory, scope: scope)
        if opened?.signerIsBlocked == true { return nil }
        content.body = opened?.body ?? TaoNotificationText.newMessage
        if opened?.isSecret == true { content.categoryIdentifier = TaoMessageNotification.plainCategory }
        content.userInfo[TaoMessageNotification.openedKey] = opened?.isSecret == false
        if let groupID {
            content.title = directory?.groupTitles?[groupID] ?? TaoNotificationText.appTitle
            content.subtitle = subtitle(knownName ?? "")
            content.threadIdentifier = scope.notificationThread(groupID)
        } else if isWe {
            content.title = "We"
            content.subtitle = subtitle(knownName ?? "")
        } else {
            content.title = senderName
        }

        if let image = opened?.image, let attachment = inlineAttachment(image) {
            content.attachments = [attachment]
        } else if !TaoNotificationPrivacy.hidesText(), directory?.takesPushImage(from: senderAccountID) == true,
                  let imageURL = urlValue(userInfo["image_url"]),
                  let attachment = await guardedImageAttachment(from: imageURL) {
            // A bot's `push_image_url` only, with link previews on, through the preview
            // fetcher's guarded path.
            content.attachments = [attachment]
        }

        guard #available(iOS 15.0, *),
              let communicationContent = await communicationNotificationContent(
                from: content,
                senderName: senderName,
                senderAccountID: senderAccountID,
                avatarURL: urlValue(userInfo["sender_avatar_url"]),
                isWe: isWe,
                conversationID: groupID.map(scope.notificationThread) ?? (isWe ? scope.notificationThread("we")
                    : scope.slot == TaoAccountSlot.primary ? senderAccountID : scope.notificationThread(senderAccountID)),
                conversationTitle: groupID.flatMap { directory?.groupTitles?[$0] } ?? "We"
              ) else {
            return content
        }
        return communicationContent
    }

    /// The body (and an inline picture) of the pushed message, or nil when any step fails: the push
    /// context, the keys and the directory are there; the envelope comes back within 10 s and 4 MiB;
    /// it is the pushed one; its signer's key is pinned here or hashes to its id; the signature
    /// verifies; it decrypts.
    private static func openMessage(userInfo: [AnyHashable: Any], directory: TaoNotificationDirectory?, scope: TaoAccountScope) async
        -> (body: String?, image: (data: Data, ext: String)?, signerIsBlocked: Bool, isSecret: Bool)? {
        guard let messageID = stringValue(userInfo["message_id"]),
              let context = scope.pushContext.load(),
              let account = scope.identity.load(), account.accountID == context.accountID,
              let server = TaoServerAddress.normalized(context.serverURL) else { return nil }
        guard let envelope = await fetchEnvelope(messageID, server: server, account: account, deviceID: context.deviceID, scope: scope),
              envelope.messageID == messageID else { return nil }
        let signer = TaoEnvelopeVerification.signerAccountID(envelope)
        if isFromBlockedAccount(signer, scope) { return (nil, nil, true, false) }
        let entry = directory?.entry(for: signer)
        if let chain = entry?.keyChain, !chain.isEmpty {
            scope.keyChains.register(signer, chain)
        }
        var signingKey = entry?.signingPublicKey
        if signingKey == nil {
            signingKey = await fetchSigningKey(signer, server: server, account: account, deviceID: context.deviceID, scope: scope)
        }
        var plaintext = TaoNotificationText.plaintext(
            of: envelope, pushedMessageID: messageID, signingPublicKey: signingKey, account: account, chains: scope.keyChains
        )
        // If the signer rotated keys since the app last wrote the directory, refresh their key chain once.
        if plaintext == nil, entry?.signingPublicKey != nil,
           let refreshedKey = await fetchSigningKey(signer, server: server, account: account, deviceID: context.deviceID, scope: scope) {
            plaintext = TaoNotificationText.plaintext(
                of: envelope, pushedMessageID: messageID, signingPublicKey: refreshedKey, account: account, chains: scope.keyChains
            )
        }
        guard let plaintext else { return nil }
        return (TaoNotificationText.body(for: plaintext), inlineImage(in: plaintext), false,
                TaoNotificationText.isSecret(plaintext))
    }

    /// A `kind: system` push names the message, not its words: `GET /v1/system-messages?after=<id − 1>&limit=1`,
    /// signed like the envelope's fetch, words the body; any step failing keeps the neutral text.
    private static func systemContent(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any], scope: TaoAccountScope) async -> UNNotificationContent {
        let systemID = (userInfo["system_id"] as? NSNumber)?.intValue ?? stringValue(userInfo["system_id"]).flatMap(Int.init)
        guard let systemID, systemID > 0,
              let context = scope.pushContext.load(),
              let account = scope.identity.load(), account.accountID == context.accountID,
              let server = TaoServerAddress.normalized(context.serverURL),
              let data = await signedGET("/v1/system-messages", query: "?after=\(systemID - 1)&limit=1", server: server,
                                         account: account, deviceID: context.deviceID, scope: scope, limit: 64 * 1024),
              let page = try? JSONDecoder().decode(TaoSystemMessagesPage.self, from: data),
              let message = page.messages.first(where: { $0.id == systemID }) else { return content }
        let directory = scope.notificationDirectory.load()
        content.body = TaoSystemMessageText.words(for: message) { directory?.chatName($0) }
        return content
    }

    private static let envelopeByteLimit = TaoNotificationText.envelopeByteLimit
    private static let inlineImageByteLimit = TaoNotificationText.inlineImageByteLimit

    /// `GET /v1/history/{device_id}/around/{message_id}?limit=1`, signed, 10-second timeout, at most
    /// 4 MiB of body read.
    private static func fetchEnvelope(_ messageID: String, server: String, account: TaoAccount, deviceID: String, scope: TaoAccountScope) async -> MessageEnvelopePayload? {
        guard let device = taoPathSegment(deviceID), let message = taoPathSegment(messageID) else { return nil }
        let path = "/v1/history/\(device)/around/\(message)"
        guard let data = await signedGET(path, query: "?limit=1", server: server, account: account, deviceID: deviceID, scope: scope, limit: envelopeByteLimit),
              let response = try? JSONDecoder().decode(HistoryAroundResponsePayload.self, from: data) else { return nil }
        return response.messages.first { $0.messageID == messageID }
    }

    /// The signer's key from `GET /v1/accounts/{id}`, taken only when it hashes to the id or is backed
    /// by a verified `key_chain` anchored at the id.
    private static func fetchSigningKey(_ accountID: String, server: String, account: TaoAccount, deviceID: String, scope: TaoAccountScope) async -> String? {
        guard let segment = taoPathSegment(accountID),
              let data = await signedGET("/v1/accounts/\(segment)", query: "", server: server, account: account, deviceID: deviceID, scope: scope, limit: 1024 * 1024),
              let payload = try? JSONDecoder().decode(AccountPublicPayload.self, from: data) else { return nil }
        let key = payload.signingPublicKey
        if TaoEnvelopeVerification.accountID(forSigningPublicKey: key) == accountID {
            payload.registerKeyChains(in: scope.keyChains)
            return key
        }
        if let chain = payload.keyChain, !chain.isEmpty,
           TaoKeyRotation.chainProblem(accountID: accountID, chain: chain, signingPublicKey: key, encryptionPublicKey: nil) == nil {
            scope.keyChains.register(accountID, chain)
            return key
        }
        return nil
    }

    private static func signedGET(_ path: String, query: String, server: String, account: TaoAccount, deviceID: String, scope: TaoAccountScope, limit: Int) async -> Data? {
        guard let url = URL(string: server + path + query),
              let headers = try? account.signedHeaders(method: "GET", path: path, body: Data(), deviceID: deviceID, url: url, clock: scope.clock) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let (bytes, response) = try? await TaoAPISession.shared.bytes(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 403 {
            // docs/protocol.md "Frozen accounts": this account switched off — remembered for the app.
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count > 4096 { break }
                }
            } catch {}
            if let frozen = TaoFreeze.frozenAccountID(status: 403, body: body),
               TaoFreeze.subject(of: frozen, ownAccountID: account.accountID) == .thisAccount {
                TaoFreeze.writeFlag(TaoFreeze.Flag(accountID: account.accountID, frozenAt: nil), scope.sharedDefaults)
            }
            return nil
        }
        guard http.statusCode == 200, http.expectedContentLength <= Int64(limit) else { return nil }
        var data = Data()
        data.reserveCapacity(max(0, Int(min(http.expectedContentLength, Int64(limit)))))
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { return nil }
            }
        } catch {
            return nil
        }
        return data
    }

    /// The first attachment when it is an inline image of at most 2 MiB; a lazy file is never fetched.
    private static func inlineImage(in plaintext: Data) -> (data: Data, ext: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let first = (object["attachments"] as? [[String: Any]])?.first,
              first["kind"] as? String == "image", first["blob"] == nil,
              let encoded = first["data"] as? String, !encoded.isEmpty,
              encoded.utf8.count <= inlineImageByteLimit * 4 / 3 + 4,
              let data = try? Data(base64URL: encoded), data.count <= inlineImageByteLimit else { return nil }
        let mime = (first["mime_type"] as? String) ?? ""
        let ext = ["image/png": "png", "image/gif": "gif", "image/heic": "heic", "image/webp": "webp"][mime] ?? "jpg"
        return (data, ext)
    }

    private static func inlineAttachment(_ image: (data: Data, ext: String)) -> UNNotificationAttachment? {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(image.ext)
        guard (try? image.data.write(to: fileURL, options: .atomic)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "message-image", url: fileURL)
    }

    // MARK: Remote wipe (docs/client.md "Remote wipe", iOS extension)

    /// `kind: wipe` for this device: sign the acknowledgement with the keys still at hand, delete the
    /// identity, store-key and push-context items (everything in the app's container is ciphertext
    /// without a key from here), delete the App Group's `TaoS`, `SharedInbox` and `TaoSTemp` (the
    /// app's decrypted temporary files, `TaoTemporaryFiles`), remove the delivered
    /// notifications, write the marker, send the acknowledgement, and say `push_wipe_done`. A push
    /// for another device, or a Keychain that cannot answer yet (a phone not unlocked since it
    /// started), changes nothing: the broker's daily resend or the app's next `403` finishes it.
    ///
    /// docs/client.md "Signed orders": only an order the extension can check with what it holds
    /// erases — `account` signed by the key of the identity here, `admin` signed by a key that names
    /// the admin pinned in the push context. Any other wipe push only says `push_wipe_unconfirmed`,
    /// and the app decides at its next `403`.
    private static func wipe(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any], scope: TaoAccountScope) async -> UNNotificationContent {
        guard let context = scope.pushContext.load(),
              TaoWipe.isForThisDevice(pushDeviceID: stringValue(userInfo["device_id"]), ownDeviceID: context.deviceID) else {
            return content
        }
        let identity = scope.identity.load()
        let order: TaoWipeOrder? = TaoSignedOrders.decode(userInfo["order"])
        let problem: String? = identity.map { identity in
            TaoSignedOrders.pushOrderProblem(
                order, signingPublicKey: stringValue(userInfo["signing_public_key"]),
                holder: TaoSignedOrders.Holder(
                    accountID: identity.accountID, deviceID: context.deviceID,
                    signingPublicKey: identity.signingPublicKey, keyGeneration: identity.keyGeneration,
                    pinnedAdmin: context.serverAdminAccountID?.nilIfEmpty
                )
            )
        } ?? "the identity cannot be read"
        guard problem == nil, identity?.accountID == context.accountID, let order else {
            content.title = TaoNotificationText.appTitle
            content.body = String(localized: "The server asks to erase this device. Open TaoS.", comment: "push_wipe_unconfirmed")
            content.attachments = []
            return content
        }
        let by = order.orderedBy
        let acknowledgement = identity.flatMap {
            TaoWipe.acknowledgement(account: $0, deviceID: context.deviceID, serverURL: context.serverURL, clock: scope.clock)
        }
        let title = scope.title
        let notifications = TaoSpaceNotifications(scope), hasOthers = scope.mayHaveOtherAccounts()
        scope.shredKeys(keepingOthers: hasOthers)
        scope.eraseFolders(keepingOthers: hasOthers)
        scope.finishErase(by: by, title: title, keepingOthers: hasOthers)
        if hasOthers {
            // Files written out for a viewer say nothing about whose they are: they go whoever is erased.
            TaoTemporaryFiles.purgeDecrypted()
            await notifications.removeDelivered()
        } else {
            if let group = scope.places.appGroup {
                try? FileManager.default.removeItem(at: group.appendingPathComponent(TaoTemporaryFiles.groupFolderName, isDirectory: true))
            }
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
        await TaoWipe.send(acknowledgement)
        content.title = TaoNotificationText.appTitle
        content.subtitle = ""
        content.body = hasOthers
            ? String(localized: "The account “\(title ?? "")” was erased from this device.", comment: "space_erased: the notification of an order to erase one of several accounts")
            : String(localized: "TaoS was erased on this device.", comment: "push_wipe_done")
        content.sound = nil
        content.attachments = []
        return content
    }

    @available(iOS 15.0, *)
    private static func communicationNotificationContent(
        from content: UNMutableNotificationContent,
        senderName: String,
        senderAccountID: String,
        avatarURL: URL?,
        isWe: Bool,
        conversationID: String,
        conversationTitle: String
    ) async -> UNNotificationContent? {
        let avatarImage: INImage?
        if let avatarURL {
            avatarImage = await intentImage(from: avatarURL)
        } else {
            avatarImage = nil
        }
        let sender = INPerson(
            personHandle: INPersonHandle(value: senderAccountID, type: .unknown),
            nameComponents: nil,
            displayName: senderName,
            image: avatarImage,
            contactIdentifier: nil,
            customIdentifier: senderAccountID,
            isMe: false,
            suggestionType: .none
        )
        // A group conversation needs a name and more than one recipient besides the reader; We's
        // members are not in the push, so the group itself stands for them.
        let intent = INSendMessageIntent(
            recipients: isWe ? [sender, Self.groupPerson(conversationID, title: conversationTitle)] : nil,
            outgoingMessageType: .outgoingMessageText,
            content: content.body,
            speakableGroupName: isWe ? INSpeakableString(spokenPhrase: conversationTitle) : nil,
            conversationIdentifier: conversationID,
            serviceName: "TaoS",
            sender: sender,
            attachments: nil
        )
        return try? content.updating(from: intent)
    }

    /// The other recipient of a We or group notification's group intent.
    @available(iOS 15.0, *)
    private static func groupPerson(_ id: String, title: String) -> INPerson {
        INPerson(
            personHandle: INPersonHandle(value: id, type: .unknown),
            nameComponents: nil,
            displayName: title,
            image: nil,
            contactIdentifier: nil,
            customIdentifier: id,
            isMe: false,
            suggestionType: .none
        )
    }

    /// A bot's push picture through `TaoLinkPreviewFetcher.guardedImage` (the address checked at every
    /// hop, no cookies, at most 5 MiB), shrunk to a 600 px JPEG before it is attached: the extension
    /// has little memory.
    private static func guardedImageAttachment(from url: URL) async -> UNNotificationAttachment? {
        guard let data = await TaoLinkPreviewFetcher.guardedImage(url.absoluteString),
              let (jpeg, _, _) = TaoLinkPreviewFetcher.thumbnail(data) else { return nil }
        return inlineAttachment((jpeg, "jpg"))
    }

    private static let avatarMaxBytes = 2 * 1024 * 1024

    private static func intentImage(from url: URL) async -> INImage? {
        guard let (data, _) = try? await boundedGET(url: url, limit: avatarMaxBytes),
              !data.isEmpty else { return nil }
        return INImage(imageData: data)
    }

    /// Streams `url` up to `limit` bytes so an oversized response cannot OOM the 24 MiB extension.
    private static func boundedGET(url: URL, limit: Int) async throws -> (Data, URLResponse) {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse {
            guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        }
        if response.expectedContentLength > Int64(limit) {
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(Int(min(response.expectedContentLength, Int64(limit))))
        }
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit { throw URLError(.dataLengthExceedsMaximum) }
        }
        return (data, response)
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The URLs a push may make this extension fetch — the sender's avatar and `push_image_url`
    /// (docs/protocol.md "Messages") — and only over https: the broker refuses anything else, and
    /// so does the extension, in case a broker does not.
    private static func urlValue(_ value: Any?) -> URL? {
        guard let string = stringValue(value), let url = URL(string: string),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }
}
