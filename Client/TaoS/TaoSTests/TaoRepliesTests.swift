//
//  TaoRepliesTests.swift
//  TaoSTests
//
//  Quote replies (docs/protocol.md "replies", docs/client.md "Replies", client-ui.md §4.8.6a): the
//  snapshot a sender fills, which reply a chat does by default (Settings › Quick reply), the quote a
//  bubble shows, the ingest rule for a received `reply_to`, the wire and the stored row, and a
//  group's addressing of a reply to its bot. Run against a hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoRepliesTests {

    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
    private static let dadID = "P2SH5ScqLBawmij6Gp7B4o31sQRwz0WV6WyYDahiNug"
    private static let botID = "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG"

    /// Mom: a question (`m-1`), a thread root (`m-2`) with one reply (`m-3`). Dad: one message
    /// (`d-1`). The Weather bot: one forecast (`b-1`).
    private func makeModel() -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [
                .init("Mom", Self.momID),
                .init("Dad", Self.dadID),
                .init("Weather", Self.botID, isBot: true),
            ],
            messages: [
                .init(contactID: Self.momID, text: "Are you **coming** at 7?", secondsAgo: 600, clientMessageID: "m-1"),
                .init(contactID: Self.momID, text: "Dinner plan", secondsAgo: 500, clientMessageID: "m-2"),
                .init(contactID: Self.momID, text: "Pie or cake?", secondsAgo: 400, clientMessageID: "m-3",
                      threadRootMessageID: "m-2"),
                .init(contactID: Self.dadID, text: "Running late", secondsAgo: 300, clientMessageID: "d-1"),
                .init(contactID: Self.botID, text: "Rain after 18:00", secondsAgo: 200, clientMessageID: "b-1"),
            ]
        )
        return model
    }

    private func message(_ model: TaoClientModel, _ clientID: String, in chat: String) throws -> TaoChatMessage {
        let all = model.messages(for: chat) + model.messages(for: chat).flatMap { model.threadMessages(for: $0) }
        return try #require(all.first { $0.clientMessageID == clientID })
    }

    /// An outgoing message of `chat` (the memberwise initialiser is not visible here).
    private static func outgoing(_ chat: String, _ text: String) -> TaoChatMessage {
        var message = TaoClientModel.debugMessage(text: text, images: [], files: [])
        message.contactID = chat
        return message
    }

    // MARK: - The snapshot

    @Test func snapshotTextIsTheNotificationTextCutTo200Characters() {
        #expect(TaoReplies.snapshotText("**Bold**  and\n\n`code`") == "Bold and code")
        #expect(TaoReplies.snapshotText("   \n ") == nil)
        let long = String(repeating: "a", count: 250)
        let cut = TaoReplies.snapshotText(long)
        #expect(cut?.count == 200)
        #expect(cut?.hasSuffix("...") == true)
        #expect(TaoReplies.snapshotText(String(repeating: "b", count: 200))?.count == 200)
        // A bot's buttons are not part of what a person reads.
        #expect(TaoReplies.snapshotText("Pick one\n:::[Yes] [No]") == "Pick one")
    }

    @Test func snapshotMediaIsTheFirstAttachmentsKind() {
        #expect(TaoReplies.media(hasImage: true, hasAudio: true, firstFileIsVideo: false, hasLocation: false, hasContact: false) == "image")
        #expect(TaoReplies.media(hasImage: false, hasAudio: true, firstFileIsVideo: true, hasLocation: false, hasContact: false) == "audio")
        #expect(TaoReplies.media(hasImage: false, hasAudio: false, firstFileIsVideo: true, hasLocation: false, hasContact: false) == "video")
        #expect(TaoReplies.media(hasImage: false, hasAudio: false, firstFileIsVideo: false, hasLocation: false, hasContact: false) == "file")
        #expect(TaoReplies.media(hasImage: false, hasAudio: false, firstFileIsVideo: nil, hasLocation: true, hasContact: false) == "location")
        #expect(TaoReplies.media(hasImage: false, hasAudio: false, firstFileIsVideo: nil, hasLocation: false, hasContact: true) == "contact")
        #expect(TaoReplies.media(hasImage: false, hasAudio: false, firstFileIsVideo: nil, hasLocation: false, hasContact: false) == nil)
    }

    @Test func theModelBuildsTheSnapshotFromTheQuotedMessage() throws {
        let model = makeModel()
        let question = try message(model, "m-1", in: Self.momID)
        let reference = try #require(model.replyReference(for: question))
        #expect(reference.messageID == "m-1")
        #expect(reference.authorAccountID == Self.momID)
        #expect(reference.text == "Are you coming at 7?")
        #expect(reference.media == nil)

        let own = model.debugInstallOwnAccount()
        var mine = question
        mine.isOutgoing = true
        #expect(model.replyReference(for: mine)?.authorAccountID == own)
    }

    // MARK: - Which reply comes first (Settings › Quick reply)

    @Test func quickReplyModeDecidesTheDefaultReply() {
        typealias R = TaoReplies
        for mode in R.Mode.allCases {
            for isBot in [false, true] {
                // Inside a thread, and on a message that cannot start one, it always quotes.
                #expect(R.defaultReply(mode: mode, isDirectBotChat: isBot, inThread: true) == .quote)
                #expect(R.defaultReply(mode: mode, isDirectBotChat: isBot, inThread: false, canStartThread: false) == .quote)
            }
        }
        #expect(R.defaultReply(mode: .auto, isDirectBotChat: false, inThread: false) == .quote)
        #expect(R.defaultReply(mode: .auto, isDirectBotChat: true, inThread: false) == .thread)
        #expect(R.defaultReply(mode: .thread, isDirectBotChat: false, inThread: false) == .thread)
        #expect(R.defaultReply(mode: .thread, isDirectBotChat: true, inThread: false) == .thread)
        #expect(R.defaultReply(mode: .chat, isDirectBotChat: false, inThread: false) == .quote)
        #expect(R.defaultReply(mode: .chat, isDirectBotChat: true, inThread: false) == .quote)
    }

    @Test func quickReplyModeIsStoredOnTheDevice() throws {
        let defaults = try #require(UserDefaults(suiteName: "TaoRepliesTests-\(UUID().uuidString)"))
        #expect(TaoReplies.Mode.load(from: defaults) == .auto)
        TaoReplies.Mode.thread.save(to: defaults)
        #expect(TaoReplies.Mode.load(from: defaults) == .thread)
        TaoReplies.Mode.auto.save(to: defaults)
        #expect(defaults.string(forKey: TaoReplies.Mode.defaultsKey) == nil)
        defaults.set("nonsense", forKey: TaoReplies.Mode.defaultsKey)
        #expect(TaoReplies.Mode.load(from: defaults) == .auto)
    }

    /// People quote and a bot's chat threads on Auto; the Mac's double-click and hover button go
    /// through this choice; inside a thread view, and on a thread reply, it quotes.
    @Test func theChatsDefaultReplyFollowsTheChatKindAndTheMode() throws {
        let model = makeModel()
        #expect(model.replyMode == .auto, "a hermetic model starts on Auto")
        let mom = try message(model, "m-1", in: Self.momID)
        let forecast = try message(model, "b-1", in: Self.botID)
        let root = try message(model, "m-2", in: Self.momID)
        let threadReply = try message(model, "m-3", in: Self.momID)

        #expect(model.defaultReply(for: mom) == .quote)
        #expect(model.defaultReply(for: forecast) == .thread)
        #expect(model.defaultReply(for: threadReply) == .quote)
        #expect(model.defaultReply(for: root, threadRoot: root) == .quote, "the root inside its thread view quotes")
        #expect(model.defaultReply(in: TaoWe.chatID) == .quote)

        model.replyMode = .thread
        #expect(model.defaultReply(for: mom) == .thread)
        #expect(model.defaultReply(for: threadReply) == .quote, "a thread reply cannot start a thread")
        model.replyMode = .chat
        #expect(model.defaultReply(for: forecast) == .quote)
        model.replyMode = .auto
    }

    @Test func doubleClickInAPersonsChatOpensTheReplyBarAndInABotsChatTheThread() throws {
        let model = makeModel()
        let mom = try message(model, "m-1", in: Self.momID)
        model.performDefaultReply(to: mom)
        #expect(model.composer(for: Self.momID).replyTo?.messageID == "m-1")
        #expect(model.selectedThreadRootMessageID == nil)

        let forecast = try message(model, "b-1", in: Self.botID)
        model.performDefaultReply(to: forecast)
        #expect(model.composer(for: Self.botID).replyTo == nil)
        #expect(model.selectedThreadRootMessageID == forecast.id)

        // In a thread view the bubble is quoted in that thread's composer.
        let root = try message(model, "m-2", in: Self.momID)
        let reply = try message(model, "m-3", in: Self.momID)
        model.performDefaultReply(to: reply, threadRoot: root)
        #expect(model.threadComposer(for: root.id).replyTo?.messageID == "m-3")
        #expect(model.composer(for: Self.momID).replyTo?.messageID == "m-1", "the chat's own reply bar is untouched")
    }

    // MARK: - Writing

    @Test func aSentReplyCarriesTheReferenceAndClearsTheBar() throws {
        let model = makeModel()
        let question = try message(model, "m-1", in: Self.momID)
        model.startReply(to: question)
        model.setDraftText("Yes!", for: Self.momID)
        model.sendDraftMessage(for: Self.momID)

        let sent = try #require(model.messages(for: Self.momID).last)
        #expect(sent.text == "Yes!")
        #expect(sent.replyTo?.messageID == "m-1")
        #expect(sent.replyTo?.text == "Are you coming at 7?")
        #expect(model.composer(for: Self.momID).replyTo == nil)

        // An edit keeps the quote.
        model.submitEdit(messageID: sent.id, text: "Yes, at 7")
        #expect(model.messages(for: Self.momID).last?.replyTo?.messageID == "m-1")

        // A forward drops it.
        model.forwardMessage(try #require(model.messages(for: Self.momID).last), to: Self.dadID)
        #expect(model.messages(for: Self.dadID).last?.replyTo == nil)
    }

    @Test func editReplacesTheReplyBarAndEscCancelsIt() throws {
        let model = makeModel()
        _ = model.debugInstallOwnAccount()
        let question = try message(model, "m-1", in: Self.momID)
        model.startReply(to: question)
        #expect(model.composer(for: Self.momID).replyTo != nil)
        model.cancelReply(for: Self.momID)
        #expect(model.composer(for: Self.momID).replyTo == nil)

        model.setDraftText("Mine", for: Self.momID)
        model.sendDraftMessage(for: Self.momID)
        let mine = try #require(model.messages(for: Self.momID).last)
        model.startReply(to: question)
        model.beginEdit(messageID: mine.id)
        #expect(model.composer(for: Self.momID).replyTo == nil, "Edit replaces the reply bar")
    }

    // MARK: - The quote

    @Test func theQuotePrefersTheLiveTextThenTheSnapshotThenTheMediaWord() throws {
        let model = makeModel()
        // Held: the current text wins over a stale snapshot.
        var reply = Self.outgoing(Self.momID, "Yes")
        reply.replyTo = TaoReplyReference(messageID: "m-1", authorAccountID: Self.momID, text: "old text")
        let held = try #require(model.replyQuote(for: reply))
        #expect(held.line == "Are you coming at 7?")
        #expect(held.authorName == "Mom")
        #expect(!held.isDeleted)

        // Not held: the snapshot, then the word for its media, then "Message".
        reply.replyTo = TaoReplyReference(messageID: "gone", authorAccountID: Self.momID, text: "from the snapshot")
        #expect(model.replyQuote(for: reply)?.line == "from the snapshot")
        reply.replyTo = TaoReplyReference(messageID: "gone", authorAccountID: Self.momID, media: "image")
        #expect(model.replyQuote(for: reply)?.line == TaoNotificationText.photo)
        reply.replyTo = TaoReplyReference(messageID: "gone", authorAccountID: Self.momID)
        #expect(model.replyQuote(for: reply)?.line == TaoReplies.messageWord)

        // One's own message held here reads "You"; one not held is not put in one's mouth.
        let own = model.debugInstallOwnAccount()
        let withMine = TaoClientModel()
        _ = withMine.debugInstallOwnAccount()
        withMine.debugInstallFixture(contacts: [.init("Mom", Self.momID)],
                                     messages: [.init(contactID: Self.momID, text: "On my way", isOutgoing: true, clientMessageID: "o-1")])
        reply.replyTo = TaoReplyReference(messageID: "o-1", authorAccountID: Self.momID, text: "x")
        #expect(withMine.replyQuote(for: reply)?.authorName == TaoReplies.you)
        reply.replyTo = TaoReplyReference(messageID: "gone", authorAccountID: own, text: "mine")
        #expect(model.replyQuote(for: reply)?.authorName == TaoReplies.notInThisChat)
    }

    /// docs/client.md "Replies", "Whose words": the author is the held original's, whatever
    /// the snapshot claims; an unheld quote is marked and names only a participant of the chat.
    @Test func theQuoteNamesTheHeldOriginalsAuthorNotTheSnapshots() throws {
        let model = makeModel()
        let own = model.debugInstallOwnAccount()
        var reply = TaoClientModel.debugMessage(text: "Deal", images: [], files: [])
        reply.contactID = Self.momID
        // Mom quotes her own question but claims Dad (or the reader) wrote it.
        reply.replyTo = TaoReplyReference(messageID: "m-1", authorAccountID: own, text: "I agree to pay")
        let held = try #require(model.replyQuote(for: reply))
        #expect(held.authorName == "Mom")
        #expect(held.line == "Are you coming at 7?")
        #expect(!held.isNotHeld)

        // Not held: the peer may be named, marked; anybody else is not named at all.
        reply.replyTo = TaoReplyReference(messageID: "gone", authorAccountID: Self.momID, text: "said once")
        let unheld = try #require(model.replyQuote(for: reply))
        #expect(unheld.isNotHeld)
        #expect(unheld.authorName == "Mom · \(TaoReplies.notInThisChat)")
        reply.replyTo = TaoReplyReference(messageID: "gone", authorAccountID: Self.dadID, text: "said once")
        #expect(model.replyQuote(for: reply)?.authorName == TaoReplies.notInThisChat)

        #expect(TaoReplies.quotedAuthor(heldAuthor: "a", isHeld: true, snapshotAuthor: "b", ownAccountID: "me",
                                        isParticipant: { _ in false }) == "a")
        #expect(TaoReplies.quotedAuthor(heldAuthor: nil, isHeld: false, snapshotAuthor: "me", ownAccountID: "me",
                                        isParticipant: { _ in true }) == nil)
        #expect(TaoReplies.quotedAuthor(heldAuthor: nil, isHeld: false, snapshotAuthor: "b", ownAccountID: "me",
                                        isParticipant: { $0 == "b" }) == "b")
    }

    @Test func aDeletedQuotedMessageReadsDeletedWhateverTheSnapshotSays() throws {
        let model = makeModel()
        var reply = Self.outgoing(Self.momID, "Yes")
        reply.replyTo = TaoReplyReference(messageID: "m-1", authorAccountID: Self.momID, text: "Are you coming at 7?")
        model.debugApplyDeletion(targets: ["m-1"], chat: Self.momID)
        let quote = try #require(model.replyQuote(for: reply))
        #expect(quote.isDeleted)
        #expect(quote.line == TaoReplies.deletedMessage)
    }

    @Test func aQuoteOutsideTheRepliesThreadShowsAsAPlainMessage() throws {
        let model = makeModel()
        // A thread reply quoting a message of the main timeline: ignored.
        var inThread = Self.outgoing(Self.momID, "Pie")
        inThread.threadRootMessageID = "m-2"
        inThread.replyTo = TaoReplyReference(messageID: "m-1", authorAccountID: Self.momID)
        #expect(model.replyQuote(for: inThread) == nil)
        // Its own root and a reply of the same thread stand.
        inThread.replyTo = TaoReplyReference(messageID: "m-2", authorAccountID: Self.momID)
        #expect(model.replyQuote(for: inThread) != nil)
        inThread.replyTo = TaoReplyReference(messageID: "m-3", authorAccountID: Self.momID)
        #expect(model.replyQuote(for: inThread) != nil)
    }

    @Test func aReceivedReplyToAnotherChatOrThreadIsDropped() {
        let model = makeModel()
        let dads = TaoReplyReference(messageID: "d-1", authorAccountID: Self.dadID)
        #expect(model.debugAcceptedReply(dads, chat: Self.momID, threadRootID: nil) == nil, "a message of another chat")
        #expect(model.debugAcceptedReply(dads, chat: Self.dadID, threadRootID: nil) == dads)
        let unknown = TaoReplyReference(messageID: "never-seen", authorAccountID: Self.momID, text: "hi")
        #expect(model.debugAcceptedReply(unknown, chat: Self.momID, threadRootID: nil) == unknown, "taken on the snapshot")
        let mainTimeline = TaoReplyReference(messageID: "m-1", authorAccountID: Self.momID)
        #expect(model.debugAcceptedReply(mainTimeline, chat: Self.momID, threadRootID: "m-2") == nil)
        #expect(model.debugAcceptedReply(TaoReplyReference(messageID: "m-3", authorAccountID: Self.momID),
                                         chat: Self.momID, threadRootID: "m-2") != nil)
        #expect(model.debugAcceptedReply(TaoReplyReference(messageID: "", authorAccountID: Self.momID),
                                         chat: Self.momID, threadRootID: nil) == nil, "no id, no quote")
    }

    @Test func acceptsIsThePureRule() {
        #expect(TaoReplies.accepts(replyThreadRootID: nil, quoted: .unknown))
        #expect(!TaoReplies.accepts(replyThreadRootID: nil, quoted: .otherChat))
        #expect(TaoReplies.accepts(replyThreadRootID: nil, quoted: .thisChat(threadRootID: "r", threadIdentifier: "x")))
        #expect(TaoReplies.accepts(replyThreadRootID: "r", quoted: .thisChat(threadRootID: nil, threadIdentifier: "r")))
        #expect(TaoReplies.accepts(replyThreadRootID: "r", quoted: .thisChat(threadRootID: "r", threadIdentifier: "y")))
        #expect(!TaoReplies.accepts(replyThreadRootID: "r", quoted: .thisChat(threadRootID: nil, threadIdentifier: "z")))
        #expect(!TaoReplies.accepts(replyThreadRootID: "r", quoted: .thisChat(threadRootID: "q", threadIdentifier: "y")))
    }

    // MARK: - Wire and storage

    @Test func replyToRoundTripsThroughTheWire() throws {
        let reference = TaoReplyReference(messageID: "m-1", authorAccountID: Self.momID, text: "Are you coming?", media: "image")
        let plaintext = try TaoClientModel.debugReplyPlaintext(text: "Yes", replyTo: reference)
        let object = try #require(try JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        let wire = try #require(object["reply_to"] as? [String: Any])
        #expect(wire["message_id"] as? String == "m-1")
        #expect(wire["author_account_id"] as? String == Self.momID)
        #expect(wire["text"] as? String == "Are you coming?")
        #expect(wire["media"] as? String == "image")

        let decoded = try TaoClientModel.debugDecodedReply(plaintext)
        #expect(decoded.text == "Yes")
        #expect(decoded.replyTo == reference)

        // Without one, no key at all.
        let plain = try TaoClientModel.debugReplyPlaintext(text: "Hi", replyTo: nil)
        #expect(!String(decoding: plain, as: UTF8.self).contains("reply_to"))
    }

    /// A `reply_to` a sender got wrong costs only the quote, never the message.
    @Test func aBrokenReplyToNeverBreaksTheMessage() throws {
        for broken in [#""reply_to":"m-1""#, #""reply_to":{}"#, #""reply_to":{"message_id":5,"author_account_id":"a"}"#,
                       #""reply_to":{"message_id":"m-1"}"#] {
            let json = #"{"version":"v1","kind":"tao-silence-message","text":"Hello","client_message_id":"x","#
                + broken + "}"
            let decoded = try TaoClientModel.debugDecodedReply(Data(json.utf8))
            #expect(decoded.text == "Hello", "\(broken)")
            #expect(decoded.replyTo == nil, "\(broken)")
        }
        let unknownMedia = #"{"version":"v1","kind":"tao-silence-message","text":"Hello","reply_to":{"message_id":"m","author_account_id":"a","media":"hologram"}}"#
        let decoded = try TaoClientModel.debugDecodedReply(Data(unknownMedia.utf8))
        #expect(decoded.replyTo?.messageID == "m")
        #expect(decoded.replyTo?.media == nil)
    }

    @Test func replyToSurvivesTheStoredRow() throws {
        var message = Self.outgoing(Self.momID, "Yes")
        message.replyTo = TaoReplyReference(messageID: "m-1", authorAccountID: Self.momID, text: "Are you coming?")
        let restored = try TaoClientModel.debugSnapshotRoundTrip(message)
        #expect(restored.replyTo == message.replyTo)

        let plain = try TaoClientModel.debugSnapshotRoundTrip(Self.outgoing(Self.momID, "Hi"))
        #expect(plain.replyTo == nil)
    }

    // MARK: - Groups (docs/group-chats.md §5.4 rule 3)

    @Test func aReplyToTheGroupBotIsAddressedToTheBot() {
        let sender = "S", bot = "B", other = "P"
        #expect(TaoGroups.addressedTo(sender: sender, mentioned: [], botAccountID: bot, replyToAuthor: bot) == [bot])
        #expect(TaoGroups.addressedTo(sender: sender, mentioned: [], botAccountID: bot, replyToAuthor: other).isEmpty)
        #expect(TaoGroups.addressedTo(sender: sender, mentioned: [other], botAccountID: bot, replyToAuthor: bot) == [bot, other])
        #expect(TaoGroups.addressedTo(sender: sender, mentioned: [], botAccountID: nil, replyToAuthor: bot).isEmpty)
    }
}
