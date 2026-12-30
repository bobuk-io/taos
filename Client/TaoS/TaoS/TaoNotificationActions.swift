//
//  TaoNotificationActions.swift
//  TaoS, TaoSiOS
//
//  docs/client.md "Reply and Mark as Read in a notification": the categories the system is given,
//  what an action's response asks for, and what the model does with it — in front or in the
//  background, started for this or running already.
//

import Foundation
import UserNotifications

/// What the person did with a message's notification besides tapping it.
nonisolated enum TaoNotificationAction: Equatable, Sendable {
    case reply(String)
    case read

    /// nil for a tap, a dismissal and any action of another category.
    init?(_ response: UNNotificationResponse) {
        self.init(identifier: response.actionIdentifier, text: (response as? UNTextInputNotificationResponse)?.userText)
    }

    init?(identifier: String, text: String?) {
        switch identifier {
        case TaoMessageNotification.replyAction: self = .reply(text ?? "")
        case TaoMessageNotification.readAction: self = .read
        default: return nil
        }
    }

    /// A tap on the notification itself.
    static func isTap(_ identifier: String) -> Bool { identifier == UNNotificationDefaultActionIdentifier }
}

/// The three categories of a message notification, registered at launch. On a locked phone the system
/// asks for the device's own authentication before either action.
nonisolated enum TaoNotificationCategories {
    static func all() -> Set<UNNotificationCategory> {
        #if os(iOS)
        let options: UNNotificationActionOptions = [.authenticationRequired]
        #else
        let options: UNNotificationActionOptions = []
        #endif
        let reply = UNTextInputNotificationAction(
            identifier: TaoMessageNotification.replyAction,
            title: String(localized: "Reply", comment: "docs/client.md \"Strings\""), options: options,
            textInputButtonTitle: String(localized: "Send", comment: "The button of the reply field in a notification"),
            textInputPlaceholder: String(localized: "notification.reply_placeholder", comment: "reply_placeholder: the empty reply field in a notification")
        )
        let read = UNNotificationAction(
            identifier: TaoMessageNotification.readAction,
            title: String(localized: "notification.mark_read", comment: "mark_read: an action of a message's notification"), options: options
        )
        func category(_ identifier: String, _ actions: [UNNotificationAction]) -> UNNotificationCategory {
            // The placeholder is a message notification's stand-in when the system hides previews.
            #if os(iOS)
            UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: TaoNotificationText.newMessage, options: [])
            #else
            UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [], options: [])
            #endif
        }
        return [
            category(TaoNotificationPrivacy.messageCategory, [reply, read]),
            category(TaoMessageNotification.readOnlyCategory, [read]),
            category(TaoMessageNotification.plainCategory, []),
        ]
    }
}

nonisolated enum TaoReplyDraft {
    /// A reply that waits as a draft goes after what was there, on a new line.
    static func joined(_ existing: String?, _ reply: String) -> String {
        guard let existing, !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return reply }
        return existing + "\n" + reply
    }
}

/// The local notifications an action can leave behind.
@MainActor
struct TaoActionNotices {
    var add: (UNNotificationRequest) -> Void
    var withdraw: (String) -> Void

    static let system = TaoActionNotices(
        add: { UNUserNotificationCenter.current().add($0) },
        withdraw: { identifier in
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        }
    )
    /// Demo, tests: the notification centre belongs to the installed app.
    static let silent = TaoActionNotices(add: { _ in }, withdraw: { _ in })

    /// Never `message`: a muted chat does not silence what the person's own action led to.
    nonisolated static let kind = "action"
    /// On a notification that was put back: it is listed again, without a banner or a sound.
    nonisolated static let restoredKey = "taos_restored"

    nonisolated static func isRestored(_ userInfo: [AnyHashable: Any]) -> Bool { userInfo[restoredKey] as? Bool == true }

    /// The original as it was, without a sound, where it was.
    static func restored(_ original: UNNotificationRequest) -> UNNotificationRequest? {
        guard let content = original.content.mutableCopy() as? UNMutableNotificationContent else { return nil }
        content.sound = nil
        content.interruptionLevel = .passive
        content.userInfo[restoredKey] = true
        return UNNotificationRequest(identifier: original.identifier, content: content, trigger: nil)
    }

    /// `scope`: the account it is about; its tap goes there (docs/client.md "Several accounts").
    static func notice(_ body: String, chatID: String, title: String, identifier: String, in scope: TaoAccountScope,
                       after delay: TimeInterval? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = scope.notificationThread(chatID)
        content.subtitle = scope.titleAmongSeveral ?? ""
        // Its tap opens the chat, by the same keys as a push.
        content.userInfo = ["kind": kind, "chat_id": chatID, "sender_account_id": chatID, TaoSpaceNotifications.slotKey: scope.slot]
        return UNNotificationRequest(
            identifier: identifier, content: content,
            trigger: delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        )
    }
}

/// An action's way to the model. Set by the app as it is created: an action may start the process
/// in the background, where no scene ever hands the delegate its model.
@MainActor
enum TaoNotificationActionRouter {
    /// Returns when the work is done; the system may suspend the process after that.
    static var handler: ((TaoNotificationAction, UNNotificationRequest) async -> Void)?
}

enum TaoNotificationReplyOutcome: Equatable {
    /// Blank, or no account that may act.
    case nothing
    case sent
    /// The row is in the outbox; the notice is there already.
    case stillPending
    /// Refused for good, or not sendable at all: the text is a failed row or the draft.
    case notSent
}

extension TaoSharedMessagingEngineModel {
    /// Whether a reply may go to the chat from its notification.
    func canReplyFromNotification(to contact: Contact) -> Bool {
        guard canWrite(to: contact.id), !contact.isTechnical else { return false }
        guard !contact.isSharedChat else { return true }
        return !isBlocked(contact.accountID) && !isFrozenContact(contact.accountID) && !isSendingPausedByKeyChange(contact.id)
    }

    /// `isLocked`: TaoS's own lock is due (docs/client.md "App lock").
    func handleNotificationAction(_ action: TaoNotificationAction, request: UNNotificationRequest, isLocked: Bool) async {
        let subject = TaoNotificationSubject(userInfo: request.content.userInfo)
        // A frozen, erased or departed account does nothing.
        guard subject.kind == TaoNotificationSubject.messageKind, let chatID = subject.chatID,
              account != nil, frozenNotice == nil else { return }
        // A process started for this has not read the kept list yet.
        restoreKeptBlockList()
        if !isLocked, await !mayActOnMessage(subject.messageID, chatID: chatID, request: request) {
            // Neither answered nor read; the words wait in the field, and the notification stays.
            if case .reply(let text) = action { return holdReply(text, chatID: chatID, isRefused: true) }
            if let restored = TaoActionNotices.restored(request) { actionNotices.add(restored) }
            return
        }
        switch action {
        case .reply(let text):
            if isLocked {
                holdReply(text, chatID: chatID)
            } else {
                await replyFromNotification(text, chatID: chatID, messageID: subject.messageID)
            }
        case .read:
            if isLocked {
                if let restored = TaoActionNotices.restored(request) { actionNotices.add(restored) }
            } else {
                await markReadFromNotification(chatID: chatID, messageID: subject.messageID)
            }
        }
    }

    /// A secret is neither answered nor marked read from its notification, and the server that chose the
    /// buttons cannot tell one (docs/client.md "Reply and Mark as Read in a notification"). It never
    /// becomes a message of the chat, so a message that is here is not one. One that is not here may be,
    /// unless the extension has read it.
    private func mayActOnMessage(_ messageID: String?, chatID: String, request: UNNotificationRequest) async -> Bool {
        guard let messageID, let owner = account?.accountID else { return false }
        func isHere() -> Bool { messagesByContact[chatID, default: []].contains { $0.transportMessageID == messageID } }
        await hydrateCachedMessagesIfNeeded()
        if isHere() { return true }
        // A process started for this has not asked the inbox yet.
        if !isHermeticLaunch { _ = try? await pollInboxOnceSingleFlight() }
        guard account?.accountID == owner else { return false }
        #if os(iOS)
        if request.content.userInfo[TaoMessageNotification.openedKey] as? Bool == true { return true }
        #endif
        return isHere()
    }

    /// Nothing is sent, now or by the unlock: the lock is due, or the message may be a secret. The text
    /// waits in the chat's field.
    private func holdReply(_ text: String, chatID: String, isRefused: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let contact = contacts.first(where: { $0.id == chatID }) else { return }
        appendToDraft(text, for: chatID)
        actionNotices.add(TaoActionNotices.notice(
            isRefused ? Self.replyNotSent : String(localized: "Unlock TaoS to send your reply.", comment: "unlock_to_reply: a notification"),
            chatID: chatID, title: contact.displayName, identifier: scope.notificationThread("unlock-\(chatID)"), in: scope
        ))
    }

    private static var replyNotSent: String {
        String(localized: "Your reply was not sent. Open the chat to try again.", comment: "reply_not_sent: a notification")
    }

    /// `noticeAfter`: how long the reply may be on its way before the person hears of it.
    @discardableResult
    func replyFromNotification(
        _ text: String, chatID: String, messageID: String?, noticeAfter: TimeInterval = 20
    ) async -> TaoNotificationReplyOutcome {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let contact = contacts.first(where: { $0.id == chatID }) else { return .nothing }
        let owner = account?.accountID
        // The cached messages first: a row added before them would take their place.
        await hydrateCachedMessagesIfNeeded()
        await readServerCapabilitiesForAction()
        guard account?.accountID == owner, owner != nil else { return .nothing }
        let identifier = "taos-reply-\(UUID().uuidString)"
        let body = Self.replyNotSent
        guard isOutboxOpen, canReplyFromNotification(to: contact), let clientMessageID = sendPlainMessage(text, to: contact) else {
            appendToDraft(text, for: chatID)
            actionNotices.add(TaoActionNotices.notice(body, chatID: chatID, title: contact.displayName, identifier: identifier, in: scope))
            return .notSent
        }
        // Handed to the system before the send: it comes even if the process is stopped meanwhile.
        actionNotices.add(TaoActionNotices.notice(body, chatID: chatID, title: contact.displayName, identifier: identifier, in: scope,
                                                  after: noticeAfter))
        // The row is on disk before anything is waited for.
        persistSnapshot(synchronously: true)
        async let read: Void = markReadFromNotification(chatID: chatID, messageID: messageID, isWholeChat: true)
        let state = await deliveryState(of: clientMessageID, chatID: chatID, within: noticeAfter)
        await read
        switch state {
        case .sent:
            actionNotices.withdraw(identifier)
            return .sent
        case .pending:
            return .stillPending
        case .blockedByPeer, .frozenPeer, nil:
            actionNotices.withdraw(identifier)
            actionNotices.add(TaoActionNotices.notice(body, chatID: chatID, title: contact.displayName, identifier: identifier + "-refused", in: scope))
            return .notSent
        }
    }

    private func deliveryState(of clientMessageID: String, chatID: String, within limit: TimeInterval) async -> TaoMessageDeliveryState? {
        let deadline = ContinuousClock.now + .seconds(limit)
        while true {
            let state = messagesByContact[chatID, default: []].last { $0.clientMessageID == clientMessageID }?.deliveryState
            guard state == .pending, ContinuousClock.now < deadline, !Task.isCancelled else { return state }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Reads the chat up to the message the notification shows, or — after a reply, or when that
    /// message is not here — up to the newest one this device holds.
    func markReadFromNotification(chatID: String, messageID: String?, isWholeChat: Bool = false) async {
        guard let owner = account?.accountID else { return }
        await hydrateCachedMessagesIfNeeded()
        await readServerCapabilitiesForAction()
        func shown() -> Message? {
            messageID.flatMap { id in messagesByContact[chatID, default: []].last { $0.transportMessageID == id } }
        }
        // A process started for this has not asked the inbox yet.
        if messageID != nil, shown() == nil, !isHermeticLaunch { _ = try? await pollInboxOnceSingleFlight() }
        guard account?.accountID == owner else { return }
        let newest = messagesByContact[chatID, default: []].compactMap(\.sortSequence).max()
        let upTo = isWholeChat ? newest : shown()?.sortSequence ?? newest
        readState.noteRead(chatID, upTo: upTo)
        if let upTo {
            applyReadStateRow(TaoReadStateRow(peerAccountID: chatID, serverSequence: upTo, unread: false))
        }
        clearDeliveredNotifications(for: chatID)
        await flushReadReports()
        persistSnapshot(synchronously: true)
    }

    /// What the start-up would have read by now; a process started for an action may not have.
    private func readServerCapabilitiesForAction() async {
        await readServerCapabilitiesIfUnknown()
        if serverCapabilities.contains(TaoReadStateTracker.capability) { supportsReadState = true }
    }
}
