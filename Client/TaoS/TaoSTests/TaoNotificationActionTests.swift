//
//  TaoNotificationActionTests.swift
//  TaoSTests
//
//  docs/client.md "Reply and Mark as Read in a notification": the lock's decision table, which
//  category a notification gets, and what each action does to the outbox, the draft and the read
//  position. No notification centre is reached: the notices go to a list.
//

import Foundation
import Testing
import UserNotifications
@testable import TaoS

struct TaoNotificationActionRuleTests {
    /// docs/client.md, the table of the app lock.
    @Test func theLockStandsWhenAColdStartWouldAsk() {
        func due(available: Bool = true, account: Bool = true, exempt: Bool = false, unlockedAgo: TimeInterval? = nil,
                 interval: TimeInterval = 3600, onScreen: Bool = false) -> Bool {
            let now: TimeInterval = 100_000
            return TaoAppLockPolicy(isAvailable: available, hasAccount: account, minInterval: interval,
                                    lastUnlockAt: unlockedAgo.map { now - $0 }, now: now, isExempt: exempt)
                .isDueForNotificationAction(at: now, isOnScreen: onScreen)
        }
        #expect(due())
        #expect(!due(available: false), "no passcode, no lock")
        #expect(!due(account: false))
        #expect(!due(exempt: true))
        #expect(!due(unlockedAgo: 3599))
        #expect(due(unlockedAgo: 3600))
        #expect(due(onScreen: true), "in front, but behind the lock")
    }

    @Test func onScreenAndUnlockedNeedsNothingEvenWithoutAnInterval() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: 0, now: 0)
        policy.didAuthenticate(at: 10)
        #expect(!policy.isDueForNotificationAction(at: 500, isOnScreen: true))
        #expect(policy.isDueForNotificationAction(at: 500, isOnScreen: false))
        let before = policy
        _ = policy.isDueForNotificationAction(at: 500, isOnScreen: false)
        #expect(policy == before, "asking is not an unlock")
    }

    @Test func theCategoryCarriesTheActions() throws {
        #expect(TaoMessageNotification.category(isKnownChat: true, canWrite: true, isSecret: false) == "taos.message")
        #expect(TaoMessageNotification.category(isKnownChat: true, canWrite: false, isSecret: false) == "taos.message.readonly")
        #expect(TaoMessageNotification.category(isKnownChat: false, canWrite: true, isSecret: false) == "taos.message.plain")
        #expect(TaoMessageNotification.category(isKnownChat: true, canWrite: true, isSecret: true) == "taos.message.plain")
        let all = Dictionary(uniqueKeysWithValues: TaoNotificationCategories.all().map { ($0.identifier, $0.actions) })
        #expect(all["taos.message"]?.map(\.identifier) == ["taos.reply", "taos.read"])
        #expect(all["taos.message"]?.first is UNTextInputNotificationAction)
        #expect(all["taos.message.readonly"]?.map(\.identifier) == ["taos.read"])
        #expect(all["taos.message.plain"]?.isEmpty == true)
        #expect(all.values.joined().allSatisfy { !$0.options.contains(.foreground) }, "it works in the background")
    }

    @Test func theResponseIsReadByItsIdentifier() {
        #expect(TaoNotificationAction(identifier: "taos.reply", text: "hi") == .reply("hi"))
        #expect(TaoNotificationAction(identifier: "taos.read", text: nil) == .read)
        #expect(TaoNotificationAction(identifier: UNNotificationDefaultActionIdentifier, text: nil) == nil)
        #expect(TaoNotificationAction(identifier: UNNotificationDismissActionIdentifier, text: nil) == nil)
        #expect(!TaoNotificationAction.isTap(UNNotificationDismissActionIdentifier))
    }

    @Test func aHeldReplyGoesAfterTheDraft() {
        #expect(TaoReplyDraft.joined(nil, "reply") == "reply")
        #expect(TaoReplyDraft.joined(" \n", "reply") == "reply")
        #expect(TaoReplyDraft.joined("started", "reply") == "started\nreply")
    }

    @Test func theExtensionsListKnowsMutesAndActions() throws {
        var directory = TaoNotificationDirectory()
        directory.contacts["anna"] = .init(name: "Anna")
        directory.contacts["ben"] = .init(name: "Ben")
        directory.groupTitles = ["grp_1": "Family"]
        directory.readOnlyChats = ["ben"]
        directory.mutes = ["anna": TaoChatMute(chatID: "anna", untilMs: 1_000_000, forever: false)]
        directory = try JSONDecoder().decode(TaoNotificationDirectory.self, from: JSON.data(directory))
        #expect(directory.isMuted("anna", at: Date(timeIntervalSince1970: 999)))
        #expect(!directory.isMuted("anna", at: Date(timeIntervalSince1970: 1000)))
        #expect(directory.category(chatID: "anna", isSecret: false) == "taos.message")
        #expect(directory.category(chatID: "anna", isSecret: true) == "taos.message.plain")
        #expect(directory.category(chatID: "ben", isSecret: false) == "taos.message.readonly")
        #expect(directory.category(chatID: "grp_1", isSecret: false) == "taos.message")
        #expect(directory.category(chatID: "stranger", isSecret: false) == "taos.message.plain")
        // As an app before this wrote it.
        let old = try JSONDecoder().decode(TaoNotificationDirectory.self, from: Data(#"{"contacts":{"anna":{"name":"Anna"}},"we_members":{}}"#.utf8))
        #expect(!old.isMuted("anna", at: .now) && old.category(chatID: "anna", isSecret: false) == "taos.message")
    }
}

@MainActor
struct TaoNotificationActionModelTests {
    private final class Notices {
        var added: [UNNotificationRequest] = []
        var withdrawn: [String] = []
        var bodies: [String] { added.map(\.content.body) }
    }

    private static let peer = TaoAccount.generate()
    private var chat: String { Self.peer.accountID }

    private func setup() -> (TaoClientModel, Notices) {
        let model = TaoClientModel(), notices = Notices()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Anna", chat, signingPublicKey: Self.peer.signingPublicKey)], messages: [])
        model.actionNotices = TaoActionNotices(add: { notices.added.append($0) }, withdraw: { notices.withdrawn.append($0) })
        for sequence in 101...103 {
            _ = model.debugReceiveMessage(contactID: chat, text: "m\(sequence)", clientMessageID: "c\(sequence)", sortSequence: sequence)
        }
        return (model, notices)
    }

    private func request(_ sequence: Int = 103, kind: String = "message") -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Anna"
        content.body = "m\(sequence)"
        content.sound = .default
        content.threadIdentifier = "taos-\(chat)"
        content.userInfo = ["kind": kind, "sender_account_id": chat, "message_id": "c\(sequence)-tx"]
        return UNNotificationRequest(identifier: "push-\(sequence)", content: content, trigger: nil)
    }

    private func outgoing(_ model: TaoClientModel) -> [TaoChatMessage] { model.messages(for: chat).filter(\.isOutgoing) }

    @Test func aReplyIsAPlainMessageAndReadsTheChat() async throws {
        let (model, notices) = setup()
        #expect(model.unreadCount(for: chat) == 3)
        await model.handleNotificationAction(.reply("  on my way \n"), request: request(), isLocked: false)
        let sent = try #require(outgoing(model).first)
        #expect(outgoing(model).count == 1 && sent.text == "on my way" && sent.deliveryState == .sent)
        #expect(sent.replyTo == nil && sent.threadRootMessageID == nil)
        #expect(model.unreadCount(for: chat) == 0)
        #expect(model.readState.pending[chat]?.serverSequence == 103)
        // The notice was scheduled before the send and taken back after it.
        #expect(notices.added.count == 1 && notices.withdrawn == notices.added.map(\.identifier))
        #expect((notices.added.first?.trigger as? UNTimeIntervalNotificationTrigger)?.timeInterval == 20)
    }

    @Test func aBlankReplyDoesNothing() async {
        let (model, notices) = setup()
        await model.handleNotificationAction(.reply(" \n"), request: request(), isLocked: false)
        await model.handleNotificationAction(.reply(" \n"), request: request(), isLocked: true)
        #expect(outgoing(model).isEmpty && notices.added.isEmpty && model.unreadCount(for: chat) == 3)
        #expect(model.draft(for: chat) == nil)
    }

    @Test func aLockedReplyWaitsAsTheDraftAndNothingIsSent() async throws {
        let (model, notices) = setup()
        var requests = 0
        model.debugSetRequestHandler { _, _, _ in requests += 1; throw TaoClientError.invalidURL }
        model.setDraftText("started", for: chat)
        await model.handleNotificationAction(.reply("the rest"), request: request(), isLocked: true)
        #expect(outgoing(model).isEmpty && requests == 0)
        #expect(model.draft(for: chat) == "started\nthe rest")
        #expect(model.unreadCount(for: chat) == 3 && model.readState.pending[chat] == nil)
        let notice = try #require(notices.added.first)
        #expect(notices.bodies == ["Unlock TaoS to send your reply."])
        #expect(notice.content.threadIdentifier == "taos-\(chat)")
        #expect(notice.content.userInfo["sender_account_id"] as? String == chat, "its tap opens the chat")
    }

    @Test func aLockedMarkAsReadPutsTheNotificationBackSilently() async throws {
        let (model, notices) = setup()
        await model.handleNotificationAction(.read, request: request(), isLocked: true)
        #expect(model.unreadCount(for: chat) == 3 && model.readState.pending[chat] == nil)
        let restored = try #require(notices.added.first)
        #expect(restored.identifier == "push-103" && restored.content.body == "m103" && restored.content.sound == nil)
        #expect(restored.content.userInfo["message_id"] as? String == "c103-tx", "its actions still work")
        #expect(TaoActionNotices.isRestored(restored.content.userInfo))
    }

    @Test func markAsReadStopsAtTheMessageShown() async {
        let (model, _) = setup()
        var cleared: [String] = []
        model.deliveredNotificationRemover = { cleared.append($0) }
        await model.handleNotificationAction(.read, request: request(102), isLocked: false)
        #expect(model.readState.pending[chat]?.serverSequence == 102)
        #expect(model.unreadCount(for: chat) == 1)
        #expect(cleared.contains(chat))
    }

    /// A secret never becomes a message of the chat, and the server that put the buttons there cannot
    /// tell one: what this device does not hold is neither answered nor read.
    @Test func aSecretIsNeitherAnsweredNorRead() async throws {
        let (model, notices) = setup()
        var cleared: [String] = []
        model.deliveredNotificationRemover = { cleared.append($0) }
        await model.handleNotificationAction(.read, request: request(999), isLocked: false)
        #expect(model.unreadCount(for: chat) == 3 && model.readState.pending[chat] == nil && cleared.isEmpty)
        let restored = try #require(notices.added.first)
        #expect(restored.identifier == "push-999" && restored.content.body == "m999", "put back as it came, nothing of it opened")
        #expect(TaoActionNotices.isRestored(restored.content.userInfo))

        await model.handleNotificationAction(.reply("ok"), request: request(999), isLocked: false)
        #expect(outgoing(model).isEmpty && model.draft(for: chat) == "ok" && model.unreadCount(for: chat) == 3)
        #expect(notices.added.last?.content.body == "Your reply was not sent. Open the chat to try again.")
    }

    @Test func aReplyThatCannotGoIsTheDraftAndANotice() async {
        let (model, notices) = setup()
        model.blockedAccountIDs = [chat]
        #expect(await model.replyFromNotification("hello", chatID: chat, messageID: nil) == .notSent)
        #expect(outgoing(model).isEmpty && model.draft(for: chat) == "hello")
        #expect(notices.bodies == ["Your reply was not sent. Open the chat to try again."] && notices.added.first?.trigger == nil)
    }

    @Test func aReplyStillPendingLeavesTheNoticeAndTheRow() async {
        let (model, notices) = setup()
        model.debugDeliversOutbox = true
        model.debugSetRequestHandler { _, _, _ in throw URLError(.notConnectedToInternet) }
        #expect(await model.replyFromNotification("hello", chatID: chat, messageID: nil, noticeAfter: 0.3) == .stillPending)
        #expect(outgoing(model).map(\.deliveryState) == [.pending])
        #expect(notices.added.count == 1 && notices.withdrawn.isEmpty)
    }

    @Test func aReplyRefusedForGoodSaysSoAtOnce() async throws {
        let (model, notices) = setup()
        model.debugDeliversOutbox = true
        model.debugSetRequestHandler { _, _, _ in
            try? await Task.sleep(for: .seconds(5))
            throw URLError(.timedOut)
        }
        async let outcome = model.replyFromNotification("hello", chatID: chat, messageID: nil)
        while model.debugOutboxMessageIDs.isEmpty { await Task.yield() }
        model.markBlockedByPeer(messageID: try #require(model.debugOutboxMessageIDs.first))
        #expect(await outcome == .notSent)
        #expect(notices.added.count == 2 && notices.added.last?.trigger == nil && notices.withdrawn.count == 1)
    }

    @Test func aFrozenOrAbsentAccountDoesNothing() async {
        let (model, notices) = setup()
        model.frozenNotice = TaoFrozenNotice()
        await model.handleNotificationAction(.reply("hello"), request: request(), isLocked: false)
        await model.handleNotificationAction(.read, request: request(), isLocked: false)
        await model.handleNotificationAction(.reply("hello"), request: request(), isLocked: true)
        #expect(outgoing(model).isEmpty && notices.added.isEmpty && model.draft(for: chat) == nil)
        #expect(model.unreadCount(for: chat) == 3)
        model.frozenNotice = nil
        await model.handleNotificationAction(.reply("hello"), request: request(kind: "system"), isLocked: false)
        #expect(outgoing(model).isEmpty, "a system message has no reply")
    }
}
