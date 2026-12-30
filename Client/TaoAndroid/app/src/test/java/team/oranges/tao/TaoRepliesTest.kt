package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** docs/client.md "Replies" and docs/protocol.md "replies": the wire, the snapshot, the default reply and the quote shown. */
class TaoRepliesTest {
    private val me = "me-account"
    private val peer = "peer-account"
    private val bot = "bot-account"
    private val other = "other-account"

    private val words = TaoReplyWords(media = { kind -> mapOf("image" to "Photo", "audio" to "Voice message", "location" to "📍 Location",
        "contact" to "Contact")[kind] }, message = "Message", deleted = "Deleted message")

    private fun message(id: String, text: String, contact: String = peer, outgoing: Boolean = false, transport: String? = "t-$id",
                        threadRootId: String? = null, replyTo: TaoReplyTo? = null, attachments: List<TaoAttachment> = emptyList(),
                        authorId: String? = null, sequence: Long = 1) =
        TaoMessage(id, contact, text, 1_800_000_000_000L + sequence, sequence, outgoing, if (outgoing) "sent" else "received",
            attachments = attachments, transportMessageId = transport, threadRootId = threadRootId, replyTo = replyTo, authorId = authorId)

    private fun engine(messages: List<TaoMessage>, deletions: List<TaoDeletion> = emptyList()) = TaoChatEngine(me).apply {
        load(
            contacts = listOf(
                TaoContact(peer, "Peer", "peer-key", "peer-sign", "person"),
                TaoContact(other, "Other", "other-key", "other-sign", "person"),
                TaoContact(me, "Saved Messages", "me-key", "me-sign", "system")
            ),
            messages = messages,
            deletions = deletions
        )
    }

    // MARK: The wire

    @Test fun aReplyGoesOnTheWireAndComesBack() {
        val replyTo = TaoReplyTo("c-1", peer, "Dinner at 7?", "image")
        val payload = TaoWire.messagePayload("Yes!", "c-2", replyTo = replyTo)
        val json = payload.getJSONObject("reply_to")
        assertEquals("c-1", json.getString("message_id"))
        assertEquals(peer, json.getString("author_account_id"))
        assertEquals("Dinner at 7?", json.getString("text"))
        assertEquals("image", json.getString("media"))
        assertEquals(replyTo, (TaoWire.decode(payload.toString()) as TaoPayload.Message).replyTo)
        // The self-sync copy, We's and a group's payloads carry it too.
        assertEquals(replyTo, (TaoWire.decode(TaoWire.selfSyncCopy(payload, peer, 4).toString()) as TaoPayload.Message).replyTo)
        assertEquals(replyTo, (TaoWire.decode(TaoWire.weMessagePayload("Yes", "c-3", replyTo = replyTo).toString()) as TaoPayload.Message).replyTo)
        assertEquals(replyTo, (TaoWire.decode(TaoWire.groupMessagePayload("g1", "Yes", "c-4", emptyList(), replyTo = replyTo).toString()) as TaoPayload.Message).replyTo)
        // A plain message has none, and a forward never names one.
        assertFalse(TaoWire.messagePayload("Hi", "c-5").has("reply_to"))
        assertFalse(TaoWire.messagePayload("Hi", "c-6", forwardedFrom = TaoForwardOrigin(peer, "Peer")).has("reply_to"))
    }

    @Test fun onlyTheIdAndTheAuthorAreRequired() {
        fun decode(replyTo: JSONObject) = (TaoWire.decode(JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "ok")
            .put("reply_to", replyTo).toString()) as TaoPayload.Message).replyTo
        assertEquals(TaoReplyTo("c-1", peer), decode(JSONObject().put("message_id", "c-1").put("author_account_id", peer)))
        assertNull(decode(JSONObject().put("message_id", "c-1")))
        assertNull(decode(JSONObject().put("author_account_id", peer)))
        assertNull(decode(JSONObject().put("message_id", "").put("author_account_id", peer)))
        // A media word we do not know is dropped; a sender's long text is held to 200 characters, on one line.
        val loose = decode(JSONObject().put("message_id", "c-1").put("author_account_id", peer).put("media", "hologram").put("text", "a\n" + "b".repeat(300)))
        assertNull(loose?.media)
        assertEquals(200, loose?.text?.length)
        assertTrue(loose!!.text!!.startsWith("a b") && loose.text!!.endsWith("..."))
    }

    // MARK: The snapshot

    @Test fun theSnapshotIsTheNotificationTextCutTo200() {
        assertEquals(TaoReplyTo("m1", peer, "Hello there"), taoReplySnapshot(message("m1", "\n Hello \n there"), peer))
        assertEquals("Pick one", taoReplySnapshot(message("m1", "Pick one\n:::[A|a=>a]"), peer).text)
        val long = taoReplySnapshot(message("m1", "x".repeat(201)), peer).text!!
        assertEquals("x".repeat(197) + "...", long)
        assertEquals("x".repeat(200), taoReplySnapshot(message("m1", "x".repeat(200)), peer).text)
    }

    @Test fun theSnapshotNamesItsMediaAndHasNoTextWithoutOne() {
        val photo = taoReplySnapshot(message("m1", "", attachments = listOf(TaoAttachment("image", "p.jpg", "image/jpeg"))), peer)
        assertNull(photo.text)
        assertEquals("image", photo.media)
        assertEquals("video", taoReplySnapshot(message("m1", "", attachments = listOf(TaoAttachment("file", "c.mov", "video/quicktime"))), peer).media)
        assertEquals("audio", taoReplySnapshot(message("m1", "", attachments = listOf(TaoAttachment("audio", "v.m4a", "audio/mp4"))), peer).media)
        val caption = taoReplySnapshot(message("m1", "Look", attachments = listOf(TaoAttachment("file", "a.pdf", "application/pdf"))), peer)
        assertEquals(TaoReplyTo("m1", peer, "Look", "file"), caption)
        val place = message("m1", "fallback line: 50.45, 30.52").copy(location = TaoLocation(50.45, 30.52, title = "Home"))
        assertEquals(TaoReplyTo("m1", peer, "Home", "location"), taoReplySnapshot(place, peer))
        val card = message("m1", "").copy(contactCard = TaoContactCard("acc", "Wika", "bot", "s", "e"))
        assertEquals(TaoReplyTo("m1", peer, null, "contact"), taoReplySnapshot(card, peer))
    }

    @Test fun theAuthorIsMeTheMemberOrTheContact() {
        assertEquals(me, taoMessageAuthor(message("m1", "x", outgoing = true), me))
        assertEquals(other, taoMessageAuthor(message("m1", "x", contact = TaoWe.CHAT_ID, authorId = other), me))
        assertEquals(peer, taoMessageAuthor(message("m1", "x"), me))
    }

    // MARK: Which reply comes first

    @Test fun autoThreadsWithABotAndQuotesEveryOtherChat() {
        assertEquals(TaoReplyMode.THREAD, taoDefaultReply("bot", canThread = true))
        assertEquals(TaoReplyMode.QUOTE, taoDefaultReply("person", canThread = true))
        assertEquals(TaoReplyMode.QUOTE, taoDefaultReply(TaoWe.KIND, canThread = true))
        assertEquals(TaoReplyMode.QUOTE, taoDefaultReply(TaoGroups.KIND, canThread = true))
        // Saved Messages never starts a thread; a thread reply, an id-less message or one inside a thread cannot either.
        assertEquals(TaoReplyMode.QUOTE, taoDefaultReply("system", canThread = false))
        assertEquals(TaoReplyMode.QUOTE, taoDefaultReply("bot", canThread = false))
    }

    @Test fun eachQuickReplyByChatKindAndWhetherAThreadCanStart() {
        val kinds = listOf("person", "bot", "system", TaoWe.KIND, TaoGroups.KIND)
        for (kind in kinds) {
            assertEquals(kind, TaoReplyMode.THREAD, taoDefaultReply(kind, canThread = true, mode = TaoQuickReply.THREAD))
            assertEquals(kind, TaoReplyMode.QUOTE, taoDefaultReply(kind, canThread = true, mode = TaoQuickReply.CHAT))
            assertEquals(kind, if (kind == "bot") TaoReplyMode.THREAD else TaoReplyMode.QUOTE, taoDefaultReply(kind, canThread = true, mode = TaoQuickReply.AUTO))
            // Where no thread can start, every mode quotes.
            for (mode in TaoQuickReply.entries) assertEquals("$kind $mode", TaoReplyMode.QUOTE, taoDefaultReply(kind, canThread = false, mode = mode))
        }
    }

    @Test fun theSettingIsAWordAndUnknownIsAuto() {
        assertEquals(TaoQuickReply.AUTO, TaoQuickReply.of(null))
        assertEquals(TaoQuickReply.AUTO, TaoQuickReply.of("sideways"))
        for (mode in TaoQuickReply.entries) assertEquals(mode, TaoQuickReply.of(mode.key))
        assertEquals(listOf("auto", "thread", "chat"), TaoQuickReply.entries.map { it.key })
    }

    @Test fun theMenuOffersBothRepliesTheDefaultFirst() {
        val theirs = message("m1", "Hi")
        val person = taoMessageMenuItems(theirs, canThread = true, inThread = false, aiGateway = false, canReply = true) { false }
        assertTrue(person.reply && person.replyInThread && !person.threadFirst)
        val botChat = taoMessageMenuItems(theirs, canThread = true, inThread = false, aiGateway = false, canReply = true,
            defaultReply = taoDefaultReply("bot", canThread = true)) { false }
        assertTrue(botChat.reply && botChat.replyInThread && botChat.threadFirst)
        // In a thread only Reply; a stream is not quoted until it is done.
        val thread = taoMessageMenuItems(theirs, canThread = false, inThread = true, aiGateway = false, canReply = true) { false }
        assertTrue(thread.reply && !thread.replyInThread)
        assertFalse(taoMessageMenuItems(theirs.copy(streaming = true), canThread = false, inThread = false, aiGateway = false, canReply = true) { false }.reply)
        assertFalse(taoMessageMenuItems(theirs, canThread = true, inThread = false, aiGateway = false) { false }.reply)
    }

    @Test fun theComposerKeepsOneReplyAndAnEditReplacesIt() {
        val first = message("m1", "One")
        val second = message("m2", "Two")
        val replying = TaoComposerState(text = "draft").beginReply(first)
        assertEquals("m1", replying.replyToId)
        assertEquals("m2", replying.beginReply(second).replyToId)
        assertFalse(TaoComposerState().beginReply(first).isEmpty)
        assertTrue(TaoComposerState().beginReply(first).endReply().isEmpty)
        val editing = replying.beginEdit(message("m3", "mine", outgoing = true))
        assertNull(editing.replyToId)
        // A reply during an edit gives the edit's draft back first.
        val back = editing.beginReply(second)
        assertFalse(back.isEditing)
        assertEquals("draft", back.text)
        assertEquals("m2", back.replyToId)
    }

    // MARK: The quote shown

    @Test fun theLiveOriginalWinsOverTheSnapshot() {
        val original = message("c1", "Dinner at 8 (edited)", sequence = 1)
        val reply = message("c2", "Yes", outgoing = true, sequence = 2, replyTo = TaoReplyTo("c1", peer, "Dinner at 7"))
        val quote = engine(listOf(original, reply)).quote(reply)!!
        assertEquals(original, quote.original)
        assertFalse(quote.deleted)
        assertEquals(peer, quote.authorAccountId)
        assertEquals("Dinner at 8 (edited)", taoQuoteLine(quote, words))
    }

    @Test fun aQuoteNamedByTransportIdIsFoundToo() {
        val original = message("c1", "Hi", transport = "env-1", sequence = 1)
        val reply = message("c2", "Hey", sequence = 2, replyTo = TaoReplyTo("env-1", peer))
        assertEquals(original, engine(listOf(original, reply)).quote(reply)?.original)
    }

    @Test fun withoutTheOriginalTheSnapshotThenItsMediaThenMessage() {
        val reply = message("c2", "Nice", sequence = 2, replyTo = TaoReplyTo("gone-from-here", me, "Our trip"))
        val quote = engine(listOf(reply)).quote(reply)!!
        assertNull(quote.original)
        // Not here, so "Not found in this chat"; in a direct chat only the peer is named from a snapshot.
        assertTrue(quote.notFound)
        assertNull(quote.authorAccountId)
        assertEquals("Our trip", taoQuoteLine(quote, words))
        val photo = reply.copy(replyTo = TaoReplyTo("x", peer, media = "image"))
        assertEquals("Photo", taoQuoteLine(engine(listOf(photo)).quote(photo)!!, words))
        val bare = reply.copy(replyTo = TaoReplyTo("x", peer))
        assertEquals("Message", taoQuoteLine(engine(listOf(bare)).quote(bare)!!, words))
    }

    @Test fun aHeldOriginalNamesItsOwnAuthorWhateverTheSnapshotClaims() {
        // The reply's snapshot says the peer wrote it; this device holds it as our own message.
        val original = message("c1", "Transfer the money", outgoing = true, sequence = 1)
        val reply = message("c2", "Done", sequence = 2, replyTo = TaoReplyTo("c1", peer, "Never transfer the money"))
        val quote = engine(listOf(original, reply)).quote(reply)!!
        assertEquals(me, quote.authorAccountId)
        assertFalse(quote.notFound)
        assertEquals("Transfer the money", taoQuoteLine(quote, words))
        // And the other way round: a snapshot claiming our words, held as the peer's.
        val theirs = message("c3", "I owe you", sequence = 3)
        val claim = message("c4", "ok", sequence = 4, replyTo = TaoReplyTo("c3", me, "You owe me"))
        assertEquals(peer, engine(listOf(theirs, claim)).quote(claim)!!.authorAccountId)
    }

    @Test fun anUnheldQuoteIsNotFoundAndNamesOnlyThePeer() {
        val fromPeer = message("c2", "Nice", sequence = 2, replyTo = TaoReplyTo("missing", peer, "Our trip"))
        val quote = engine(listOf(fromPeer)).quote(fromPeer)!!
        assertTrue(quote.notFound)
        assertEquals(peer, quote.authorAccountId)
        // Someone outside the chat is never named.
        val stranger = fromPeer.copy(replyTo = TaoReplyTo("missing", other, "I said so"))
        val unnamed = engine(listOf(stranger)).quote(stranger)!!
        assertTrue(unnamed.notFound)
        assertNull(unnamed.authorAccountId)
        // In a group, where this account is a member: a snapshot claiming our own words is never named either.
        val group = "grp_0123456789abcdefghijkl"
        val inGroup = message("g2", "Really?", contact = group, sequence = 5, authorId = peer, replyTo = TaoReplyTo("missing", me, "I agree"))
        val claimed = taoResolveQuote(inGroup, listOf(inGroup), me, deleted = { false }, inOtherChat = { false }, rootOf = { null },
            knownAuthor = { true })!!
        assertTrue(claimed.notFound)
        assertNull(claimed.authorAccountId)
        val member = inGroup.copy(replyTo = TaoReplyTo("missing", peer, "I agree"))
        assertEquals(peer, taoResolveQuote(member, listOf(member), me, deleted = { false }, inOtherChat = { false }, rootOf = { null },
            knownAuthor = { it == peer })!!.authorAccountId)
        // A deleted original is known: deleted, not "not found".
        val gone = engine(listOf(fromPeer), deletions = listOf(TaoDeletion(peer, "missing"))).quote(fromPeer)!!
        assertTrue(gone.deleted)
        assertFalse(gone.notFound)
        // The heading the bubble draws.
        assertEquals("Peer · Not found in this chat", taoQuoteHeading("Peer", true, "Not found in this chat"))
        assertEquals("Not found in this chat", taoQuoteHeading(null, true, "Not found in this chat"))
        assertEquals("Peer", taoQuoteHeading("Peer", false, "Not found in this chat"))
    }

    @Test fun aDeletedOriginalReadsDeletedWhateverTheSnapshotSays() {
        val reply = message("c2", "Ha", sequence = 2, replyTo = TaoReplyTo("c1", peer, "Something I regret"))
        val quote = engine(listOf(reply), deletions = listOf(TaoDeletion(peer, "c1"))).quote(reply)!!
        assertTrue(quote.deleted)
        assertEquals("Deleted message", taoQuoteLine(quote, words))
    }

    @Test fun aQuoteOfAnotherChatIsIgnored() {
        val elsewhere = message("c1", "Secret plans", contact = other, sequence = 1)
        val reply = message("c2", "Look", sequence = 2, replyTo = TaoReplyTo("c1", other, "Secret plans"))
        assertNull(engine(listOf(elsewhere, reply)).quote(reply))
        assertNull(engine(listOf(reply.copy(replyTo = TaoReplyTo("c2", peer)))).quote(reply.copy(replyTo = TaoReplyTo("c2", peer))))
    }

    @Test fun aReplyInAThreadQuotesOnlyThatThread() {
        val root = message("r1", "Root", sequence = 1)
        val otherRoot = message("r2", "Other root", sequence = 2)
        val inThread = message("a1", "In the thread", threadRootId = "r1", sequence = 3)
        val elsewhere = message("b1", "Other thread", threadRootId = "r2", sequence = 4)
        fun reply(quoted: String) = message("q-$quoted", "re", outgoing = true, threadRootId = "r1", sequence = 10, replyTo = TaoReplyTo(quoted, peer))
        val chat = listOf(root, otherRoot, inThread, elsewhere)
        assertEquals(root, engine(chat + reply("r1")).quote(reply("r1"))?.original)
        assertEquals(inThread, engine(chat + reply("a1")).quote(reply("a1"))?.original)
        assertNull(engine(chat + reply("b1")).quote(reply("b1")))
        assertNull(engine(chat + reply("r2")).quote(reply("r2")))
        // A message of the chat itself may quote a thread reply: the tap opens its thread.
        val main = message("m9", "re", sequence = 11, replyTo = TaoReplyTo("a1", peer))
        assertNotNull(engine(chat + main).quote(main)?.original)
    }

    @Test fun aHeldContactCardIsNamedAndAMediaWordStandsAlone() {
        val card = message("c1", "", sequence = 1).copy(contactCard = TaoContactCard("acc", "Wika", "bot", "s", "e"))
        val reply = message("c2", "Who?", sequence = 2, replyTo = TaoReplyTo("c1", peer, media = "contact"))
        val quote = engine(listOf(card, reply)).quote(reply)!!
        assertEquals("Contact: Wika", taoQuoteLine(quote, words) { "Contact: $it" })
        assertEquals("Contact", taoQuoteLine(quote, words))
    }

    // MARK: Groups

    @Test fun quotingTheGroupBotAddressesIt() {
        assertEquals(listOf("anna", bot), taoGroupReplyMentions(listOf("anna"), TaoReplyTo("c1", bot), bot))
        assertEquals(listOf(bot), taoGroupReplyMentions(listOf(bot), TaoReplyTo("c1", bot), bot))
        assertEquals(listOf("anna"), taoGroupReplyMentions(listOf("anna"), TaoReplyTo("c1", "anna"), bot))
        assertEquals(emptyList<String>(), taoGroupReplyMentions(emptyList(), null, bot))
        assertEquals(emptyList<String>(), taoGroupReplyMentions(emptyList(), TaoReplyTo("c1", bot), null))
        // The core then addresses the bot: TaoGroupsCoreTest.aQuoteOfTheBotIsAddressedToIt.
    }

    // MARK: Ingest and the store

    @Test fun anIngestedReplyKeepsItsQuoteAndAnEditKeepsIt() {
        val engine = engine(listOf(message("c1", "Question", outgoing = true, transport = "t1", sequence = 1)))
        val plaintext = TaoWire.messagePayload("Answer", "c2", replyTo = TaoReplyTo("c1", me, "Question")).toString()
        engine.ingest(RemoteEnvelope("t2", peer, "device", me, 1_800_000_000_100L, "n", "c", "s", 2, null), TaoWire.decode(plaintext), live = true)
        val reply = engine.message(peer, "c2")!!
        assertEquals(TaoReplyTo("c1", me, "Question"), reply.replyTo)
        assertEquals("You", engine.quote(reply)?.authorAccountId?.let { if (it == me) "You" else it })
        val edit = TaoWire.edit("c2", "Answer, edited").toString()
        engine.ingest(RemoteEnvelope("t3", peer, "device", me, 1_800_000_000_200L, "n", "c", "s", 3, null), TaoWire.decode(edit), live = true)
        assertEquals("Answer, edited", engine.message(peer, "c2")?.text)
        assertEquals(TaoReplyTo("c1", me, "Question"), engine.message(peer, "c2")?.replyTo)
    }
}
