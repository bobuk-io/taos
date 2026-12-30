package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The chat rules of docs/client.md, as `TaoChatEngine` applies them — the Apple clients' behaviour. */
class TaoChatEngineTest {
    private val me = "me-account"
    private val peer = "peer-account"
    private val bot = "bot-account"

    private fun engine() = TaoChatEngine(me).apply {
        load(
            contacts = listOf(
                TaoContact(peer, "Peer", "peer-key", "peer-sign", "person"),
                TaoContact(bot, "Bot", "bot-key", "bot-sign", "bot"),
                TaoContact(me, "Saved Messages", "me-key", "me-sign", "system")
            ),
            messages = emptyList()
        )
    }

    private var envelopeCounter = 0
    private fun envelope(
        sender: String,
        recipient: String = me,
        sentAt: Long = 1_800_000_000_000L + envelopeCounter,
        sequence: Long? = null,
        delegatedBy: String? = null,
        id: String = "env-${++envelopeCounter}"
    ) = RemoteEnvelope(id, sender, "device", recipient, sentAt, "nonce", "cipher", "sig", sequence, delegatedBy)

    private fun message(text: String, clientId: String? = null, extra: JSONObject.() -> Unit = {}) = JSONObject()
        .put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", text)
        .apply { clientId?.let { put("client_message_id", it) } }.apply(extra).toString()

    private fun TaoChatEngine.receive(envelope: RemoteEnvelope, plaintext: String, live: Boolean = true) =
        ingest(envelope, TaoWire.decode(plaintext), live)

    @Test fun aNotificationKnowsItsAuthorsAsThisDeviceDoes() {
        val engine = engine()
        val picture = TaoAttachment("image", "a.jpg", "image/jpeg", "AAAA")
        engine.load(listOf(TaoContact(peer, "Peer", "k", "s", "person", picture)), emptyList())
        val stranger = "stranger-account-id"
        val run = listOf(peer, stranger, peer).mapIndexed { index, author -> TaoMessage("m$index", TaoWe.CHAT_ID, "x", 1, 1, false, "received", authorId = author) }
        val we = engine.chatNotification(TaoWe.contact(), run, mapOf(peer to "Annie"))
        assertEquals(setOf(peer, stranger), we.authors.keys)
        assertEquals("Annie" to picture, we.author(run[0])?.run { displayName to avatar })
        assertEquals(taoShortAccount(stranger) to null, we.author(run[1])?.run { displayName to avatar })
        // A direct chat's messages are its contact's.
        val direct = checkNotNull(engine.contact(peer))
        assertTrue(engine.chatNotification(direct, listOf(TaoMessage("m", peer, "x", 1, 1, false, "received")), emptyMap()).authors.isEmpty())
    }

    @Test fun aMessageLearnsFromHistoryThatItsSenderWantedNoPreview() {
        val engine = engine()
        val envelope = envelope(peer, sequence = 5)
        // As a version that did not read the flag kept it.
        engine.receive(envelope, message("https://example.org", "c1"))
        assertFalse(engine.messages(peer).single().noLinkPreview)
        engine.drainChanges()
        engine.receive(envelope, message("https://example.org", "c1") { put("link_preview", false) }, live = false)
        assertTrue(engine.messages(peer).single().noLinkPreview)
        assertTrue("and it is stored", engine.drainChanges().messages.single().noLinkPreview)
        engine.receive(envelope, message("https://example.org", "c1"), live = false)
        assertTrue(engine.messages(peer).single().noLinkPreview)
    }

    @Test fun aLiveMessageIsUnreadAndAcknowledgedAsRead() {
        val engine = engine()
        val result = engine.receive(envelope(peer, sequence = 5), message("Hi", "c1")) as TaoIngestResult.Received
        assertEquals("c1", result.readReceipt)
        assertEquals("Hi", result.message?.text)
        assertEquals(listOf("Hi"), engine.messages(peer).map { it.text })
        assertEquals(1, engine.unreadCount(peer))
        assertEquals("c1", engine.firstUnreadId(peer))
    }

    @Test fun theChatOnScreenStaysReadWhileTheAppIsInFront() {
        val engine = engine().apply { activeChatId = peer; isForeground = true }
        engine.receive(envelope(peer), message("Seen", "c1"))
        assertEquals(0, engine.unreadCount(peer))
        engine.isForeground = false
        engine.receive(envelope(peer), message("Away", "c2"))
        assertEquals(1, engine.unreadCount(peer))
    }

    @Test fun aRedeliveryAddsNothingButTheBrokersSequence() {
        val engine = engine()
        val first = envelope(peer, id = "same")
        engine.receive(first, message("Hi", "c1"))
        val again = engine.receive(first.copy(serverSequence = 9), message("Hi", "c1")) as TaoIngestResult.Received
        assertNull(again.message)
        assertEquals(1, engine.messages(peer).size)
        assertEquals(9L, engine.messages(peer).single().serverSequence)
        assertEquals(1, engine.unreadCount(peer))
    }

    @Test fun historyNeverCountsUnreadNorDiscoversAContact() {
        val engine = engine()
        assertEquals(TaoIngestResult.Applied, engine.receive(envelope(peer), message("Old", "c1"), live = false))
        assertEquals(0, engine.unreadCount(peer))
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope("stranger"), message("Who?", "c2"), live = false))
        assertTrue(engine.messages("stranger").isEmpty())
    }

    @Test fun aSelfSyncCopyIsOurOwnMessageAndNeverDowngradesItsSequence() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("mine", peer, "Hello", 1_800_000_000_000L, null, true, "pending"))
        engine.markSent(peer, "mine", "real-transport", 41)
        // A legacy copy without `sync_server_sequence` must not erase the known 41.
        engine.receive(envelope(me, me, sequence = 43), message("Hello", "mine") { put("sync_recipient_account_id", peer) }, live = false)
        val row = engine.messages(peer).single()
        assertTrue(row.outgoing)
        assertEquals(41L, row.serverSequence)
        assertEquals(0, engine.unreadCount(peer))
        // A copy that carries it wins.
        engine.receive(envelope(me, me, sequence = 44), message("Hello", "mine") {
            put("sync_recipient_account_id", peer); put("sync_server_sequence", 42)
        }, live = false)
        assertEquals(42L, engine.messages(peer).single().serverSequence)
    }

    @Test fun aSelfSyncCopyOrdersByItsOriginalNotItsOwnTransport() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 11), message("Bot answer", "answer"), live = false)
        // Our question had sequence 10; its self-sync copy was accepted later, at 12.
        engine.receive(envelope(me, me, sequence = 12), message("Question", "question") {
            put("sync_recipient_account_id", peer); put("sync_server_sequence", 10)
        }, live = false)
        assertEquals(listOf("Question", "Bot answer"), engine.messages(peer).map { it.text })
    }

    @Test fun aStreamGrowsByDeltasAppliedOnceAndSettlesOnDone() {
        val engine = engine()
        engine.receive(envelope(bot, sequence = 1), message("", "s1") { put("streaming", true) })
        assertTrue(engine.isTyping(bot))
        val delta = envelope(bot, sequence = 2)
        val deltaText = JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "s1")
            .put("state", "append").put("delta", "Hel").toString()
        engine.receive(delta, deltaText)
        engine.receive(delta, deltaText) // the same envelope again: a delta appends, so never twice
        engine.receive(envelope(bot, sequence = 3), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "s1").put("delta", "lo").toString())
        assertEquals("Hello", engine.messages(bot).single().text)
        assertTrue(engine.messages(bot).single().streaming)
        engine.receive(envelope(bot, sequence = 4), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "s1").put("state", "done").put("text", "Hello, world").toString())
        val done = engine.messages(bot).single()
        assertEquals("Hello, world", done.text)
        assertFalse(done.streaming)
        assertFalse(engine.isTyping(bot))
    }

    @Test fun aStreamWithoutItsAnchorStartsWhereItsFirstEnvelopeSits() {
        val engine = engine()
        engine.receive(envelope(bot, sentAt = 2_000, sequence = 20), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "orphan").put("delta", "late").toString(), live = false)
        engine.receive(envelope(bot, sentAt = 1_000, sequence = 15), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "orphan").put("delta", " early").toString(), live = false)
        val row = engine.messages(bot).single()
        assertEquals(15L, row.serverSequence)
        assertEquals(taoTimestampMillis(1_000), row.sentAt)
    }

    @Test fun aLiveStreamReportsItsCompleteMessageOnceWhenItIsDone() {
        val engine = engine()
        val stream = { state: String, extra: JSONObject.() -> Unit -> JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "s1").put("state", state).apply(extra).toString() }
        engine.receive(envelope(bot, sequence = 1), message("", "s1") { put("streaming", true) })
        assertEquals(TaoIngestResult.Applied, engine.receive(envelope(bot, sequence = 2), stream("append") { put("delta", "Hel") }))
        val done = engine.receive(envelope(bot, sequence = 3), stream("done") { put("text", "Hello") }) as TaoIngestResult.Finished
        assertEquals("Hello", done.message.text)
        assertFalse(done.message.streaming)
        // The same done again, or one from history, finishes nothing.
        assertEquals(TaoIngestResult.Applied, engine.receive(envelope(bot, sequence = 4), stream("done") { put("text", "Hello") }))
        engine.receive(envelope(bot, sequence = 5), message("", "s2") { put("streaming", true) })
        assertEquals(TaoIngestResult.Applied, engine.receive(envelope(bot, sequence = 6), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "s2").put("state", "done").put("text", "Old").toString(), live = false))
    }

    @Test fun aDoneWithoutItsAnchorStillFinishesTheAnswer() {
        val engine = engine()
        val done = engine.receive(envelope(bot, sequence = 1), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "lone").put("state", "done").put("text", "All at once").toString()) as TaoIngestResult.Finished
        assertEquals("All at once", done.message.text)
    }

    @Test fun aTranscriptFillsOnlyANoteWithoutOne() {
        val engine = engine()
        val note = TaoAttachment("audio", "voice.m4a", "audio/mp4", data = "AAAA")
        val described = note.copy(description = "Theirs")
        engine.receive(envelope(peer), message("", "n1") { put("attachments", TaoAttachment.encode(listOf(TaoAttachment("image", "a.png", "image/png", data = "AA"), note))) })
        engine.receive(envelope(peer), message("", "n2") { put("attachments", TaoAttachment.encode(listOf(described))) })
        engine.drainChanges()
        assertFalse(engine.setTranscript(peer, "n1", 0, "Not audio"))
        assertFalse(engine.setTranscript(peer, "n2", 0, "Ours"))
        assertFalse(engine.setTranscript(peer, "missing", 0, "Nobody"))
        assertFalse(engine.setTranscript(peer, "n1", 1, "  "))
        assertTrue(engine.setTranscript(peer, "n1", 1, " On my way "))
        val byId = engine.messages(peer).associateBy { it.messageId }
        assertEquals("On my way", byId.getValue("n1").attachments[1].description)
        assertEquals("Theirs", byId.getValue("n2").attachments[0].description)
        val changes = engine.drainChanges()
        assertEquals(listOf(TaoTranscript(peer, "n1", 1, "On my way")), changes.transcripts)
        assertEquals(listOf("n1"), changes.messages.map { it.messageId })
        assertFalse(engine.setTranscript(peer, "n1", 1, "Again"))
    }

    @Test fun onlyInlineNotesThatCameWithoutATranscriptAreTranscribed() {
        val note = TaoAttachment("audio", "voice.m4a", "audio/mp4", data = "AAAA")
        val blob = note.copy(data = "", blob = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 3))
        val message = TaoMessage("m", peer, "", 1, 1, false, "received",
            attachments = listOf(note, note.copy(description = "Said"), blob, note.compacted(), TaoAttachment("file", "f", "text/plain", data = "AA")))
        assertEquals(listOf(TaoUntranscribedNote(peer, "m", 0, "AAAA")), taoUntranscribedNotes(message))
        assertTrue(taoUntranscribedNotes(message.copy(outgoing = true)).isEmpty())
    }

    @Test fun aSelfSyncStreamNeverCreatesTheMessage() {
        val engine = engine()
        engine.receive(envelope(me, me), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "x").put("delta", "nope").put("sync_recipient_account_id", bot).toString())
        assertTrue(engine.messages(bot).isEmpty())
    }

    @Test fun onlyTheAuthorEditsAMessage() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("mine", peer, "Mine", 1, 1, true, "sent"))
        engine.receive(envelope(peer), message("Theirs", "theirs"))
        val edit = { target: String, text: String -> JSONObject().put("version", "v1").put("kind", TaoWire.EDIT)
            .put("target_client_message_id", target).put("text", text).toString() }
        engine.receive(envelope(peer), edit("mine", "hijacked"))
        engine.receive(envelope(peer), edit("theirs", "Theirs, fixed"))
        val byId = engine.messages(peer).associateBy { it.messageId }
        assertEquals("Mine", byId.getValue("mine").text)
        assertEquals("Theirs, fixed", byId.getValue("theirs").text)
        assertTrue(byId.getValue("theirs").edited)
    }

    @Test fun reactionsToggleAndReceiptsMarkOurMessages() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("mine", peer, "Mine", 1, 1, true, "sent"))
        val reaction = { add: Boolean -> JSONObject().put("version", "v1").put("kind", TaoWire.REACTION)
            .put("target_client_message_id", "mine").put("emoji", "👍").put("action", if (add) "add" else "remove").toString() }
        engine.receive(envelope(peer), reaction(true))
        assertEquals(setOf(peer), engine.messages(peer).single().reactions["👍"])
        assertEquals(true, engine.toggleReaction(peer, "mine", "👍"))
        assertEquals(setOf(peer, me), engine.messages(peer).single().reactions["👍"])
        engine.receive(envelope(peer), reaction(false))
        assertEquals(setOf(me), engine.messages(peer).single().reactions["👍"])
        engine.receive(envelope(peer), JSONObject().put("version", "v1").put("kind", TaoWire.READ)
            .put("client_message_ids", org.json.JSONArray(listOf("mine"))).toString())
        assertEquals(setOf(peer), engine.messages(peer).single().readBy)
    }

    @Test fun aDelegateWritesOnlyItsOwnChat() {
        val engine = engine().apply { selfSyncDelegates = setOf(bot) }
        val own = { recipient: String -> message("From the browser", "d-$recipient") { put("sync_recipient_account_id", recipient) } }
        engine.receive(envelope(me, me, delegatedBy = bot), own(bot))
        engine.receive(envelope(me, me, delegatedBy = bot), own(peer))
        assertEquals(1, engine.messages(bot).size)
        assertTrue(engine.messages(bot).single().outgoing)
        assertTrue(engine.messages(peer).isEmpty())
    }

    @Test fun aDelegateCountsOnlyAsGrantedAndOnlyForMessagesInItsOwnChat() {
        // docs/client.md "Delegated Self-Sync": the delegate must be on this account's own list of grants.
        val ungranted = engine()
        val own = message("From the browser", "d1") { put("sync_recipient_account_id", bot) }
        assertEquals(TaoIngestResult.Dropped, ungranted.receive(envelope(me, me, delegatedBy = bot), own))
        assertTrue(ungranted.messages(bot).isEmpty())

        val engine = engine().apply { selfSyncDelegates = setOf(bot) }
        val accepted = envelope(me, me, delegatedBy = bot)
        assertTrue(engine.acceptsDelegation(accepted, TaoWire.decode(own)))
        // Never into a shared chat, even naming its own chat inside.
        assertFalse(engine.acceptsDelegation(accepted.copy(chatId = "we"), TaoWire.decode(own)))
        // Never the account's settings, a tombstone, a read receipt or a secret request.
        val settings = JSONObject().put("version", "v1").put("kind", TaoWire.SETTINGS).put("sync_recipient_account_id", bot)
            .put("settings", JSONObject().put(TaoAccountSettings.delegateKey("mallory"), JSONObject().put("value", true).put("updated_at", 1))).toString()
        assertFalse(engine.acceptsDelegation(accepted, TaoWire.decode(settings)))
        val tombstone = TaoWire.delete(listOf("mine")).put("sync_recipient_account_id", bot).toString()
        assertFalse(engine.acceptsDelegation(accepted, TaoWire.decode(tombstone)))
        val read = JSONObject().put("version", "v1").put("kind", TaoWire.READ).put("sync_recipient_account_id", bot)
            .put("client_message_ids", org.json.JSONArray(listOf("x"))).toString()
        assertFalse(engine.acceptsDelegation(accepted, TaoWire.decode(read)))
        val secret = JSONObject().put("version", "v1").put("kind", TaoWire.SECRET_REQUEST).put("request_id", "r").put("prompt", "PIN?")
            .put("sync_recipient_account_id", bot).toString()
        assertFalse(engine.acceptsDelegation(accepted, TaoWire.decode(secret)))
        // An edit and a reaction in its own chat count.
        val edit = JSONObject().put("version", "v1").put("kind", TaoWire.EDIT).put("target_client_message_id", "d1").put("text", "fixed")
            .put("sync_recipient_account_id", bot).toString()
        assertTrue(engine.acceptsDelegation(accepted, TaoWire.decode(edit)))
        val reaction = JSONObject().put("version", "v1").put("kind", TaoWire.REACTION).put("target_client_message_id", "d1").put("emoji", "👍")
            .put("sync_recipient_account_id", bot).toString()
        assertTrue(engine.acceptsDelegation(accepted, TaoWire.decode(reaction)))
        // Another delegate is not this one.
        assertFalse(engine.acceptsDelegation(envelope(me, me, delegatedBy = peer), TaoWire.decode(own)))
    }

    @Test fun aQuietMessageIsUnreadOnlyFromAPerson() {
        val engine = engine()
        engine.receive(envelope(bot), message("Read elsewhere", "q1") { put("quiet", true) })
        engine.receive(envelope(peer), message("A person cannot silence", "q2") { put("quiet", true) })
        assertEquals(0, engine.unreadCount(bot))
        assertEquals(1, engine.unreadCount(peer))
    }

    @Test fun anIamRenamesLiveOnly() {
        val engine = engine()
        val iam = JSONObject().put("version", "v1").put("kind", TaoWire.IAM).put("display_name", "Alice").toString()
        engine.receive(envelope(peer), iam, live = false)
        assertEquals("Peer", engine.contact(peer)?.displayName)
        engine.receive(envelope(peer), iam)
        assertEquals("Alice", engine.contact(peer)?.displayName)
        assertTrue(engine.messages(peer).isEmpty())
    }

    @Test fun anIamBringsAVideoAvatarAndADifferentStillWithoutOneDropsIt() {
        val engine = engine()
        val still = TaoAttachment("image", "avatar.jpg", "image/jpeg", "AAAA")
        val video = TaoAvatarVideo("video/mp4", "a".repeat(64), 812_345)
        fun iam(avatar: TaoAttachment?, avatarVideo: TaoAvatarVideo?) = TaoWire.iam("Alice", avatar, avatarVideo).toString()
        engine.receive(envelope(peer), iam(still, video))
        assertEquals(video, engine.contact(peer)?.avatarVideo)
        // A name-only IAM keeps the avatar, its video too; so does the same still sent again.
        engine.receive(envelope(peer), iam(null, null))
        assertEquals(video, engine.contact(peer)?.avatarVideo)
        engine.receive(envelope(peer), iam(still, null))
        assertEquals(video, engine.contact(peer)?.avatarVideo)
        // A new still with no video is a new avatar: the old video goes.
        engine.receive(envelope(peer), iam(still.copy(data = "BBBB"), null))
        assertNull(engine.contact(peer)?.avatarVideo)
        assertEquals("BBBB", engine.contact(peer)?.avatar?.data)
    }

    @Test fun theRosterIsTheBrokersWordOnAVideoAvatar() {
        val engine = engine()
        val still = TaoAttachment("image", "avatar.jpg", "image/jpeg", "AAAA")
        val video = TaoAvatarVideo("video/mp4", "b".repeat(64), 1_000)
        fun roster(avatar: TaoAttachment?, avatarVideo: TaoAvatarVideo?) =
            engine.applyRoster(listOf(TaoContact(peer, "Peer", "peer-key", "peer-sign", "person", avatar, avatarVideo = avatarVideo)), emptySet())
        roster(still, video)
        assertEquals(video, engine.contact(peer)?.avatarVideo)
        // An entry with no picture says nothing about it: what is known stays.
        roster(null, null)
        assertEquals(video, engine.contact(peer)?.avatarVideo)
        assertEquals(still, engine.contact(peer)?.avatar)
        // A picture without a video: the video is gone on the broker.
        roster(still, null)
        assertNull(engine.contact(peer)?.avatarVideo)
    }

    /** An engine in which this account asked the peer for a secret under `r1`. */
    private fun askingEngine() = TaoChatEngine(me).apply {
        load(
            contacts = listOf(TaoContact(peer, "Peer", "peer-key", "peer-sign", "person"), TaoContact(bot, "Bot", "bot-key", "bot-sign", "bot")),
            messages = listOf(TaoMessage("asked", peer, "PIN?", 1_700_000_000_000L, 1, true, "sent", secretRequest = TaoSecretRequest("r1", "PIN?", null)))
        )
    }

    @Test fun anAnswerNobodyHereAskedForIsNotShown() {
        // Shown only as the answer to a request this account sent, in that chat.
        val engine = askingEngine()
        fun answer(id: String) = JSONObject().put("version", "v1").put("kind", TaoWire.SECRET_RESPONSE).put("request_id", id).put("text", "hunter2").toString()
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(peer), answer("never-asked")))
        // Our request to the peer is not one the bot may answer.
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(bot), answer("r1")))
        // A request the peer sent us (incoming) is no request of ours either.
        val theirs = askingEngine().apply {
            receive(envelope(bot), JSONObject().put("version", "v1").put("kind", TaoWire.SECRET_REQUEST).put("request_id", "b1")
                .put("client_message_id", "req").put("prompt", "Card number").toString())
        }
        assertEquals(TaoIngestResult.Dropped, theirs.receive(envelope(bot), answer("b1")))
        assertTrue(engine.receive(envelope(peer), answer("r1")) is TaoIngestResult.Secret)
        assertTrue(engine.issuedSecretRequest(peer, "r1"))
        assertFalse(engine.issuedSecretRequest(bot, "r1"))
    }

    @Test fun aSecretAnswerIsShownLiveAndNeverStored() {
        val engine = askingEngine()
        val answer = JSONObject().put("version", "v1").put("kind", TaoWire.SECRET_RESPONSE).put("request_id", "r1").put("text", "1234").toString()
        val shown = engine.receive(envelope(peer), answer) as TaoIngestResult.Secret
        assertEquals("1234", shown.secret.text)
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(peer), answer, live = false))
        assertEquals(listOf("asked"), engine.messages(peer).map { it.messageId })
        val request = JSONObject().put("version", "v1").put("kind", TaoWire.SECRET_REQUEST).put("request_id", "r2")
            .put("client_message_id", "req").put("prompt", "Card number").toString()
        engine.receive(envelope(bot), request)
        assertEquals("r2", engine.messages(bot).single().secretRequest?.requestId)
    }

    @Test fun readingAChatLeavesTheBandUntilAnswered() {
        val engine = engine()
        engine.receive(envelope(peer), message("One", "u1"))
        engine.receive(envelope(peer), message("Two", "u2"))
        engine.markChatRead(peer)
        assertEquals(0, engine.unreadCount(peer))
        assertEquals("u1", engine.unreadBand(peer))
        engine.addOutgoing(TaoMessage("reply", peer, "Reply", 3, null, true, "pending"))
        assertNull(engine.unreadBand(peer))
    }

    @Test fun theChatListPutsTheLatestActivityFirst() {
        val engine = engine()
        engine.receive(envelope(peer, sentAt = 1_800_000_000_100L), message("older", "o"))
        engine.receive(envelope(bot, sentAt = 1_800_000_000_200L), message("newer", "n"))
        assertEquals(listOf(bot, peer), engine.chatOrder().map { it.accountId })
    }

    @Test fun pinnedChatsComeFirstTheOnePinnedLastOnTop() {
        val engine = engine().apply {
            load(contacts = listOf(TaoContact("quiet", "Aaron", "k", "s", "person")), messages = emptyList())
        }
        engine.receive(envelope(peer, sentAt = 1_800_000_000_100L), message("older", "o"))
        engine.receive(envelope(bot, sentAt = 1_800_000_000_200L), message("newer", "n"))
        engine.setChatPinned("quiet", true, now = 10)
        engine.setChatPinned(peer, true, now = 20)
        assertEquals(listOf(peer, "quiet", bot), engine.chatOrder().map { it.accountId })
        // A clock that stepped back still puts the new pin on top.
        engine.setChatPinned(bot, true, now = 5)
        assertEquals(listOf(bot, peer, "quiet"), engine.chatOrder().map { it.accountId })
        engine.setChatPinned(bot, false)
        assertEquals(listOf(peer, "quiet", bot), engine.chatOrder().map { it.accountId })
        assertTrue(engine.isPinned(peer))
        assertEquals(mapOf(peer to 20L, "quiet" to 10L, bot to null), engine.drainChanges().chatStates.mapValues { it.value.pinnedAt })
    }

    @Test fun pinsAreKeptAcrossALoadAndGoWithTheirContact() {
        val engine = engine().apply { load(contacts = emptyList(), messages = emptyList(), pinned = mapOf(bot to 7L)) }
        assertEquals(bot, engine.chatOrder().first().accountId)
        engine.setChatPinned(me, true)
        assertTrue(!engine.isPinned(me))
        engine.drainChanges()
        engine.applyRoster(emptyList(), removed = setOf(bot))
        assertTrue(!engine.isPinned(bot))
        assertTrue(engine.drainChanges().chatStates.getValue(bot).isEmpty)
    }

    @Test fun markAsUnreadShowsOneWithoutABandUntilTheChatIsRead() {
        val engine = engine()
        engine.receive(envelope(peer), message("Hi", "c1"))
        engine.markChatRead(peer)
        engine.leaveChat(peer)
        engine.markChatUnread(peer)
        assertEquals(1, engine.unreadCount(peer))
        assertNull(engine.firstUnreadId(peer))
        // Already unread: the count stays what it is.
        engine.receive(envelope(peer), message("More", "c2"))
        engine.markChatUnread(peer)
        assertEquals(2, engine.unreadCount(peer))
        assertNull(engine.firstUnreadId(peer))
        engine.markChatRead(peer)
        assertEquals(0, engine.unreadCount(peer))
        assertNull(engine.unreadBand(peer))
        assertEquals(TaoChatState(0, null), engine.drainChanges().chatStates.getValue(peer))
    }

    @Test fun theNewestEditWinsWhateverOrderHistoryHoldsItIn() {
        val engine = engine()
        val edit = { text: String, sequence: Long -> engine.receive(envelope(me, me, sequence = sequence), JSONObject().put("version", "v1")
            .put("kind", TaoWire.EDIT).put("target_client_message_id", "late").put("text", text).put("sync_recipient_account_id", peer)
            // docs/protocol.md: the edit made later (edited_at) is the newer one, whatever the broker's order.
            .put("edited_at", 1_800_000_000_000L + sequence).toString(), live = false) }
        // The newest edit can arrive before its original message.
        edit("early-edit-wins", 30)
        val original = envelope(me, me, sequence = 25)
        val originalText = message("late-old-text", "late") { put("sync_recipient_account_id", peer) }
        engine.receive(original, originalText, live = false)
        assertEquals("early-edit-wins", engine.messages(peer).single().text)
        assertTrue(engine.messages(peer).single().edited)
        // An older edit loses, and a replayed original never brings its old text back.
        edit("older-edit", 15)
        engine.receive(original, originalText, live = false)
        assertEquals("early-edit-wins", engine.messages(peer).single().text)
        // What a reload starts from keeps the newest edit too.
        val reloaded = TaoChatEngine(me).apply {
            load(engine.contacts, emptyList(), edits = engine.drainChanges().edits)
            ingest(original, TaoWire.decode(originalText), live = false)
        }
        assertEquals("early-edit-wins", reloaded.messages(peer).single().text)
    }

    @Test fun aLocalEditIsOursAndStaysNewest() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("mine", peer, "Typo", 1_800_000_000_000L, 5, true, "sent"))
        assertTrue(engine.editOwnMessage(peer, "mine", "Fixed", editedAt = 1_800_000_000_500L))
        assertFalse(engine.editOwnMessage(peer, "missing", "Nope"))
        // Our own older edit, replayed from history, does not undo it.
        engine.receive(envelope(me, me, sentAt = 1_800_000_000_100L, sequence = 7), JSONObject().put("version", "v1")
            .put("kind", TaoWire.EDIT).put("target_client_message_id", "mine").put("text", "Older").put("sync_recipient_account_id", peer).toString(), live = false)
        assertEquals("Fixed", engine.messages(peer).single().text)
    }

    @Test fun aThreadHoldsItsRootAndReplies() {
        val engine = engine()
        engine.receive(envelope(peer, id = "root-transport", sequence = 1), message("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), message("Reply", "reply") { put("thread_root_id", "root-transport") })
        engine.receive(envelope(peer, sequence = 3), message("Next", "next"))
        assertEquals(listOf("Root", "Next"), engine.messages(peer).map { it.text })
        assertEquals(listOf("Root", "Reply"), engine.threadMessages(peer, "root").map { it.text })
        assertEquals(1, engine.replyCount(peer, "root"))
    }

    // What the Apple clients send: the root's client id, which a lookup by transport id never found.
    @Test fun aReplyNamingTheRootsClientIdIsInItsThread() {
        val engine = engine()
        engine.receive(envelope(peer, id = "root-transport", sequence = 1), message("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), message("Reply", "reply") { put("thread_root_id", "root") })
        assertEquals(listOf("Root"), engine.messages(peer).map { it.text })
        assertEquals(listOf("Root", "Reply"), engine.threadMessages(peer, "root").map { it.text })
        assertEquals(mapOf("root" to 1), engine.replyCounts(peer))
    }

    @Test fun repliesNamingEitherIdOfTheRootCountTogether() {
        val engine = engine()
        engine.receive(envelope(peer, id = "root-transport", sequence = 1), message("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), message("By client id", "a") { put("thread_root_id", "root") })
        engine.receive(envelope(peer, sequence = 3), message("By transport id", "b") { put("thread_root_id", "root-transport") })
        assertEquals(listOf("Root", "By client id", "By transport id"), engine.threadMessages(peer, "root").map { it.text })
        assertEquals(2, engine.replyCount(peer, "root"))
        val thread = engine.recentThreads(peer).single()
        assertEquals("Root", thread.root.text)
        assertEquals("By transport id", thread.latestReply.text)
        assertEquals(2, thread.replyCount)
    }

    // The thread answered last leads, by the broker's order and not by the sender's clock.
    @Test fun recentThreadsFollowTheCausalOrderOfTheirNewestReplies() {
        val engine = engine()
        engine.receive(envelope(peer, sentAt = 1_800_000_000_000L, sequence = 1), message("A", "a"))
        engine.receive(envelope(peer, sentAt = 1_800_000_001_000L, sequence = 2), message("B", "b"))
        engine.receive(envelope(peer, sentAt = 1_800_000_009_000L, sequence = 3), message("To B", "rb") { put("thread_root_id", "b") })
        engine.receive(envelope(peer, sentAt = 1_800_000_002_000L, sequence = 4), message("To A", "ra") { put("thread_root_id", "a") })
        engine.receive(envelope(peer, sentAt = 1_800_000_003_000L, sequence = 5), message("No thread", "c"))
        val threads = engine.recentThreads(peer)
        assertEquals(listOf("A", "B"), threads.map { it.root.text })
        assertEquals(listOf("To A", "To B"), threads.map { it.latestReply.text })
    }

    @Test fun recentThreadsKeepTheEightAnsweredLast() {
        val engine = engine()
        var sequence = 0L
        (1..10).forEach { engine.receive(envelope(peer, sequence = ++sequence), message("Root $it", "root-$it")) }
        // Answered in the order 3, 1, 4, 5, 9, 2, 6, 8, 7, 10: the two answered first drop out.
        listOf(3, 1, 4, 5, 9, 2, 6, 8, 7, 10).forEach { root ->
            engine.receive(envelope(peer, sequence = ++sequence), message("Reply to $root", "reply-$root") { put("thread_root_id", "root-$root") })
        }
        assertEquals(listOf(10, 7, 8, 6, 2, 9, 5, 4).map { "Root $it" }, engine.recentThreads(peer).map { it.root.text })
        assertEquals(10, engine.recentThreads(peer, limit = 20).size)
    }

    @Test fun aReplyWithoutItsRootListsNoThread() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 1), message("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), message("Orphan", "orphan") { put("thread_root_id", "gone") })
        assertEquals(listOf("Root"), engine.messages(peer).map { it.text })
        assertTrue(engine.recentThreads(peer).isEmpty())
        assertTrue(engine.replyCounts(peer).isEmpty())
        assertTrue(engine.threadMessages(peer, "gone").isEmpty())
    }

    // docs/client-ui.md §4.7.6: a reply into the chat on screen counts no unread, so its thread remembers it.
    @Test fun aReplyIntoAThreadNobodyHasOpenRaisesANotice() {
        val engine = engine().apply { activeChatId = peer; isForeground = true }
        engine.receive(envelope(peer, id = "root-transport", sequence = 1), message("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), message("First", "r1") { put("thread_root_id", "root-transport") })
        assertEquals(0, engine.unreadCount(peer))
        assertEquals(1, engine.threadNoticeCount(peer))
        assertEquals(mapOf("root" to 1), engine.threadNotices(peer))
        // The thread open in front of the person follows its own replies.
        engine.activeThreadRootId = "root"
        engine.receive(envelope(peer, sequence = 3), message("Second", "r2") { put("thread_root_id", "root") })
        assertEquals(1, engine.threadNoticeCount(peer))
        // Away, even the open thread gathers them.
        engine.isForeground = false
        engine.receive(envelope(peer, sequence = 4), message("Third", "r3") { put("thread_root_id", "root") })
        assertEquals(2, engine.threadNoticeCount(peer))
        // Our own replies, history and replies whose root is not here note nothing.
        engine.receive(envelope(me, me, sequence = 5), message("Mine", "m1") { put("thread_root_id", "root"); put("sync_recipient_account_id", peer) })
        engine.receive(envelope(peer, sequence = 6), message("Old", "r0") { put("thread_root_id", "root") }, live = false)
        engine.receive(envelope(peer, sequence = 7), message("Orphan", "o") { put("thread_root_id", "gone") })
        assertEquals(2, engine.threadNoticeCount(peer))
        assertEquals(mapOf(peer to mapOf("root" to TaoThreadNotice(2, "r3"))), engine.drainChanges().threadNotices)
        engine.clearThreadNotice(peer, "root")
        assertEquals(0, engine.threadNoticeCount(peer))
        assertEquals(mapOf(peer to emptyMap<String, TaoThreadNotice>()), engine.drainChanges().threadNotices)
    }

    @Test fun theFreshestNoticeIsServedFirstAndReadingTheChatClearsThemAll() {
        val engine = engine().apply { activeChatId = peer; isForeground = true }
        engine.receive(envelope(peer, sequence = 1), message("A", "a"))
        engine.receive(envelope(peer, sequence = 2), message("B", "b"))
        engine.receive(envelope(peer, sentAt = 1_800_000_009_000L, sequence = 3), message("To A, late clock", "ra") { put("thread_root_id", "a") })
        engine.receive(envelope(peer, sentAt = 1_800_000_005_000L, sequence = 4), message("To B", "rb") { put("thread_root_id", "b") })
        engine.receive(envelope(peer, sentAt = 1_800_000_006_000L, sequence = 5), message("To B again", "rb2") { put("thread_root_id", "b") })
        assertEquals(3, engine.threadNoticeCount(peer))
        // The newest noticed reply by its time leads, as on iOS.
        assertEquals("A", engine.takeFreshestThreadNotice(peer)?.text)
        assertEquals(mapOf("b" to 2), engine.threadNotices(peer))
        // Notices gather while the count stays at 0; reading the chat clears them anyway.
        engine.markChatRead(peer)
        assertEquals(0, engine.threadNoticeCount(peer))
        assertNull(engine.takeFreshestThreadNotice(peer))
        // They are kept across a load, and go with their contact.
        val restored = TaoChatEngine(me).apply {
            load(engine.contacts, engine.everyMessage(), notices = mapOf(peer to mapOf("b" to TaoThreadNotice(1, "rb"))))
        }
        assertEquals(1, restored.threadNoticeCount(peer))
        restored.applyRoster(emptyList(), setOf(peer))
        assertEquals(0, restored.threadNoticeCount(peer))
    }

    @Test fun aRunThatBeganWithAThreadReplyPutsTheBandAboveItsRoot() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("root", peer, "Mine", 1_800_000_000_000L, 1, true, "sent", transportMessageId = "root-transport"))
        engine.receive(envelope(peer, sequence = 2), message("Reply", "reply") { put("thread_root_id", "root-transport") })
        engine.receive(envelope(peer, sequence = 3), message("Later", "later"))
        engine.markChatRead(peer)
        assertEquals("reply", engine.unreadBand(peer))
        assertEquals("root" to true, engine.unreadBandAnchor(peer))
        val plain = engine()
        plain.receive(envelope(peer, sequence = 1), message("Hi", "hi"))
        plain.markChatRead(peer)
        assertEquals("hi" to false, plain.unreadBandAnchor(peer))
    }

    // A pin or a notification names a message that is not here yet: the history around it joins the chat in its causal place.
    @Test fun theHistoryAroundAMessageMergesIntoTheChatInItsPlace() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 100), message("Today", "today"))
        engine.receive(envelope(me, me, sequence = 101), message("My answer", "answer") { put("sync_recipient_account_id", peer) })
        val target = TaoMessageRef("pinned", "pinned-transport")
        assertNull(engine.locate(peer, target))
        val around = listOf(
            envelope(peer, id = "pinned-transport", sequence = 50) to message("Pinned long ago", "pinned"),
            envelope(peer, sequence = 49) to message("Before it", "before"),
            envelope(peer, sequence = 51) to message("In its thread", "reply") { put("thread_root_id", "pinned") }
        )
        val plaintexts = around.associate { (envelope, text) -> envelope.messageId to text }
        for (envelope in taoReplayOrder(around.map { it.first })) engine.receive(envelope, plaintexts.getValue(envelope.messageId), live = false)
        assertEquals(listOf("Before it", "Pinned long ago", "Today", "My answer"), engine.messages(peer).map { it.text })
        assertEquals("Pinned long ago", engine.locate(peer, target)?.text)
        assertEquals("Pinned long ago", engine.locate(peer, TaoMessageRef(null, "pinned-transport"))?.text)
        val reply = engine.locate(peer, TaoMessageRef("reply", null))!!
        assertEquals("pinned", engine.threadRoot(peer, reply)?.messageId)
        // Only "Today" arrived live: history counts nothing and notes nothing.
        assertEquals(1, engine.unreadCount(peer))
        assertEquals(0, engine.threadNoticeCount(peer))
    }

    @Test fun aMessageRefNamesAMessageByEitherId() {
        val withClientId = TaoMessage("client", peer, "x", 1, 1, false, "received", transportMessageId = "transport")
        val transportOnly = TaoMessage("transport-2", peer, "y", 1, 1, false, "received", transportMessageId = "transport-2")
        assertEquals(TaoMessageRef("client", "transport"), TaoMessageRef.of(withClientId))
        assertEquals(TaoMessageRef(null, "transport-2"), TaoMessageRef.of(transportOnly))
        assertTrue(TaoMessageRef("client", null).matches(withClientId))
        assertTrue(TaoMessageRef(null, "transport").matches(withClientId))
        assertTrue(TaoMessageRef("other", "transport-2").matches(transportOnly))
        assertFalse(TaoMessageRef("transport", null).matches(withClientId))
        assertFalse(TaoMessageRef(null, null).matches(withClientId))
    }

    @Test fun aRefusedMessageIsMarkedAndCanBeQueuedAgain() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("mine", peer, "Hi", 1, null, true, "pending"))
        engine.setStatus(peer, "mine", "failed")
        assertEquals("failed", engine.messages(peer).single().status)
        engine.setStatus(peer, "mine", "pending")
        engine.markSent(peer, "mine", "transport", 12)
        val sent = engine.messages(peer).single()
        assertEquals("sent", sent.status)
        assertEquals("transport", sent.transportMessageId)
        assertEquals(12L, sent.serverSequence)
    }

    @Test fun aButtonPressSpendsTheKeyboardOnce() {
        val engine = engine()
        engine.receive(envelope(bot), message("Pick\n:::[A] [B]", "keyboard"))
        assertTrue(engine.useButtons(bot, "keyboard"))
        assertFalse(engine.useButtons(bot, "keyboard"))
        assertTrue(engine.messages(bot).single().buttonsUsed)
    }

    @Test fun onlyAStrangersMessageAsksForTheirAccount() {
        val engine = engine()
        val grant = TaoWire.decode("""{"version":"v1","kind":"tao-silence-file-grant"}""")
        val text = TaoWire.decode(message("Hi", "c"))
        val read = TaoWire.decode(TaoWire.readReceipt(listOf("x")).toString())
        assertFalse(engine.needsDiscovery(envelope("vault"), grant))
        assertTrue(engine.needsDiscovery(envelope("stranger"), text))
        assertTrue(engine.needsDiscovery(envelope("stranger"), read))
        assertFalse(engine.needsDiscovery(envelope(peer), text))
        assertFalse(engine.needsDiscovery(envelope("stranger", delegatedBy = "stranger"), text))
        assertFalse(engine.needsDiscovery(envelope(me, me), text))
    }

    @Test fun inlineBytesLeaveMemoryOnceStored() {
        val engine = engine()
        val photo = TaoAttachment("image", "p.png", "image/png", data = "AAAA")
        val lazy = TaoAttachment("file", "f.bin", "application/octet-stream", blob = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 1))
        engine.receive(envelope(peer), JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "")
            .put("client_message_id", "photo").put("attachments", TaoAttachment.encode(listOf(photo, lazy))).toString())
        val persisted = engine.drainChanges().messages
        assertEquals("AAAA", persisted.single().attachments.first().data)
        engine.compact(persisted)
        val held = engine.messages(peer).single().attachments
        assertTrue(held.first().isStoredInline)
        assertEquals(lazy, held.last())
        assertTrue(engine.drainChanges().isEmpty)
    }

    @Test fun theRosterDropsAContactRemovedElsewhere() {
        val engine = engine()
        engine.receive(envelope(peer), message("Hi", "c1"))
        engine.drainChanges()
        engine.applyRoster(listOf(TaoContact(bot, "Bot renamed", "bot-key", "bot-sign", "bot")), removed = setOf(peer))
        assertNull(engine.contact(peer))
        assertTrue(engine.messages(peer).isEmpty())
        val changes = engine.drainChanges()
        assertEquals(listOf(peer), changes.removedContacts)
        assertEquals("Bot renamed", changes.contacts.single().displayName)
    }

    // Settings › Storage › Clear Local History: the messages and what points at them go; contacts and pins stay.
    @Test fun clearingHistoryKeepsContactsAndPinsAndLetsHistoryComeBack() {
        val engine = engine()
        engine.receive(envelope(peer, id = "root-transport", sequence = 1), message("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), message("Reply", "r1") { put("thread_root_id", "root") })
        engine.receive(envelope(bot, sequence = 3), message("Weather", "b1"))
        val delta = envelope(bot, id = "delta", sequence = 4)
        val deltaText = JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "s1")
            .put("state", "append").put("delta", "Hel").toString()
        engine.receive(delta, deltaText)
        engine.setChatPinned(peer, true)
        engine.markChatRead(bot)
        engine.drainChanges()
        assertEquals(4, engine.messageCount)
        assertEquals(2, engine.unreadCount(peer))
        assertEquals(1, engine.threadNoticeCount(peer))
        assertEquals("b1", engine.unreadBand(bot))
        assertTrue(engine.isTyping(bot))

        engine.clearHistory()
        assertEquals(0, engine.messageCount)
        assertTrue(engine.messages(peer).isEmpty() && engine.messages(bot).isEmpty())
        assertEquals(0, engine.unreadCount(peer))
        assertNull(engine.firstUnreadId(peer))
        assertNull(engine.unreadBand(bot))
        assertEquals(0, engine.threadNoticeCount(peer))
        assertFalse(engine.isTyping(bot))
        assertTrue(engine.isPinned(peer))
        assertEquals(listOf("Peer", "Bot", "Saved Messages"), engine.contacts.map { it.displayName })
        // Memory only: the store clears its own rows in the same block.
        assertTrue(engine.drainChanges().isEmpty)

        // What history still holds comes back as it was, the delta applied again.
        engine.receive(envelope(peer, id = "root-transport", sequence = 1), message("Root", "root"), live = false)
        engine.receive(delta, deltaText, live = false)
        assertEquals(listOf("Root"), engine.messages(peer).map { it.text })
        assertEquals("Hel", engine.messages(bot).single().text)
        assertEquals(0, engine.unreadCount(peer))
    }

    @Test fun aRefusedMessageSentAgainNamesTheFilesOfThatTry() {
        val engine = engine()
        val inline = TaoAttachment("file", "big.bin", "application/octet-stream", data = "AAAA")
        engine.addOutgoing(TaoMessage("m", peer, "", 1000, null, true, "failed", attachments = listOf(inline)))
        engine.compact(engine.messages(peer))
        engine.drainChanges()
        // The same bytes again: the row keeps them, and memory keeps only its marker.
        engine.requeue(peer, "m", listOf(inline))
        assertTrue(engine.messages(peer).single().attachments.single().isStoredInline)
        assertEquals("pending", engine.messages(peer).single().status)
        // Uploaded this time: the message names the file, and the store is told.
        engine.setStatus(peer, "m", "failed")
        val uploaded = inline.copy(data = "", blob = TaoBlobDescriptor("a".repeat(32), "k", "b".repeat(64), 3))
        engine.requeue(peer, "m", listOf(uploaded))
        assertEquals(listOf(uploaded), engine.messages(peer).single().attachments)
        assertEquals(listOf(uploaded), engine.drainChanges().messages.single().attachments)
    }
}
