//
//  TaoClientModelTests.swift
//  TaoSTests
//
//  The macOS model additions of the redesign, run against a hermetic `TaoClientModel()` (the XCTest
//  host is a `.testHost` launch, so the model starts empty, writes no file and reaches no network).
//  Fixtures are installed through the DEBUG hooks of `TaoClientModel.swift`.
//
//  Step M1 covers G-01/G-34 (chat order), G-04 (chat pins), G-08 (mark unread), G-10 (bot typing),
//  G-17 (feedback and the activity log) and G-29 (no-chat selection); M3 the unread band and the
//  reaction summary; M4 the attachment temp files, the Quick Look window and the one player
//  (G-23/G-24/G-25). Later mac steps extend it.
//

import Foundation
import Testing
import UserNotifications
@testable import TaoS

@MainActor
struct TaoClientModelTests {

    // MARK: - Fixture

    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
    private static let dadID = "P2SH5ScqLBawmij6Gp7B4o31sQRwz0WV6WyYDahiNug"
    private static let peteID = "17AUxr4BLbz4O34eRYBAjCFlS4rUoYSkO3AaB6eMkyI"
    private static let annaID = "AnnaAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private static let weatherID = "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG"

    /// Mom (newest), Dad (older), Weather (oldest), plus two contacts with no messages at all:
    /// Uncle Pete and Anna Bot, so the name-ordered third block has something to order.
    private func makeModel() -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [
                .init("Mom", Self.momID),
                .init("Dad", Self.dadID),
                .init("Uncle Pete", Self.peteID),
                .init("Anna Bot", Self.annaID, isBot: true),
                .init("Weather", Self.weatherID, isBot: true),
            ],
            messages: [
                // Oldest first: the fixture's order is the causal order.
                .init(contactID: Self.weatherID, text: "Rain after 18:00", secondsAgo: 3_600),
                .init(contactID: Self.dadID, text: "Running late", isOutgoing: true, secondsAgo: 1_200),
                .init(contactID: Self.momID, text: "Are you coming at 7?", secondsAgo: 60),
            ],
            unread: [Self.momID: 2]
        )
        return model
    }

    private func names(_ contacts: [TaoContact]) -> [String] {
        contacts.map(\.displayName)
    }

    // MARK: - G-01 / G-34 chat list order

    @Test func chatListOrdersByActivityAndThenByNameForSilentContacts() {
        let model = makeModel()

        #expect(names(model.chatListContacts) == ["Mom", "Dad", "Weather", "Anna Bot", "Uncle Pete"])
        // Every contact appears exactly once, including the ones with no messages (G-34).
        #expect(model.chatListContacts.count == model.contacts.count)
    }

    @Test func pinnedChatsComeFirstMostRecentlyPinnedOnTop() {
        let model = makeModel()

        model.setChatPinned(Self.momID, true)
        model.setChatPinned(Self.weatherID, true)

        #expect(names(model.chatListContacts) == ["Weather", "Mom", "Dad", "Anna Bot", "Uncle Pete"])
    }

    @Test func contactsStayInInsertionOrderWhileTheChatListSorts() {
        let model = makeModel()
        let before = names(model.contacts)

        model.setChatPinned(Self.weatherID, true)
        _ = model.chatListContacts

        // `purgeContactLocally` restores by index, so `contacts` is never re-sorted (spec §7.2 G-01).
        #expect(names(model.contacts) == before)
    }

    @Test func lastChatMessageIsTheCausalLastIncludingThreadReplies() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [
                .init(contactID: Self.momID, text: "Dinner on Sunday?", secondsAgo: 600, clientMessageID: "root-1"),
                .init(contactID: Self.momID, text: "root reply", secondsAgo: 400),
                .init(
                    contactID: Self.momID,
                    text: "in the thread",
                    secondsAgo: 60,
                    threadRootMessageID: "root-1"
                ),
            ]
        )

        // The reply is hidden from the timeline but still moves the chat (kept preview semantics).
        #expect(model.lastChatMessage(for: Self.momID)?.text == "in the thread")
        #expect(model.messages(for: Self.momID).count == 2)
        #expect(model.lastActivityDate(for: Self.momID) == model.lastChatMessage(for: Self.momID)?.timestamp)
        #expect(model.lastActivityDate(for: Self.dadID) == nil)
    }

    @Test func rosterPreviewReadsTypingForAnEmptyStreamAndMessageForNothingVisible() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Weather", Self.weatherID, isBot: true), .init("Mom", Self.momID)],
            messages: [
                .init(contactID: Self.weatherID, text: "", secondsAgo: 10, isStreaming: true),
                .init(contactID: Self.momID, text: "", secondsAgo: 10),
            ]
        )

        #expect(model.lastMessage(for: Self.weatherID) == "typing…")
        // No text, no attachment, not streaming — the kept I-LIST-02 fallback, now on the Mac.
        #expect(model.lastMessage(for: Self.momID) == "Message")
    }

    // MARK: - G-04 chat pins

    @Test func pinningIsIdempotentAndUnpinningRemovesTheChat() {
        let model = makeModel()

        model.setChatPinned(Self.momID, true)
        model.setChatPinned(Self.momID, true)

        #expect(model.pinnedChatIDs == [Self.momID])
        #expect(model.isChatPinned(Self.momID))

        model.setChatPinned(Self.momID, false)
        model.setChatPinned(Self.momID, false)

        #expect(model.pinnedChatIDs.isEmpty)
        #expect(!model.isChatPinned(Self.momID))
    }

    @Test func repinningMovesAChatBackToTheTopOfThePinList() {
        let model = makeModel()

        model.setChatPinned(Self.momID, true)
        model.setChatPinned(Self.weatherID, true)
        model.setChatPinned(Self.momID, true)

        #expect(model.pinnedChatIDs == [Self.momID, Self.weatherID])
    }

    @Test func snapshotCarriesThePinnedChatIDs() throws {
        let model = makeModel()
        model.setChatPinned(Self.weatherID, true)
        model.setChatPinned(Self.momID, true)

        let json = try JSONSerialization.jsonObject(with: model.debugEncodeLegacySnapshot()) as? [String: Any]
        let pinned = json?["pinned_chat_ids"] as? [String]

        #expect(pinned == [Self.momID, Self.weatherID])
        // And it still decodes through the path `loadSnapshot()` uses.
        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(model.debugEncodeLegacySnapshot())
        #expect(decoded.contacts == 5)
    }

    // MARK: - G-08 mark as unread

    @Test func markChatUnreadShowsAtLeastOneAndNeverLowersAHigherCount() {
        let model = makeModel()

        model.markChatUnread(Self.dadID)
        #expect(model.unreadCount(for: Self.dadID) == 1)

        // Mom already has 2: marking unread must not reduce her badge.
        model.markChatUnread(Self.momID)
        #expect(model.unreadCount(for: Self.momID) == 2)

        model.markChatRead(Self.dadID)
        #expect(model.unreadCount(for: Self.dadID) == 0)
    }

    // MARK: - G-10 bot typing

    @Test func aStreamDeltaStartsTypingAndDoneStopsIt() {
        let model = makeModel()

        #expect(!model.isTyping(Self.weatherID))

        model.debugApplyStreamDelta(contactID: Self.weatherID, target: "stream-1", delta: "Fore")
        #expect(model.isTyping(Self.weatherID))
        #expect(model.typingContactIDs == [Self.weatherID])

        model.debugApplyStreamDone(contactID: Self.weatherID, target: "stream-1", text: "Forecast")
        #expect(!model.isTyping(Self.weatherID))
        #expect(model.typingContactIDs.isEmpty)
    }

    @Test func aStreamThatDiesWithoutDoneIsSweptAfterAMinute() {
        let model = makeModel()
        model.debugApplyStreamDelta(contactID: Self.weatherID, target: "stream-1", delta: "Fore")

        // Half a minute in, the stream is still alive.
        model.sweepStaleTyping(now: Date().addingTimeInterval(30))
        #expect(model.isTyping(Self.weatherID))

        model.sweepStaleTyping(now: Date().addingTimeInterval(TaoClientModel.typingStaleAfter + 1))
        #expect(!model.isTyping(Self.weatherID))
    }

    @Test func removingAContactStopsItsTyping() {
        let model = makeModel()
        model.debugApplyStreamDelta(contactID: Self.weatherID, target: "stream-1", delta: "Fore")

        _ = model.debugPurgeContactLocally(Self.weatherID)

        #expect(!model.isTyping(Self.weatherID))
    }

    // MARK: - G-17 feedback, sync phase, activity log

    @Test func reportWritesTheStatusAndPublishesAToast() {
        let model = makeModel()

        model.report("Removed Mom.", kind: .success, contactID: Self.momID)

        #expect(model.status == "Removed Mom.")
        #expect(model.feedback?.kind == .success)
        #expect(model.feedback?.contactID == Self.momID)
        #expect(model.feedback?.text == "Removed Mom.")
    }

    @Test func identicalMessagesWithinAMinuteCoalesceIntoOneToast() {
        let model = makeModel()

        model.report("Pin failed: offline", kind: .error)
        let first = model.feedback?.id
        model.report("Pin failed: offline", kind: .error)

        #expect(model.feedback?.id == first)

        // A different message always replaces the current toast.
        model.report("Unpinned.", kind: .success)
        #expect(model.feedback?.id != first)
        #expect(model.feedback?.message == "Unpinned.")
    }

    @Test func dismissingByIdOnlyClearsThatToast() {
        let model = makeModel()
        model.report("Pinned.", kind: .success)
        let stale = model.feedback?.id
        model.report("Unpinned.", kind: .success)

        model.dismissFeedback(stale ?? UUID())
        #expect(model.feedback?.message == "Unpinned.")

        model.dismissFeedback(model.feedback?.id ?? UUID())
        #expect(model.feedback == nil)
    }

    @Test func displayTextIsWhatTheToastShowsWhileTheCatalogueStringIsRecorded() {
        let model = makeModel()

        model.report("No new messages.", kind: .info, displayText: "Up to date")

        #expect(model.status == "No new messages.")
        #expect(model.feedback?.text == "Up to date")
        #expect(model.activity.entries.first?.text == "No new messages.")
    }

    @Test func theActivityLogKeepsTheLastHundredEntriesAndRecordsRepeats() {
        let model = makeModel()

        for index in 0..<120 {
            model.status = "Inbox failed: attempt \(index % 2)"
        }

        #expect(model.activity.entries.count == TaoActivityLog.capacity)
        // Newest first, and the repeats are all there (the log is the diagnostic surface).
        #expect(model.activity.entries.first?.text == "Inbox failed: attempt 1")
        #expect(model.activity.joined().split(separator: "\n").count == TaoActivityLog.capacity)
    }

    @Test func pushStatusIsRecordedWithItsPrefix() {
        let model = makeModel()

        model.pushNotificationStatus = "Push notifications ready."

        #expect(model.activity.entries.first?.text == "Push: Push notifications ready.")
    }

    @Test func syncPhaseStartsAtStartingAndIsSyncingUntilReady() {
        let model = makeModel()

        #expect(model.syncPhase == .starting)
        #expect(model.syncPhase.isSyncing)
        #expect(!TaoSyncPhase.ready.isSyncing)
    }

    // MARK: - G-29 no-chat

    @Test func activeChatContactIsNilForNoSelectionAndForADanglingID() {
        let model = makeModel()

        #expect(model.activeChatContact == nil)

        model.selectedContactID = "not-a-contact"
        #expect(model.activeChatContact == nil)

        model.selectedContactID = Self.momID
        #expect(model.activeChatContact?.displayName == "Mom")
    }

    @Test func removingTheSelectedChatClearsTheSelectionAndRestoreBringsItBack() {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.setChatPinned(Self.momID, true)

        let restore = model.debugPurgeContactLocally(Self.momID)

        // Changed (G-29): no `contacts.first` fallback after a removal.
        #expect(model.selectedContactID == nil)
        #expect(model.activeChatContact == nil)
        #expect(!model.contacts.contains { $0.id == Self.momID })
        #expect(model.pinnedChatIDs.isEmpty)

        restore()

        #expect(model.selectedContactID == Self.momID)
        #expect(model.contacts.map(\.id).firstIndex(of: Self.momID) == 0)
        #expect(model.pinnedChatIDs == [Self.momID])
        #expect(model.unreadCount(for: Self.momID) == 2)
    }

    @Test func removingAnotherChatLeavesTheSelectionAlone() {
        let model = makeModel()
        model.selectedContactID = Self.momID

        _ = model.debugPurgeContactLocally(Self.dadID)

        #expect(model.selectedContactID == Self.momID)
    }

    // MARK: - G-13 / G-32 contact helpers

    @Test func contactsKnowWhetherTheyAreBotsAndHowToInitialThemselves() {
        let model = makeModel()
        let mom = model.contacts.first { $0.id == Self.momID }
        let weather = model.contacts.first { $0.id == Self.weatherID }

        #expect(mom?.isBot == false)
        #expect(weather?.isBot == true)
        #expect(mom?.initials == "M")
        // Two words → two letters (the iOS rule, now on the Mac too).
        #expect(model.contacts.first { $0.id == Self.peteID }?.initials == "UP")
    }

    // MARK: - G-16 Contact Info (step M2)

    /// The fixture's first contact always gets the same demo key (`keySeed` 200), so its fingerprint
    /// is a fixed vector: SHA-256 of the raw key, 8 groups of 4 uppercase hex over two lines.
    @Test func keyFingerprintIsTheFixedVectorOfTheContactsKey() throws {
        let model = makeModel()
        let mom = try #require(model.contacts.first { $0.id == Self.momID })

        let fromTheKey = TaoKeyFingerprint.format(try Data(base64URL: mom.encryptionPublicKey))
        #expect(model.keyFingerprint(for: Self.momID) == "CBAB BF22 EC32 A887\nDDAA 059B 9085 C1AA")
        #expect(model.keyFingerprint(for: Self.momID) == fromTheKey)
        // An unknown contact and an undecodable key have no fingerprint to compare, rather than a
        // wrong one (§4.15).
        #expect(model.keyFingerprint(for: "not-a-contact") == nil)
        // No account in a hermetic model, so nothing of my own to show either.
        #expect(model.ownKeyFingerprint == nil)
    }

    @Test func sharedItemsIncludeThreadRepliesAndComeNewestFirst() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID), .init("Dad", Self.dadID)],
            messages: [
                .init(
                    contactID: Self.momID,
                    text: "Dinner on Sunday?",
                    secondsAgo: 900,
                    clientMessageID: "root-1"
                ),
                .init(contactID: Self.momID, text: "", secondsAgo: 800, imageFilename: "old.jpg"),
                .init(contactID: Self.momID, text: "", secondsAgo: 700, fileFilename: "tickets.pdf"),
                .init(contactID: Self.momID, text: "", secondsAgo: 600, audioFilename: "note.wav"),
                // A photo and a voice note that live inside the thread: shared items list them too.
                .init(
                    contactID: Self.momID,
                    text: "",
                    secondsAgo: 300,
                    threadRootMessageID: "root-1",
                    imageFilename: "in-thread.jpg"
                ),
                .init(contactID: Self.momID, text: "", secondsAgo: 100, imageFilename: "new.jpg"),
                // Another chat's photo never leaks into this one.
                .init(contactID: Self.dadID, text: "", secondsAgo: 50, imageFilename: "dad.jpg"),
            ]
        )

        #expect(model.sharedMedia(for: Self.momID).compactMap { $0.image?.filename }
            == ["new.jpg", "in-thread.jpg", "old.jpg"])
        #expect(model.sharedFiles(for: Self.momID).compactMap { $0.file?.filename } == ["tickets.pdf"])
        #expect(model.voiceNotes(for: Self.momID).compactMap { $0.audio?.filename } == ["note.wav"])
        #expect(model.sharedMedia(for: Self.dadID).compactMap { $0.image?.filename } == ["dad.jpg"])
        #expect(model.sharedFiles(for: Self.peteID).isEmpty)
    }

    @Test func aPinOnAThreadReplyOpensThatThreadAndTargetsTheReply() throws {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [
                .init(
                    contactID: Self.momID,
                    text: "Dinner on Sunday?",
                    secondsAgo: 900,
                    clientMessageID: "root-1"
                ),
                .init(
                    contactID: Self.momID,
                    text: "Bring the pie",
                    secondsAgo: 300,
                    clientMessageID: "reply-1",
                    threadRootMessageID: "root-1"
                ),
            ]
        )
        model.selectedContactID = Self.momID
        let root = try #require(model.messages(for: Self.momID).first)
        let reply = try #require(model.threadMessages(for: root).first)
        model.pinsByContact[Self.momID] = [
            TaoPinnedMessage(
                pinID: "pin-reply",
                clientMessageID: "reply-1",
                transportMessageID: nil,
                pinnedAt: Date()
            ),
        ]

        model.jumpToPin(model.pins(for: Self.momID)[0], contactID: Self.momID)

        // UX-16: the thread opens and the target is left for the thread view to consume.
        #expect(model.selectedThreadRootMessageID == root.id)
        #expect(model.scrollTargetMessageID == reply.id)
        #expect(model.pinnedMessage(model.pins(for: Self.momID)[0], contactID: Self.momID)?.id == reply.id)
    }

    @Test func aPinWithNothingToJumpToReportsItAsAnError() {
        let model = makeModel()
        model.pinsByContact[Self.momID] = [
            TaoPinnedMessage(
                pinID: "pin-missing",
                clientMessageID: "not-here",
                transportMessageID: nil,
                pinnedAt: Date()
            ),
        ]

        model.jumpToPin(model.pins(for: Self.momID)[0], contactID: Self.momID)

        #expect(model.scrollTargetMessageID == nil)
        #expect(model.feedback?.kind == .error)
        #expect(model.feedback?.text == "Pinned message is not loaded.")
        // Scoped to the chat it happened in (§4.21), and the Activity log has it verbatim.
        #expect(model.feedback?.contactID == Self.momID)
        #expect(model.status == "Pinned message is not loaded.")
    }

    // MARK: - G-07 unread separator (M3)

    /// A hermetic model with no unread at all: the G-07 tests drive the real delivery path, because
    /// an anchor is set by the count going 0 → 1 and by nothing else.
    private func makeReadModel() -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [
                .init("Mom", Self.momID),
                .init("Dad", Self.dadID),
                .init("Weather", Self.weatherID, isBot: true),
            ],
            messages: [
                .init(contactID: Self.momID, text: "See you at 7", isOutgoing: true, secondsAgo: 600),
                .init(contactID: Self.dadID, text: "Running late", isOutgoing: true, secondsAgo: 600),
            ]
        )
        return model
    }

    @Test func theFirstUnreadMessageBecomesTheBandWhenTheChatIsRead() {
        let model = makeReadModel()

        let first = model.debugReceiveMessage(contactID: Self.momID, text: "Are you coming at 7?")
        let second = model.debugReceiveMessage(contactID: Self.momID, text: "Dad says hi")

        #expect(model.unreadCount(for: Self.momID) == 2)
        // The anchor is the message the count went 0 → 1 on, and the second one does not move it.
        #expect(model.debugFirstUnreadAnchor(for: Self.momID) == first)
        #expect(model.debugFirstUnreadAnchor(for: Self.momID) != second)
        // Nothing is shown until the chat is opened.
        #expect(model.unreadSeparatorMessageID(for: Self.momID) == nil)

        model.markChatRead(Self.momID)

        #expect(model.unreadSeparatorMessageID(for: Self.momID) == first)
        #expect(model.unreadCount(for: Self.momID) == 0)
        // The anchor is consumed: reading again cannot resurrect the same band.
        #expect(model.debugFirstUnreadAnchor(for: Self.momID) == nil)
    }

    @Test func anUnreadThreadReplyAnchorsItsRoot() throws {
        let model = makeReadModel()
        let rootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        model.markChatRead(Self.momID)
        model.clearUnreadSeparator(for: Self.momID)

        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        model.markChatRead(Self.momID)

        // The band is drawn above a row the timeline shows — a reply is not one (§4.7.6).
        #expect(model.unreadSeparatorMessageID(for: Self.momID) == rootID)
        #expect(model.unreadSeparatorIsThreadReply(for: Self.momID))
    }

    /// The wording follows how the unread run **began**, not what the anchor has collected since: a
    /// root that arrived unread and only later got replies is still "Unread Messages" (§4.7.6).
    @Test func anUnreadRootThatLaterGetsRepliesStillReadsUnreadMessages() {
        let model = makeReadModel()
        let rootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        // The replies arrive while the chat is open, so they add nothing to the unread run.
        model.selectedContactID = Self.momID
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        model.selectedContactID = nil
        model.markChatRead(Self.momID)

        #expect(model.unreadSeparatorMessageID(for: Self.momID) == rootID)
        #expect(!model.unreadSeparatorIsThreadReply(for: Self.momID))
    }

    /// A band belongs to the chat it was made in: the wording is cleared with it.
    @Test func clearingABandAlsoClearsItsWording() {
        let model = makeReadModel()
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        model.markChatRead(Self.momID)
        model.clearUnreadSeparator(for: Self.momID)
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        model.markChatRead(Self.momID)

        #expect(model.unreadSeparatorIsThreadReply(for: Self.momID))

        model.clearUnreadSeparator(for: Self.momID)

        #expect(!model.unreadSeparatorIsThreadReply(for: Self.momID))
    }

    @Test func markChatReadMovesOnlyThatChatsAnchor() {
        let model = makeReadModel()
        model.debugReceiveMessage(contactID: Self.momID, text: "Are you coming at 7?")
        model.debugReceiveMessage(contactID: Self.dadID, text: "Traffic on the bridge")

        model.markChatRead(Self.momID)

        #expect(model.unreadSeparatorMessageID(for: Self.momID) != nil)
        #expect(model.unreadSeparatorMessageID(for: Self.dadID) == nil)
        #expect(model.debugFirstUnreadAnchor(for: Self.dadID) != nil)
        #expect(model.unreadCount(for: Self.dadID) == 1)
    }

    @Test func clearingABandIsScopedToOneChat() {
        let model = makeReadModel()
        model.debugReceiveMessage(contactID: Self.momID, text: "Are you coming at 7?")
        model.debugReceiveMessage(contactID: Self.dadID, text: "Traffic on the bridge")
        model.markChatRead(Self.momID)
        model.markChatRead(Self.dadID)

        model.clearUnreadSeparator(for: Self.momID)

        #expect(model.unreadSeparatorMessageID(for: Self.momID) == nil)
        #expect(model.unreadSeparatorMessageID(for: Self.dadID) != nil)
    }

    @Test func aChatMarkedUnreadByHandHasNoBand() {
        let model = makeReadModel()

        model.markChatUnread(Self.momID)
        model.markChatRead(Self.momID)

        // G-08 invents no message, so there is nothing to anchor a band to.
        #expect(model.unreadSeparatorMessageID(for: Self.momID) == nil)
    }

    @Test func theSelectedChatNeverCountsUnreadAndNeverAnchors() {
        let model = makeReadModel()
        model.selectedContactID = Self.momID

        model.debugReceiveMessage(contactID: Self.momID, text: "Are you coming at 7?")

        #expect(model.unreadCount(for: Self.momID) == 0)
        #expect(model.debugFirstUnreadAnchor(for: Self.momID) == nil)
    }

    /// macOS used to ignore stream-created messages, so a streaming bot produced no unread at all
    /// (spec §7.2 G-07).
    @Test func aStreamCreatedMessageCountsAsUnreadAndAnchorsTheBand() {
        let model = makeReadModel()

        model.debugApplyStreamDelta(contactID: Self.weatherID, target: "stream-1", delta: "Rain ")

        #expect(model.unreadCount(for: Self.weatherID) == 1)
        let anchor = model.debugFirstUnreadAnchor(for: Self.weatherID)
        #expect(anchor != nil)
        #expect(model.messages(for: Self.weatherID).last?.id == anchor)

        // A second delta into the same message is the same message: it must not count twice.
        model.debugApplyStreamDelta(contactID: Self.weatherID, target: "stream-1", delta: "after 18:00")
        #expect(model.unreadCount(for: Self.weatherID) == 1)
    }

    @Test func snapshotCarriesTheFirstUnreadAnchors() throws {
        let model = makeReadModel()
        let first = model.debugReceiveMessage(contactID: Self.momID, text: "Are you coming at 7?")

        let data = try model.debugEncodeLegacySnapshot()
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let anchors = json?["first_unread_by_contact"] as? [String: String]

        #expect(anchors?[Self.momID] == first.uuidString)
        // And the snapshot still decodes through the path `loadSnapshot()` uses (the new key is
        // Optional, so a pre-redesign file is unaffected — see TaoSnapshotCompatibilityTests).
        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(data)
        #expect(decoded.contacts == 3)
    }

    // MARK: - Thread reply notices (§4.7.6 banner)

    /// A reply into a thread of the open chat counts no unread (G-09) and moves no root the
    /// timeline follows — the notice is what keeps it visible.
    @Test func aReplyIntoAnUnseenThreadOfTheOpenChatRaisesANotice() throws {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        let rootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)

        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "And wine?",
            clientMessageID: "reply-2",
            threadRootMessageID: "root-1"
        )

        // The unread count is still suppressed — the notice is a separate signal.
        #expect(model.unreadCount(for: Self.momID) == 0)
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 2)
        let root = try #require(model.message(localID: rootID))
        #expect(model.hasThreadReplyNotice(for: root))
    }

    @Test func aReplyIntoTheOpenThreadRaisesNoNotice() throws {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        let rootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        model.openThread(for: try #require(model.message(localID: rootID)))

        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )

        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)
    }

    @Test func openingAThreadClearsItsNotice() throws {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        let rootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 1)

        let root = try #require(model.message(localID: rootID))
        model.openThread(for: root)

        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)
        #expect(!model.hasThreadReplyNotice(for: root))
    }

    @Test func readingTheChatClearsItsNotices() {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 1)

        model.markChatRead(Self.momID)

        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)
    }

    @Test func jumpingToANoticeOpensTheThreadAndTargetsItsRoot() {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        let rootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )

        model.jumpToThreadNotice(contactID: Self.momID)

        #expect(model.selectedThreadRootMessageID == rootID)
        #expect(model.scrollTargetMessageID == rootID)
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)
    }

    /// With notices on two threads, the jump takes the freshest one and leaves the other.
    @Test func jumpingToANoticePicksTheFreshestThread() {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )
        let secondRootID = model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Movie on Saturday?",
            clientMessageID: "root-2"
        )
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1",
            secondsAgo: 60
        )
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Which one?",
            clientMessageID: "reply-2",
            threadRootMessageID: "root-2"
        )

        model.jumpToThreadNotice(contactID: Self.momID)

        #expect(model.selectedThreadRootMessageID == secondRootID)
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 1)
    }

    @Test func anOutgoingReplyRaisesNoNotice() {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "Dinner on Sunday?",
            clientMessageID: "root-1"
        )

        // A self-sync copy of our own reply from a sibling device is not news.
        model.debugReceiveMessage(
            contactID: Self.momID,
            text: "I'll bring the pie",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1",
            isOutgoing: true
        )

        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)
    }

    // MARK: - Threads list (§4.7.2)

    /// Threads come by their newest reply, newest first; a root nobody answered is no thread.
    @Test func theThreadsListPutsTheLatestAnsweredThreadFirst() throws {
        let model = makeReadModel()
        let dinnerID = model.debugReceiveMessage(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "root-1")
        let movieID = model.debugReceiveMessage(contactID: Self.momID, text: "Movie on Saturday?", clientMessageID: "root-2")
        model.debugReceiveMessage(contactID: Self.momID, text: "Lunch?", clientMessageID: "root-3")
        model.debugReceiveMessage(contactID: Self.momID, text: "Pie?", clientMessageID: "reply-1", threadRootMessageID: "root-1")
        model.debugReceiveMessage(contactID: Self.momID, text: "Which one?", clientMessageID: "reply-2", threadRootMessageID: "root-2")
        let wineID = model.debugReceiveMessage(contactID: Self.momID, text: "And wine?", clientMessageID: "reply-3", threadRootMessageID: "root-1")

        let threads = model.recentThreads(for: Self.momID)

        #expect(threads.map(\.root.id) == [dinnerID, movieID])
        #expect(threads.map(\.replyCount) == [2, 1])
        #expect(threads.first?.latestReply.id == wineID)
        // Another chat's threads stay in that chat.
        #expect(model.recentThreads(for: Self.dadID).isEmpty)
    }

    /// "Latest" is the place in the chat's causal order, as the thread views order replies — not
    /// the sender's clock, which can be off.
    @Test func theCausalOrderRanksThreadsNotTheSendersClock() {
        let model = makeReadModel()
        let dinnerID = model.debugReceiveMessage(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "root-1", secondsAgo: 900, sortSequence: 1)
        let movieID = model.debugReceiveMessage(contactID: Self.momID, text: "Movie on Saturday?", clientMessageID: "root-2", secondsAgo: 800, sortSequence: 2)
        model.debugReceiveMessage(contactID: Self.momID, text: "Pie?", clientMessageID: "reply-1", threadRootMessageID: "root-1", secondsAgo: 0, sortSequence: 10)
        model.debugReceiveMessage(contactID: Self.momID, text: "Which one?", clientMessageID: "reply-2", threadRootMessageID: "root-2", secondsAgo: 600, sortSequence: 11)

        #expect(model.recentThreads(for: Self.momID).map(\.root.id) == [movieID, dinnerID])
    }

    @Test func theThreadsListHoldsEightThreadsAtMost() {
        let model = makeReadModel()
        var rootIDs: [UUID] = []
        for index in 1...10 {
            rootIDs.append(model.debugReceiveMessage(contactID: Self.momID, text: "Question \(index)", clientMessageID: "root-\(index)"))
        }
        for index in 1...10 {
            model.debugReceiveMessage(contactID: Self.momID, text: "Answer \(index)", clientMessageID: "reply-\(index)", threadRootMessageID: "root-\(index)")
        }

        #expect(TaoUIThreadsList.limit == 8)
        #expect(model.recentThreads(for: Self.momID).map(\.root.id) == Array(rootIDs.reversed().prefix(8)))
    }

    /// A reply whose root is not in the local history has no thread to open, so it lists nothing.
    @Test func aReplyWithoutItsRootListsNoThread() {
        let model = makeReadModel()
        model.debugReceiveMessage(contactID: Self.momID, text: "Orphan", clientMessageID: "reply-1", threadRootMessageID: "gone")

        #expect(model.recentThreads(for: Self.momID).isEmpty)
    }

    /// A pick opens the thread and sends the timeline to its root, as the reply banner's jump does.
    @Test func pickingAThreadOpensItAndTargetsItsRoot() throws {
        let model = makeReadModel()
        model.selectedContactID = Self.momID
        let rootID = model.debugReceiveMessage(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "root-1")
        let replyID = model.debugReceiveMessage(contactID: Self.momID, text: "Pie?", clientMessageID: "reply-1", threadRootMessageID: "root-1")
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 1)

        // A reply is no root: nothing opens.
        model.jumpToThread(try #require(model.message(localID: replyID)))
        #expect(model.selectedThreadRootMessageID == nil)
        #expect(model.scrollTargetMessageID == nil)

        model.jumpToThread(try #require(model.recentThreads(for: Self.momID).first).root)

        #expect(model.selectedThreadRootMessageID == rootID)
        #expect(model.scrollTargetMessageID == rootID)
        #expect(model.threadReplyNoticeCount(for: Self.momID) == 0)
    }

    // MARK: - Edits and streams only from the author

    /// An edit rewrites a message's text, so only the message's author may send one: the peer for
    /// its own messages, our account (a sibling device's self-sync copy) for ours. Before this, any
    /// edit naming a message's id was applied — a peer could rewrite our messages on our screen.
    @Test func anEditIsAppliedOnlyWhenTheAuthorSentIt() throws {
        let model = TaoClientModel()
        let me = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [
                .init(contactID: Self.momID, text: "See you at 7", isOutgoing: true, clientMessageID: "mine"),
                .init(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "theirs"),
            ]
        )
        func text(_ id: String) -> String? {
            model.messages(for: Self.momID).first(where: { $0.clientMessageID == id })?.text
        }

        // The peer cannot rewrite our message…
        model.debugApplyEdit(contactID: Self.momID, target: "mine", text: "I'm not coming", actorAccountID: Self.momID)
        #expect(text("mine") == "See you at 7")
        // …and our own account cannot rewrite the peer's.
        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "No dinner", actorAccountID: me)
        #expect(text("theirs") == "Dinner on Sunday?")

        // Each author can edit their own: the peer's edit, and our sibling device's self-sync edit.
        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Dinner on Saturday?", actorAccountID: Self.momID)
        #expect(text("theirs") == "Dinner on Saturday?")
        model.debugApplyEdit(contactID: Self.momID, target: "mine", text: "See you at 8", actorAccountID: me)
        #expect(text("mine") == "See you at 8")
        let everyMessageEdited = model.messages(for: Self.momID).allSatisfy { $0.isEdited }
        #expect(everyMessageEdited)
    }

    /// A stream is the same kind of rewrite: its "done" replaces the text. A peer's stream that
    /// names our message must leave it alone, while a bot's own stream still works.
    @Test func aPeersStreamCannotRewriteOurMessage() throws {
        let model = TaoClientModel()
        let me = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [
                .init(contactID: Self.momID, text: "See you at 7", isOutgoing: true, clientMessageID: "mine"),
            ]
        )

        model.debugApplyStreamDelta(contactID: Self.momID, target: "mine", delta: " — cancelled")
        model.debugApplyStreamDone(contactID: Self.momID, target: "mine", text: "Cancelled")

        let messages = model.messages(for: Self.momID)
        #expect(messages.count == 1)
        #expect(messages.first?.text == "See you at 7")
        #expect(messages.first?.isStreaming == false)

        // A self-sync stream never creates a message in the peer's name: the self-synced anchor
        // creates ours first, so a missing target from our own account is not a message to invent.
        model.debugApplyStreamDelta(contactID: Self.momID, target: "orphan", delta: "Hi", actorAccountID: me)
        model.debugApplyStreamDone(contactID: Self.momID, target: "orphan", text: "Hi", actorAccountID: me)
        #expect(model.messages(for: Self.momID).count == 1)

        // The peer's own new stream still creates and finishes its message.
        model.debugApplyStreamDone(contactID: Self.momID, target: "their-stream", text: "Forecast")
        let streamed = model.messages(for: Self.momID).first { $0.clientMessageID == "their-stream" }
        #expect(streamed?.text == "Forecast")
    }

    /// A voice note gets the logical id every other outgoing kind has, so reactions, edits and
    /// thread replies can name it on every copy rather than by a per-copy transport id.
    @Test func aVoiceNoteIsSentWithAClientMessageID() async throws {
        let model = TaoClientModel()
        model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Mom", Self.momID)], messages: [])
        let note = TaoAudioAttachment(filename: "voice.wav", mimeType: "audio/wav", data: Self.silentWAV(seconds: 0.2))

        await model.sendVoiceMessage(note, to: Self.momID)

        let sent = try #require(model.messages(for: Self.momID).last)
        #expect(sent.audio != nil)
        #expect(sent.clientMessageID?.isEmpty == false)
        #expect(sent.targetMessageID == sent.clientMessageID)
    }

    // MARK: - G-36 who reacted (M3)

    @Test func reactionSummaryNamesYouFirstAndOrdersByCount() throws {
        let model = TaoClientModel()
        let me = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID), .init("Dad", Self.dadID)],
            messages: [
                .init(
                    contactID: Self.momID,
                    text: "Dinner on Sunday?",
                    reactions: [
                        // Two accounts on the heart, one on the laugh: the heart leads.
                        "❤️": [me, Self.momID],
                        "😂": ["nobody-in-the-roster"],
                    ]
                ),
            ]
        )
        let message = try #require(model.messages(for: Self.momID).first)

        let summary = model.reactionSummary(for: message)

        #expect(summary.map(\.emoji) == ["❤️", "😂"])
        #expect(summary[0].count == 2)
        #expect(summary[0].includesMe)
        #expect(summary[0].reactorNames == ["You", "Mom"])
        #expect(summary[0].joinedNames == "You and Mom")
        #expect(summary[1].includesMe == false)
        // An account that is not in the roster reads as its short id, never as a raw key.
        #expect(summary[1].reactorNames == [shortAccount("nobody-in-the-roster")])
    }

    @Test func reactionSummaryFallsBackToTheQuickSetOrderOnATie() throws {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [
                .init(
                    contactID: Self.momID,
                    text: "Dinner on Sunday?",
                    // Same count everywhere: 👍 ❤️ 😂 is the quick-set order, "🦄" is not in it.
                    reactions: ["😂": [Self.momID], "🦄": [Self.momID], "👍": [Self.momID]]
                ),
            ]
        )
        let message = try #require(model.messages(for: Self.momID).first)

        #expect(model.reactionSummary(for: message).map(\.emoji) == ["👍", "😂", "🦄"])
    }

    @Test func aMessageWithoutReactionsHasNoChips() throws {
        let model = makeModel()
        let message = try #require(model.messages(for: Self.momID).first)

        #expect(model.reactionSummary(for: message).isEmpty)
    }

    // MARK: - G-23 attachment temp files

    /// A short, **silent** 16-bit mono WAV — real audio the player can open, with nothing to hear
    /// while a test plays it.
    private static func silentWAV(seconds: Double) -> Data {
        let sampleRate = 8_000
        let frames = Int(Double(sampleRate) * seconds)
        var data = Data()
        func put32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        put32(UInt32(36 + frames * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        put32(16)
        put16(1)
        put16(1)
        put32(UInt32(sampleRate))
        put32(UInt32(sampleRate * 2))
        put16(2)
        put16(16)
        data.append(contentsOf: Array("data".utf8))
        put32(UInt32(frames * 2))
        data.append(Data(count: frames * 2))
        return data
    }

    @Test func aTemporaryFileIsWrittenOncePerContentHash() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaoAttachmentFileStore(folder: folder), data = Data("cached-once".utf8)

        let first = try await store.url(for: data, filename: "Tickets.pdf")
        #expect(FileManager.default.fileExists(atPath: first.path))
        // A sentinel that only survives if the second call does not rewrite the file.
        try Data("sentinel".utf8).write(to: first)

        let second = try await store.url(for: data, filename: "Tickets.pdf")

        #expect(second == first)
        #expect(try Data(contentsOf: second) == Data("sentinel".utf8))
    }

    @Test func theSameNameWithDifferentBytesGetsItsOwnDirectory() async throws {
        let model = TaoClientModel()
        let stamp = UUID().uuidString
        let one = TaoFileAttachment(filename: "Notes.txt", mimeType: "text/plain", data: Data("one-\(stamp)".utf8))
        let two = TaoFileAttachment(filename: "Notes.txt", mimeType: "text/plain", data: Data("two-\(stamp)".utf8))

        let first = try await model.temporaryFileURL(for: one)
        let second = try await model.temporaryFileURL(for: two)

        #expect(first != second)
        #expect(first.lastPathComponent == second.lastPathComponent)
        try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
    }

    @Test func temporaryFileNamesAreSanitised() async throws {
        // Separators, a colon and a leading dot would all escape the one path component the store
        // owns (spec §7.2 G-23 "sanitized filename").
        #expect(TaoAttachmentFileStore.sanitized("../../etc/passwd") == "passwd")
        #expect(TaoAttachmentFileStore.sanitized("a:b\\c.pdf") == "a-b-c.pdf")
        #expect(TaoAttachmentFileStore.sanitized(".hidden") == "hidden")
        #expect(TaoAttachmentFileStore.sanitized("   ") == "attachment")
        #expect(TaoAttachmentFileStore.sanitized("") == "attachment")

        let model = TaoClientModel()
        let file = TaoFileAttachment(
            filename: "../../Report: final.pdf",
            mimeType: "application/pdf",
            data: Data("sanitised-\(UUID().uuidString)".utf8)
        )
        let url = try await model.temporaryFileURL(for: file)

        #expect(url.lastPathComponent == "Report- final.pdf")
        // `<root>/<hash>/<file>`, where the root is `…/TaoSAttachments/<bundle id>[.hermetic]` — the
        // scope segment is what keeps a demo or test launch's purge out of the owner's app's staging
        // area (both are unsandboxed, so `temporaryDirectory` is the shared per-user `$TMPDIR`, and
        // the XCTest host carries the app's own bundle id).
        #expect(url.deletingLastPathComponent().deletingLastPathComponent().path
                == TaoAttachmentFileStore.shared.root.path)
        #expect(url.path.contains("/\(TaoAttachmentFileStore.directoryName)/"))
        // This target always runs hermetic, so the suffix must be there.
        #expect(TaoClientLaunchEnvironment.current.isHermetic)
        #expect(TaoAttachmentFileStore.shared.root.lastPathComponent
                == "\(Bundle.main.bundleIdentifier ?? "TaoS").hermetic")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    // MARK: - G-24 the Quick Look window

    private func modelWithMedia(count: Int) -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: (0..<count).map { index in
                .init(
                    contactID: Self.momID,
                    text: "",
                    secondsAgo: TimeInterval(count - index) * 60,
                    imageFilename: "photo-\(index).jpg"
                )
            }
        )
        return model
    }

    @Test func quickLookTakesTenEarlierAndNineLaterItems() async throws {
        let model = modelWithMedia(count: 25)
        let messages = model.messages(for: Self.momID)
        #expect(messages.count == 25)

        let window = try await model.quickLookItems(around: messages[15].id, contactID: Self.momID)

        // 10 earlier + the clicked one + 9 later.
        #expect(window.urls.count == 20)
        #expect(window.selected == window.urls[10])
        #expect(window.urls[10].lastPathComponent == "photo-15.jpg")
        #expect(window.urls[0].lastPathComponent == "photo-5.jpg")
        #expect(window.urls[19].lastPathComponent == "photo-24.jpg")
        try? FileManager.default.removeItem(at: window.selected.deletingLastPathComponent())
    }

    @Test func quickLookClampsTheWindowAtTheStartOfTheChat() async throws {
        let model = modelWithMedia(count: 25)
        let messages = model.messages(for: Self.momID)

        let window = try await model.quickLookItems(around: messages[0].id, contactID: Self.momID)

        #expect(window.urls.count == 10)
        #expect(window.selected == window.urls[0])
        try? FileManager.default.removeItem(at: window.selected.deletingLastPathComponent())
    }

    @Test func quickLookRefusesAMessageThatIsNotInTheChat() async {
        let model = modelWithMedia(count: 3)

        await #expect(throws: (any Error).self) {
            _ = try await model.quickLookItems(around: UUID(), contactID: Self.momID)
        }
    }

    @Test func mediaMessagesListsTheChatsPhotosInCausalOrder() {
        let model = modelWithMedia(count: 4)

        let names = model.mediaMessages(for: Self.momID).compactMap(\.image?.filename)

        #expect(names == ["photo-0.jpg", "photo-1.jpg", "photo-2.jpg", "photo-3.jpg"])
    }

    // MARK: - G-25 one player at a time

    /// CoreAudio may hold the main thread for minutes on a busy machine: no test opens a device.
    @Test func theTestHostOpensNoAudioDevice() throws {
        #expect(TaoAudioPlayers.isSilent)
        let player = try TaoAudioPlayers.make(data: Self.silentWAV(seconds: 0.4))
        #expect(player is TaoSilentAudioPlayer && abs(player.duration - 0.4) < 0.05)
        #expect(throws: (any Error).self) { try TaoAudioPlayers.make(data: Data("not a sound".utf8)) }
        #expect(player.play() && player.isPlaying)
        player.pause()
        #expect(!player.isPlaying)
    }

    @Test func startingOneVoiceNoteStopsTheOneBefore() {
        let playback = TaoAudioPlaybackController()
        let audio = Self.silentWAV(seconds: 600)
        let first = UUID()
        let second = UUID()

        playback.toggle(messageID: first, contactID: Self.momID, data: audio)
        #expect(playback.source == .bubble(first))
        #expect(playback.isPlaying)

        playback.toggle(messageID: second, contactID: Self.momID, data: audio)
        #expect(playback.source == .bubble(second))
        #expect(playback.isPlaying(messageID: second))
        #expect(playback.isPlaying(messageID: first) == false)

        playback.stop()
        #expect(playback.source == nil)
        #expect(playback.isPlaying == false)
    }

    /// §4.12 "Stop": an arrival that auto-plays is visible in its own bubble and has three ways to be
    /// silenced — the bubble's pause button, `stopAutoPlay()` (the bar and Esc) — while a row
    /// scrolling out of view still cannot cut it off.
    @Test func incomingAutoPlayShowsInItsBubbleAndCanBeStopped() {
        let playback = TaoAudioPlaybackController()
        let audio = Self.silentWAV(seconds: 600)
        let note = UUID()

        playback.playAutomatically(data: audio, contactID: Self.momID, messageID: note)
        #expect(playback.isAutoPlaying)
        #expect(playback.source == .autoPlay)
        #expect(playback.isPlaying(messageID: note))
        #expect(playback.elapsed(for: note) != nil)

        // The bubble scrolling away is not a stop for an arrival (M-AUD-05).
        playback.stopIfPlaying(messageID: note)
        #expect(playback.isAutoPlaying)

        // Its bubble's button pauses the sound instead of starting it over, and keeps ownership.
        playback.toggle(messageID: note, contactID: Self.momID, data: audio)
        #expect(playback.isPlaying == false)
        #expect(playback.isAutoPlaying == false)
        #expect(playback.source == .autoPlay)
        #expect(playback.currentMessageID == note)

        playback.toggle(messageID: note, contactID: Self.momID, data: audio)
        #expect(playback.isAutoPlaying)

        playback.stopAutoPlay()
        #expect(playback.source == nil)
        #expect(playback.isPlaying == false)

        // Stop leaves a note a bubble started alone: that one has its own pause button.
        playback.toggle(messageID: note, contactID: Self.momID, data: audio)
        playback.stopAutoPlay()
        #expect(playback.isPlaying(messageID: note))
        playback.stop()
    }

    @Test func togglingTheSameVoiceNoteAgainPausesIt() {
        let playback = TaoAudioPlaybackController()
        let audio = Self.silentWAV(seconds: 600)
        let messageID = UUID()

        playback.toggle(messageID: messageID, contactID: Self.momID, data: audio)
        playback.toggle(messageID: messageID, contactID: Self.momID, data: audio)

        // Paused, not stopped: the row still owns the player and keeps its position.
        #expect(playback.isPlaying == false)
        #expect(playback.source == .bubble(messageID))
        playback.stop()
    }

    @Test func aRowOnlyStopsItsOwnPlayback() {
        let playback = TaoAudioPlaybackController()
        let audio = Self.silentWAV(seconds: 600)
        let mine = UUID()

        playback.toggle(messageID: mine, contactID: Self.momID, data: audio)
        playback.stopIfPlaying(messageID: UUID())
        #expect(playback.isPlaying, "another row's onDisappear must not stop this one")

        playback.stopIfPlaying(messageID: mine)
        #expect(playback.source == nil)
    }

    @Test func incomingAutoPlayIsNeverStoppedByARowLeavingTheScreen() {
        let playback = TaoAudioPlaybackController()

        playback.playAutomatically(data: Self.silentWAV(seconds: 600), contactID: Self.momID)
        #expect(playback.source == .autoPlay)

        playback.stopIfPlaying(messageID: UUID())
        #expect(playback.isPlaying, "M-AUD-05: auto-play has no row and no stop control")

        // A manual play does stop it, which is the whole point of one player (§4.12).
        playback.toggle(messageID: UUID(), contactID: Self.momID, data: Self.silentWAV(seconds: 600))
        #expect(playback.source != .autoPlay)
        playback.stop()
    }

    @Test func theVoiceDurationIsMeasuredWhereTheAttachmentIsMade() throws {
        let playable = TaoAudioAttachment(
            filename: "voice-note.wav",
            mimeType: "audio/wav",
            data: Self.silentWAV(seconds: 7)
        )
        let duration = try #require(playable.duration)
        #expect(abs(duration - 7) < 0.2)
        #expect(playable.durationDescription == "0:07")

        // Bytes no player can open have no duration, and the row falls back to the placeholder.
        let unplayable = TaoAudioAttachment(filename: "voice-note.wav", mimeType: "audio/wav", data: Data([0x02]))
        #expect(unplayable.duration == nil)
        #expect(unplayable.durationDescription == nil)
    }

    @Test func theChatRowPreviewCarriesTheVoiceLength() throws {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Masha", Self.momID)],
            messages: [
                .init(
                    contactID: Self.momID,
                    text: "",
                    audioFilename: "voice-note.wav",
                    audioData: Self.silentWAV(seconds: 7)
                ),
            ]
        )
        let message = try #require(model.messages(for: Self.momID).last)

        #expect(message.rosterPreviewText == "Voice message 0:07")
        #expect(message.previewText == "Voice message")
    }

    @Test func aVoiceNoteWithNoMeasurableLengthKeepsThePlainPreview() throws {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Masha", Self.momID)],
            messages: [.init(contactID: Self.momID, text: "", audioFilename: "voice-note.wav")]
        )
        let message = try #require(model.messages(for: Self.momID).last)

        #expect(message.rosterPreviewText == "Voice message")
    }

    // MARK: - §4.9 the file chip's subtitle

    @Test func theFileChipNamesTheKindAndTheSize() {
        let pdf = TaoFileAttachment(
            filename: "Tickets.pdf",
            mimeType: "application/pdf",
            documentType: "com.adobe.pdf",
            data: Data(count: 1_200_000)
        )
        #expect(pdf.typeDescription == "PDF")
        #expect(pdf.chipSubtitle == "PDF · \(pdf.sizeDescription)")
        #expect(pdf.isVideo == false)
        #expect(pdf.systemImageName == "doc")

        let movie = TaoFileAttachment(
            kind: "video",
            filename: "Beach.mov",
            mimeType: "video/quicktime",
            documentType: "com.apple.quicktime-movie",
            data: Data(count: 14_000_000)
        )
        #expect(movie.typeDescription == "MOV")
        #expect(movie.isVideo)
        #expect(movie.systemImageName == "film")
    }

    // MARK: - §4.9 the two media memos are keyed by content, not by `Data.hashValue`

    /// M4 fix round 1. `Data`'s `Hashable` conformance is not a content digest: Foundation combines
    /// the count with a **bounded** prefix of the bytes, so two voice notes of the same length whose
    /// leading bytes match — one WAV header, one format, leading silence — really do share a hash.
    /// Keyed on that hash alone, the second note drew the first one's 30 bars, which is exactly the
    /// deterministic-per-file property §4.9 asks for.
    @Test func theWaveformMemoTellsTwoNotesOfTheSameLengthApart() {
        TaoWaveformCache.removeAllForTesting()
        // Identical length, identical first 80 bytes, one differing byte deep inside the payload.
        var first = Data(repeating: 0x55, count: 4096)
        var second = first
        first[2048] = 0x11
        second[2048] = 0x22
        // The collision this memo has to survive. If Foundation ever hashes the whole buffer this
        // line stops holding — that makes the memo cheaper, not wrong: delete the line, not the test.
        #expect(first.hashValue == second.hashValue)

        let expectedFirst = TaoWaveform.bars(seed: first, count: TaoMediaMetrics.waveformBarCount)
        let expectedSecond = TaoWaveform.bars(seed: second, count: TaoMediaMetrics.waveformBarCount)
        #expect(expectedFirst != expectedSecond)

        #expect(TaoWaveformCache.bars(for: first) == expectedFirst)
        #expect(TaoWaveformCache.bars(for: second) == expectedSecond)
        // Both orders, so neither a miss nor a hit can hand over the other entry.
        #expect(TaoWaveformCache.bars(for: first) == expectedFirst)
    }

    /// The bars are a pure function of the first `hashedPrefix` bytes, so two clips that share that
    /// prefix share one entry — the memo is allowed to be that coarse, and no coarser.
    @Test func theWaveformMemoSharesOneEntryPerHashedPrefix() {
        TaoWaveformCache.removeAllForTesting()
        let head = Data(repeating: 0x37, count: TaoWaveform.hashedPrefix)
        let first = head + Data(repeating: 0x01, count: 64)
        let second = head + Data(repeating: 0x02, count: 64)

        #expect(TaoWaveformCache.bars(for: first) == TaoWaveformCache.bars(for: second))
        #expect(TaoWaveformCache.bars(for: first) == TaoWaveform.bars(seed: head, count: TaoMediaMetrics.waveformBarCount))
    }

    /// The duration memo was rewritten the same way. A collision that changes the **answer** cannot
    /// be built out of real audio — two payloads with the same length and the same header carry the
    /// same duration — so what this asserts is the contract: measured once, the same value back, and
    /// unplayable bytes still answer nil instead of inheriting a neighbour's length.
    @Test func theDurationMemoReturnsEachPayloadsOwnMeasurement() {
        TaoAudioDuration.removeAllForTesting()
        let seven = Self.silentWAV(seconds: 7)
        let four = Self.silentWAV(seconds: 4)

        #expect((TaoAudioDuration.cached(seven) ?? 0) == (TaoAudioDuration.measure(seven) ?? -1))
        #expect((TaoAudioDuration.cached(four) ?? 0) == (TaoAudioDuration.measure(four) ?? -1))
        // The memo hit path returns the same answer it stored.
        #expect(TaoAudioDuration.cached(seven) == TaoAudioDuration.cached(seven))
        #expect(TaoAudioDuration.cached(seven) != TaoAudioDuration.cached(four))
        #expect(TaoAudioDuration.cached(Data(repeating: 0x00, count: 4096)) == nil)
        #expect(TaoAudioDuration.cached(Data()) == nil)
    }

    // MARK: - M6: G-09 badges and app activity, G-14 profile, G-28 notification routing

    /// The Dock badge is the total, and it is nothing at all at zero (§7.2 G-09).
    @Test func theDockBadgeIsTheUnreadTotalAndDisappearsAtZero() {
        let model = makeModel()
        #expect(model.totalUnreadCount == 2)
        #expect(TaoClientModel.dockBadgeLabel(for: model.totalUnreadCount) == "2")
        #expect(TaoClientModel.dockBadgeLabel(for: 0) == nil)
        #expect(TaoClientModel.dockBadgeLabel(for: 128) == 128.formatted())

        model.markChatRead(Self.momID)
        #expect(model.totalUnreadCount == 0)
        #expect(TaoClientModel.dockBadgeLabel(for: model.totalUnreadCount) == nil)
        // The badge follows the counts without any call site remembering it.
        #expect(model.debugPublishedBadgeCount == 0)
    }

    /// M-LIST-08 **Changed** (G-09): the chat on screen keeps suppressing its unread count while the
    /// app is in front, and stops the moment the app is in the background — nobody is reading it
    /// there, and the Dock badge has to say so.
    @Test func theOpenChatAccruesUnreadOnlyWhileTheAppIsInTheBackground() {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.markChatRead(Self.momID)
        #expect(model.unreadCount(for: Self.momID) == 0)

        model.debugReceiveMessage(contactID: Self.momID, text: "Still here?")
        #expect(model.unreadCount(for: Self.momID) == 0, "the chat on screen is being read")

        model.applicationDidResignActive()
        model.debugReceiveMessage(contactID: Self.momID, text: "See you at 7")
        #expect(model.unreadCount(for: Self.momID) == 1)
        #expect(model.totalUnreadCount == 1)

        // Coming back marks it read again and turns the anchor into the band (G-07).
        model.applicationDidBecomeActive()
        #expect(model.unreadCount(for: Self.momID) == 0)
        #expect(model.unreadSeparatorMessageID(for: Self.momID) != nil)
    }

    /// G-14 / UX-63: one commit, one broadcast — and a commit that changes nothing does neither.
    @Test func commitProfileTrimsTheNameAndBroadcastsOnce() async {
        let model = makeModel()
        model.commitProfile(name: "   Anna   ")
        #expect(model.displayName == "Anna")

        // A hermetic broadcast answers "Profile saved." straight away; the second commit is a no-op.
        try? await Task.sleep(nanoseconds: 120_000_000)
        model.commitProfile(name: "Anna")
        try? await Task.sleep(nanoseconds: 120_000_000)

        let saved = model.activity.entries.filter { $0.text == "Profile saved." }
        #expect(saved.count == 1, "\(model.activity.entries.map(\.text))")
    }

    /// N-02's truth table: the only silent case is "this chat, in front, in a key main window".
    @Test func onlyTheChatInFrontSuppressesItsBanner() {
        let model = makeModel()
        model.selectedContactID = Self.momID

        #expect(model.presentationOptions(forSender: Self.momID) == [])
        #expect(model.presentationOptions(forSender: Self.dadID) == [.banner, .list, .sound])

        model.setMainWindowKey(false)
        #expect(model.presentationOptions(forSender: Self.momID) == [.banner, .list, .sound])

        model.setMainWindowKey(true)
        model.applicationDidResignActive()
        #expect(model.presentationOptions(forSender: Self.momID) == [.banner, .list, .sound])

        model.applicationDidBecomeActive()
        #expect(model.presentationOptions(forSender: Self.momID) == [])

        // With no chat selected nothing is in front (G-29).
        model.selectedContactID = nil
        #expect(model.presentationOptions(forSender: Self.momID) == [.banner, .list, .sound])
    }

    /// N-03: reading a chat asks for that chat's delivered banners to be withdrawn, by thread id.
    @Test func readingAChatWithdrawsItsDeliveredNotifications() {
        let model = makeModel()
        var withdrawn: [String] = []
        model.deliveredNotificationRemover = { withdrawn.append($0) }

        model.markChatRead(Self.momID)
        #expect(withdrawn == [Self.momID])

        // Reading a chat that was already read still withdraws: a banner can arrive while the chat
        // is open, after the count has gone to zero.
        model.markChatRead(Self.momID)
        #expect(withdrawn.count == 2)
    }

    /// G-28: the payload's `message_id` is a transport id, and it resolves for a root and for a
    /// thread reply alike — `messagesByContact` holds both.
    @Test func aNotificationsMessageIDResolvesForRootsAndReplies() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [
                .init(contactID: Self.momID, text: "Root", clientMessageID: "root-1", transportMessageID: "tx-root"),
                .init(
                    contactID: Self.momID,
                    text: "Reply",
                    clientMessageID: "reply-1",
                    transportMessageID: "tx-reply",
                    threadRootMessageID: "root-1"
                ),
            ]
        )

        #expect(model.debugMessage(transportID: "tx-root", contactID: Self.momID)?.text == "Root")
        #expect(model.debugMessage(transportID: "tx-reply", contactID: Self.momID)?.text == "Reply")
        // A local copy of a message this device sent is found by its client id too.
        #expect(model.debugMessage(transportID: "root-1", contactID: Self.momID)?.text == "Root")
        #expect(model.debugMessage(transportID: "nothing", contactID: Self.momID) == nil)
    }

    /// N-01: a tap selects that chat and scrolls to the message the payload names.
    @Test func aNotificationTapOpensTheChatAndTargetsItsMessage() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID), .init("Dad", Self.dadID)],
            messages: [
                .init(contactID: Self.momID, text: "Are you coming at 7?", transportMessageID: "tx-7"),
            ],
            unread: [Self.momID: 1]
        )
        model.selectedContactID = Self.dadID

        model.openChat(accountID: Self.momID, messageTransportID: "tx-7")
        #expect(model.selectedContactID == Self.momID)
        #expect(model.scrollTargetMessageID == model.messages(for: Self.momID).first?.id)
        // The tap is a read: `commitRosterSelection` marks the chat read, which is also the badge.
        #expect(model.unreadCount(for: Self.momID) == 0)
    }

    /// …and a tap with no `message_id` just opens the chat.
    @Test func aNotificationTapWithoutAMessageIDOnlyOpensTheChat() {
        let model = makeModel()
        model.selectedContactID = nil

        model.openChat(accountID: Self.dadID, messageTransportID: nil)
        #expect(model.selectedContactID == Self.dadID)
        #expect(model.scrollTargetMessageID == nil)
    }

    /// §3.8: a banner from a sender the roster has not discovered yet is kept for ten seconds and
    /// replayed the moment the contact appears; until then the user is told why nothing opened.
    @Test func aNotificationFromAnUnknownSenderWaitsForItsContact() {
        let model = makeModel()
        let strangerID = "STR4ngerAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        model.selectedContactID = Self.momID

        model.openChat(accountID: strangerID, messageTransportID: nil)
        #expect(model.selectedContactID == Self.momID, "nothing opens for a sender we cannot name")
        #expect(model.feedback?.message == "Message from a new contact is still syncing.")
        #expect(model.feedback?.kind == .info)

        // M-CONT-06 discovers the contact one poll later, through the production upsert path.
        model.debugDiscoverContact(displayName: "Stranger", accountID: strangerID)
        #expect(model.selectedContactID == strangerID)
    }

    /// The pending route is not a permanent redirect: a contact that turns up much later is not
    /// allowed to yank the selection out from under the user.
    @Test func anExpiredPendingNotificationRouteIsDropped() {
        let model = makeModel()
        let strangerID = "STR4ngerBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        model.selectedContactID = Self.momID
        model.openChat(accountID: strangerID, messageTransportID: nil)
        model.debugExpirePendingNotificationRoute()

        model.debugDiscoverContact(displayName: "Stranger", accountID: strangerID)
        #expect(model.selectedContactID == Self.momID)
    }

    /// Settings' four tabs, and the iOS destinations of Appendix A that name a room rather than a
    /// tab, all resolve to the tab that holds them on the Mac (§4.16.3).
    @Test func everySettingsRouteResolvesToOneOfTheFourTabs() {
        #expect(TaoDemoDirector.settingsTab(for: nil) == .general)
        #expect(TaoDemoDirector.settingsTab(for: "audio") == .audio)
        #expect(TaoDemoDirector.settingsTab(for: "Account") == .account)
        #expect(TaoDemoDirector.settingsTab(for: "advanced") == .advanced)
        // iOS names the rooms; on the Mac Connection & Activity, Storage and Server Info are all
        // sections of Advanced.
        #expect(TaoDemoDirector.settingsTab(for: "connection") == .advanced)
        #expect(TaoDemoDirector.settingsTab(for: "storage") == .advanced)
        #expect(TaoDemoDirector.settingsTab(for: "server") == .advanced)
        #expect(TaoDemoDirector.settingsTab(for: "profile") == .general)
        #expect(TaoDemoDirector.settingsTab(for: "nonsense") == .general)
    }

    // MARK: - G-21 forwarding

    /// The copy is an ordinary outgoing message in the **target** chat, and it names the author of
    /// the original rather than the forwarder.
    @Test func forwardingCopiesTheMessageIntoTheTargetChatAndNamesItsAuthor() throws {
        let model = makeModel()
        let original = try #require(model.messages(for: Self.momID).last)

        model.forwardMessage(original, to: Self.dadID)

        let copy = try #require(model.messages(for: Self.dadID).last)
        #expect(copy.text == original.text)
        #expect(copy.isOutgoing)
        #expect(copy.id != original.id, "the copy is a new message, not a move")
        #expect(copy.forwardedFrom?.accountID == Self.momID)
        #expect(copy.forwardedFrom?.displayName == "Mom")
        // The original stays where it was, unchanged.
        #expect(model.messages(for: Self.momID).last?.id == original.id)
        #expect(model.messages(for: Self.momID).last?.forwardedFrom == nil)
    }

    /// A copy of a copy keeps the **first** author: forwarding a chain must not rename it after the
    /// last forwarder.
    @Test func forwardingACopyKeepsTheFirstAuthor() throws {
        let model = makeModel()
        let original = try #require(model.messages(for: Self.momID).last)
        model.forwardMessage(original, to: Self.dadID)

        let copy = try #require(model.messages(for: Self.dadID).last)
        model.forwardMessage(copy, to: Self.peteID)

        let second = try #require(model.messages(for: Self.peteID).last)
        #expect(second.forwardedFrom?.accountID == Self.momID)
        #expect(second.forwardedFrom?.displayName == "Mom")
    }

    /// Forwarding one's own message names the account that wrote it, so the receiver sees where the
    /// text came from rather than nothing at all.
    @Test func forwardingMyOwnMessageNamesMyAccount() throws {
        let model = makeModel()
        let ownAccountID = model.debugInstallOwnAccount()
        model.displayName = "Grisha"
        let mine = try #require(model.messages(for: Self.dadID).last { $0.isOutgoing })

        model.forwardMessage(mine, to: Self.momID)

        let copy = try #require(model.messages(for: Self.momID).last)
        #expect(copy.forwardedFrom?.accountID == ownAccountID)
        #expect(copy.forwardedFrom?.displayName == "Grisha")
    }

    /// The menu item is hidden where there is nothing to copy yet (§4.14.2 item 2a).
    @Test func streamingAndEmptyMessagesCannotBeForwarded() throws {
        let model = makeModel()
        let real = try #require(model.messages(for: Self.momID).last)
        #expect(model.canForward(real))

        var streaming = real
        streaming.isStreaming = true
        #expect(!model.canForward(streaming))

        var empty = real
        empty.text = ""
        #expect(!model.canForward(empty), "no text and no attachment is nothing to forward")

        var voice = empty
        voice.audio = TaoAudioAttachment(filename: "voice.m4a", mimeType: "audio/mp4", data: Data([0x1]))
        #expect(model.canForward(voice), "a voice note with no caption is still worth forwarding")
    }

    /// §4.8.11: the reader's own name for the account wins over the label the forwarder sent, and an
    /// account this device does not know keeps that label.
    @Test func theForwardedNameIsThisDevicesOwnNameForTheAccount() {
        let model = makeModel()
        let strangerID = "StrangerAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

        #expect(model.forwardedName(for: TaoForwardOrigin(accountID: Self.momID, displayName: "Mama")) == "Mom")
        #expect(
            model.forwardedName(for: TaoForwardOrigin(accountID: strangerID, displayName: "Sam")) == "Sam",
            "an unknown account keeps the name the forwarder sent"
        )

        let ownAccountID = model.debugInstallOwnAccount()
        #expect(model.forwardedName(for: TaoForwardOrigin(accountID: ownAccountID, displayName: "Me")) == "you")
    }
}
