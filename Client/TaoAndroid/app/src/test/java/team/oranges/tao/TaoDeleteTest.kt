package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Deleting messages for both sides (docs/protocol.md "Deleting Messages", docs/client.md "Deleting Messages"). */
class TaoDeleteTest {
    private val me = "me-account"
    private val peer = "peer-account"
    private val other = "other-account"
    private val anna = "anna-account"
    private val boris = "boris-account"

    private fun engine(deletions: List<TaoDeletion> = emptyList()) = TaoChatEngine(me).apply {
        load(
            contacts = listOf(
                TaoContact(peer, "Peer", "peer-key", "peer-sign", "person"),
                TaoContact(other, "Other", "other-key", "other-sign", "person"),
                TaoContact(me, "Saved Messages", "me-key", "me-sign", "system"),
                TaoWe.contact()
            ),
            messages = emptyList(),
            deletions = deletions
        )
    }

    private var counter = 0
    private fun envelope(sender: String, recipient: String = me, sequence: Long? = null, chatId: String? = null, id: String = "env-${++counter}") =
        RemoteEnvelope(id, sender, "device", recipient, 1_800_000_000_000L + counter, "nonce", "cipher", "sig", sequence, null, chatId)

    private fun TaoChatEngine.receive(envelope: RemoteEnvelope, payload: JSONObject, live: Boolean = true) =
        ingest(envelope, TaoWire.decode(payload.toString()), live)

    private fun text(text: String, clientId: String) = TaoWire.messagePayload(text, clientId)

    // MARK: The wire

    @Test fun aTombstoneNamesItsTargetsAndOnlyInWeItsChat() {
        val tombstone = TaoWire.delete(listOf("c1", "c2"), now = 42)
        assertEquals(TaoWire.DELETE, tombstone.getString("kind"))
        assertEquals(listOf("c1", "c2"), tombstone.getJSONArray("target_client_message_ids").let { a -> (0 until a.length()).map(a::getString) })
        assertEquals(42L, tombstone.getLong("deleted_at"))
        assertFalse(tombstone.has("chat"))
        val decoded = TaoWire.decode(tombstone.toString()) as TaoPayload.Update
        assertEquals(TaoUpdate.Delete(listOf("c1", "c2")), decoded.update)
        assertNull(decoded.chat)
        val we = TaoWire.decode(TaoWire.delete(listOf("c1"), chat = TaoWe.CHAT_ID).toString()) as TaoPayload.Update
        assertEquals(TaoWe.CHAT_ID, we.chat)
        // None, or more than one tombstone may name, is no tombstone.
        assertEquals(TaoPayload.Ignored, TaoWire.decode(TaoWire.delete(emptyList()).toString()))
        assertEquals(TaoPayload.Ignored, TaoWire.decode(TaoWire.delete((0..500).map { "c$it" }).toString()))
    }

    @Test fun everyMessageEnvelopeCarriesItsDeletionKeyAndNothingElseDoes() {
        assertEquals(mapOf("client_message_id" to "c1"), TaoWire.deletionKeys(text("Hi", "c1")))
        assertEquals(mapOf("client_message_id" to "c1"), TaoWire.deletionKeys(TaoWire.selfSyncCopy(text("Hi", "c1"), peer, 4)))
        assertEquals(mapOf("client_message_id" to "w1"), TaoWire.deletionKeys(TaoWire.weMessagePayload("Hi", "w1")))
        // A reply also names its root, so the broker finds a deleted root's whole thread.
        assertEquals(mapOf("client_message_id" to "r1", "thread_root_id" to "root"),
            TaoWire.deletionKeys(TaoWire.messagePayload("Reply", "r1", threadRootId = "root")))
        assertEquals(mapOf("client_message_id" to "w2", "thread_root_id" to "root"),
            TaoWire.deletionKeys(TaoWire.weMessagePayload("Reply", "w2", threadRootId = "root")))
        assertEquals(mapOf("target_client_message_id" to "c1"), TaoWire.deletionKeys(TaoWire.reaction("c1", "👍", add = true)))
        assertEquals(mapOf("target_client_message_id" to "c1"), TaoWire.deletionKeys(TaoWire.edit("c1", "fixed")))
        assertEquals(mapOf("target_client_message_id" to "c1"), TaoWire.deletionKeys(JSONObject().put("version", "v1").put("kind", TaoWire.STREAM)
            .put("target_client_message_id", "c1").put("delta", "x").put("thread_root_id", "root")))
        // The tombstone itself stays on the broker, as do receipts, introductions and answers.
        assertTrue(TaoWire.deletionKeys(TaoWire.delete(listOf("c1"))).isEmpty())
        assertTrue(TaoWire.deletionKeys(TaoWire.readReceipt(listOf("c1"))).isEmpty())
        assertTrue(TaoWire.deletionKeys(TaoWire.iam("Me", null)).isEmpty())
        assertTrue(TaoWire.deletionKeys(TaoWire.secretResponse("r", "s")).isEmpty())
        // An id the broker would refuse is left out rather than refused with the message.
        assertTrue(TaoWire.deletionKeys(text("Hi", "not a key")).isEmpty())
        assertTrue(TaoWire.deletionKeys(text("Hi", "x".repeat(129))).isEmpty())
        assertEquals(mapOf("client_message_id" to "r1"), TaoWire.deletionKeys(TaoWire.messagePayload("Reply", "r1", threadRootId = "bad root")))

        val envelope = TaoWire.withDeletionKeys(JSONObject().put("message_id", "t1"), text("Hi", "c1"))
        assertEquals("c1", envelope.getString("client_message_id"))
        assertFalse(envelope.has("thread_root_id"))
        val reply = TaoWire.withDeletionKeys(JSONObject().put("message_id", "t3"), TaoWire.messagePayload("Reply", "r1", threadRootId = "root"))
        assertEquals("root", reply.getString("thread_root_id"))
        assertFalse(envelope.has("target_client_message_id"))
        val reaction = TaoWire.withDeletionKeys(JSONObject().put("message_id", "t2"), TaoWire.reaction("c1", "👍", add = true))
        assertEquals("c1", reaction.getString("target_client_message_id"))
        assertFalse(reaction.has("client_message_id"))
    }

    @Test fun theBrokersDeletionNamesTheChatTheIdsAndTheFiles() {
        val blob = TaoBlobDescriptor("0123456789abcdef0123456789abcdef", "a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2U", "a".repeat(64), 3)
        val withClientId = TaoMessage("c1", peer, "Hi", 1, 1, true, "sent", transportMessageId = "t1",
            attachments = listOf(TaoAttachment("file", "a.txt", "text/plain", blob = blob)))
        // An old message, named by its transport id only.
        val legacy = TaoMessage("t2", peer, "Old", 1, 2, false, "received", transportMessageId = "t2")
        val direct = taoDeleteRequest(peer, listOf(withClientId, legacy))
        assertEquals(peer, direct.getString("peer_account_id"))
        assertFalse(direct.has("chat_id"))
        assertEquals(listOf("c1"), direct.getJSONArray("client_message_ids").strings())
        assertEquals(listOf("t1", "t2"), direct.getJSONArray("message_ids").strings())
        assertEquals(listOf(blob.fileId), direct.getJSONArray("file_ids").strings())

        val we = taoDeleteRequest(TaoWe.CHAT_ID, listOf(TaoMessage("w1", TaoWe.CHAT_ID, "Hi", 1, 1, true, "sent", transportMessageId = "own-copy")))
        assertEquals(TaoWe.CHAT_ID, we.getString("chat_id"))
        assertFalse(we.has("peer_account_id"))
        assertFalse(we.has("file_ids"))
        assertEquals(listOf("own-copy"), we.getJSONArray("message_ids").strings())
        // Saved Messages is the chat with oneself; an id no broker takes is left out.
        val saved = taoDeleteRequest(me, listOf(TaoMessage("bad id", me, "x", 1, null, true, "sent", transportMessageId = "t3")))
        assertEquals(me, saved.getString("peer_account_id"))
        assertFalse(saved.has("client_message_ids"))
        assertEquals(listOf("t3"), saved.getJSONArray("message_ids").strings())
    }

    @Test fun anEditInWeGoesByOurOwnCopysTransportId() {
        val copies = JSONArray().put(JSONObject().put("message_id", "to-anna").put("recipient_account_id", anna))
            .put(JSONObject().put("message_id", "to-me").put("recipient_account_id", me))
        assertEquals("to-me", taoOutboxEnvelopeId(TaoOutboxEntry("e1", TaoWe.CHAT_ID, TaoOutboxEntry.WE_CONTROL, taoWeOutboxCopies(copies)), me))
        assertEquals("t9", taoOutboxEnvelopeId(TaoOutboxEntry("e2", peer, TaoOutboxEntry.CONTROL, JSONObject().put("message_id", "t9").toString()), me))
    }

    @Test fun deleteIsOfferedWhereTheSpecSays() {
        val mine = TaoMessage("c1", peer, "Hi", 1, 1, true, "sent")
        val theirs = mine.copy(outgoing = false, status = "received")
        assertTrue(taoCanDelete(theirs, "person", brokerDeletes = true, weMember = true))
        assertTrue(taoCanDelete(theirs, "system", brokerDeletes = true, weMember = false))
        assertFalse(taoCanDelete(mine, "person", brokerDeletes = false, weMember = true))
        // We: only one's own, and only while one is in it.
        assertTrue(taoCanDelete(mine.copy(contactId = TaoWe.CHAT_ID), TaoWe.KIND, brokerDeletes = true, weMember = true))
        assertFalse(taoCanDelete(theirs.copy(contactId = TaoWe.CHAT_ID), TaoWe.KIND, brokerDeletes = true, weMember = true))
        assertFalse(taoCanDelete(mine.copy(contactId = TaoWe.CHAT_ID), TaoWe.KIND, brokerDeletes = true, weMember = false))
        assertTrue(taoMessageMenuItems(theirs, canThread = false, inThread = false, aiGateway = false, canDelete = true) { false }.delete)
        assertFalse(taoMessageMenuItems(theirs, canThread = false, inThread = false, aiGateway = false) { false }.delete)
    }

    // MARK: Applying tombstones

    @Test fun aTombstoneRemovesEitherSidesMessageFromItsChatOnly() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 1), text("Theirs", "c1"))
        engine.addOutgoing(TaoMessage("c2", peer, "Mine", 1_800_000_000_100L, null, true, "sent", transportMessageId = "t2"))
        // The same id in another chat is not this chat's to delete.
        engine.receive(envelope(other, sequence = 2), text("Elsewhere", "c1"))
        engine.drainChanges()
        assertEquals(TaoIngestResult.Applied, engine.receive(envelope(peer, sequence = 3), TaoWire.delete(listOf("c1", "t2"))))
        assertTrue(engine.messages(peer).isEmpty())
        assertEquals(listOf("Elsewhere"), engine.messages(other).map { it.text })
        val changes = engine.drainChanges()
        assertEquals(setOf("c1", "c2"), changes.removedMessages.map { it.messageId }.toSet())
        assertTrue(changes.deletions.contains(TaoDeletion(peer, "c1")))
        assertTrue(changes.deletions.contains(TaoDeletion(peer, "c2")))
        assertTrue(changes.deletions.contains(TaoDeletion(peer, "t2")))
        assertFalse(changes.messages.any { it.contactId == peer })
    }

    @Test fun nothingDeletedComesBackFromHistoryOrALateChange() {
        val engine = engine()
        val original = envelope(peer, sequence = 1, id = "t1")
        engine.receive(original, text("Gone", "c1"))
        engine.receive(envelope(peer, sequence = 2), TaoWire.delete(listOf("c1")))
        // History replays the original, and changes to it arrive late.
        assertEquals(TaoIngestResult.Dropped, engine.receive(original, text("Gone", "c1"), live = false))
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(peer, id = "t1"), JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE)
            .put("text", "Gone")))
        engine.receive(envelope(peer), TaoWire.reaction("c1", "👍", add = true))
        engine.receive(envelope(peer), TaoWire.edit("c1", "Back?"))
        engine.receive(envelope(peer), JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "c1")
            .put("delta", "again"))
        assertTrue(engine.messages(peer).isEmpty())
        assertTrue(engine.drainChanges().edits.isEmpty())
    }

    @Test fun aTombstoneForAMessageNeverHereIsRememberedAllTheSame() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 5), TaoWire.delete(listOf("c1")), live = false)
        val remembered = engine.drainChanges().deletions
        assertEquals(listOf(TaoDeletion(peer, "c1")), remembered)
        // A slow inbox brings it now, and it stays away — here and after a restart.
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(peer, sequence = 1), text("Late", "c1")))
        val restarted = engine(remembered)
        assertEquals(TaoIngestResult.Dropped, restarted.receive(envelope(peer, sequence = 1), text("Late", "c1"), live = false))
        assertTrue(restarted.messages(peer).isEmpty())
    }

    @Test fun aTombstoneFromAStrangerAddsNobody() {
        val engine = engine()
        val tombstone = TaoWire.decode(TaoWire.delete(listOf("c1")).toString())
        assertFalse(engine.needsDiscovery(envelope("stranger"), tombstone))
        assertTrue(engine.needsDiscovery(envelope("stranger"), TaoWire.decode(text("Hi", "c2").toString())))
    }

    @Test fun ourOtherDevicesTombstoneDeletesInTheChatItNames() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 1), text("Theirs", "c1"))
        engine.receive(envelope(me, me, sequence = 2), TaoWire.delete(listOf("c1"), syncRecipientAccountId = peer))
        assertTrue(engine.messages(peer).isEmpty())
        // Saved Messages: the copy names our own account.
        engine.receive(envelope(me, me, sequence = 3), TaoWire.messagePayload("Note", "s1", syncRecipientAccountId = me))
        assertEquals(1, engine.messages(me).size)
        engine.receive(envelope(me, me, sequence = 4), TaoWire.delete(listOf("s1"), syncRecipientAccountId = me))
        assertTrue(engine.messages(me).isEmpty())
        // A copy that names no chat deletes nothing.
        engine.receive(envelope(peer, sequence = 5), text("Kept", "c3"))
        engine.receive(envelope(me, me, sequence = 6), TaoWire.delete(listOf("c3")))
        assertEquals(listOf("Kept"), engine.messages(peer).map { it.text })
    }

    @Test fun inWeOnlyTheAuthorDeletes() {
        val engine = engine()
        fun weCopy(sender: String, clientId: String, sequence: Long) =
            engine.receive(envelope(sender, sequence = sequence, chatId = TaoWe.CHAT_ID), TaoWire.weMessagePayload("Hi from $sender", clientId))
        weCopy(anna, "w1", 1)
        weCopy(boris, "w2", 2)
        engine.receive(envelope(me, me, sequence = 3, chatId = TaoWe.CHAT_ID), TaoWire.weMessagePayload("Mine", "w3"))
        // Boris names Anna's message and his own; only his goes.
        engine.receive(envelope(boris, sequence = 4, chatId = TaoWe.CHAT_ID), TaoWire.delete(listOf("w1", "w2"), chat = TaoWe.CHAT_ID))
        assertEquals(listOf("w1", "w3"), engine.messages(TaoWe.CHAT_ID).map { it.messageId })
        // A We tombstone the broker did not mark as We is dropped, like any copy whose markers disagree.
        engine.receive(envelope(anna, sequence = 5), TaoWire.delete(listOf("w1"), chat = TaoWe.CHAT_ID))
        assertEquals(2, engine.messages(TaoWe.CHAT_ID).size)
        // Our own, from another device.
        engine.receive(envelope(me, me, sequence = 6, chatId = TaoWe.CHAT_ID), TaoWire.delete(listOf("w3"), chat = TaoWe.CHAT_ID))
        assertEquals(listOf("w1"), engine.messages(TaoWe.CHAT_ID).map { it.messageId })
        // Remembered with its author: Boris's deletion of "w1" keeps nothing of Anna's away.
        assertTrue(engine.isDeleted(TaoWe.CHAT_ID, "w2", boris))
        assertFalse(engine.isDeleted(TaoWe.CHAT_ID, "w1", anna))
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(boris, sequence = 2, chatId = TaoWe.CHAT_ID),
            TaoWire.weMessagePayload("Hi from boris", "w2"), live = false))
    }

    @Test fun deletingHereTakesOnlyOurOwnInWe() {
        val engine = engine()
        engine.receive(envelope(anna, sequence = 1, chatId = TaoWe.CHAT_ID), TaoWire.weMessagePayload("Anna's", "w1"))
        engine.receive(envelope(me, me, sequence = 2, chatId = TaoWe.CHAT_ID), TaoWire.weMessagePayload("Mine", "w2"))
        assertTrue(engine.deleteMessages(TaoWe.CHAT_ID, listOf("w1")).isEmpty())
        assertEquals(listOf("w2"), engine.deleteMessages(TaoWe.CHAT_ID, listOf("w2")).map { it.messageId })
        assertEquals(listOf("w1"), engine.messages(TaoWe.CHAT_ID).map { it.messageId })
        assertTrue(engine.isDeleted(TaoWe.CHAT_ID, "w2", me))
        // In a direct chat either side's goes.
        engine.receive(envelope(peer, sequence = 3), text("Theirs", "c1"))
        assertEquals(listOf("c1"), engine.deleteMessages(peer, listOf("c1")).map { it.messageId })
        assertTrue(engine.isDeleted(peer, "c1"))
    }

    @Test fun aDeletedUnreadMessageLeavesTheCountAndTheBand() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 1), text("One", "c1"))
        engine.receive(envelope(peer, sequence = 2), text("Two", "c2"))
        assertEquals(2, engine.unreadCount(peer))
        assertEquals("c1", engine.firstUnreadId(peer))
        engine.receive(envelope(peer, sequence = 3), TaoWire.delete(listOf("c1")))
        assertEquals(1, engine.unreadCount(peer))
        assertEquals("c2", engine.firstUnreadId(peer))
        engine.receive(envelope(peer, sequence = 4), TaoWire.delete(listOf("c2")))
        assertEquals(0, engine.unreadCount(peer))
        assertNull(engine.firstUnreadId(peer))
        // The band of a chat being read moves to the next message.
        engine.receive(envelope(peer, sequence = 5), text("Three", "c3"))
        engine.receive(envelope(peer, sequence = 6), text("Four", "c4"))
        engine.markChatRead(peer)
        assertEquals("c3", engine.unreadBand(peer))
        engine.receive(envelope(peer, sequence = 7), TaoWire.delete(listOf("c3")))
        assertEquals("c4", engine.unreadBand(peer))
    }

    // MARK: A thread goes with its root

    @Test fun aDeletedRootTakesItsWholeThreadWhoeverWroteTheReplies() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 1, id = "root-t"), text("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), TaoWire.messagePayload("Their reply", "r1", threadRootId = "root"))
        // Our reply names the root by its transport id: it is in the thread all the same.
        engine.addOutgoing(TaoMessage("r2", peer, "My reply", 1_800_000_000_500L, 3, true, "sent", transportMessageId = "r2-t", threadRootId = "root-t"))
        engine.receive(envelope(peer, sequence = 4), text("Elsewhere", "other"))
        engine.drainChanges()
        engine.receive(envelope(peer, sequence = 5), TaoWire.delete(listOf("root")))
        assertEquals(listOf("other"), engine.allMessages(peer).map { it.messageId })
        assertEquals(setOf("root", "r1", "r2"), engine.drainChanges().removedMessages.map { it.messageId }.toSet())
        // A reply that comes later — a slow inbox, history — is dropped with it, ours from another device too.
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(peer, sequence = 6), TaoWire.messagePayload("Late", "r3", threadRootId = "root")))
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(me, me, sequence = 7),
            TaoWire.messagePayload("Late too", "r4", threadRootId = "root", syncRecipientAccountId = peer), live = false))
        assertEquals(listOf("other"), engine.allMessages(peer).map { it.messageId })
    }

    @Test fun deletingAReplyTakesThatReplyOnly() {
        val engine = engine()
        engine.receive(envelope(peer, sequence = 1, id = "root-t"), text("Root", "root"))
        engine.receive(envelope(peer, sequence = 2), TaoWire.messagePayload("Reply", "r1", threadRootId = "root"))
        engine.receive(envelope(peer, sequence = 3), TaoWire.messagePayload("Reply 2", "r2", threadRootId = "root"))
        engine.receive(envelope(peer, sequence = 4), TaoWire.delete(listOf("r1")))
        assertEquals(listOf("root", "r2"), engine.allMessages(peer).map { it.messageId })
        assertEquals(1, engine.replyCount(peer, "root"))
        // Later replies to a root still here are welcome.
        engine.receive(envelope(peer, sequence = 5), TaoWire.messagePayload("Reply 3", "r3", threadRootId = "root"))
        assertEquals(2, engine.replyCount(peer, "root"))
    }

    @Test fun deletingOurRootHereReturnsTheThreadForTheTombstone() {
        val engine = engine()
        engine.addOutgoing(TaoMessage("root", peer, "Mine", 1_800_000_000_000L, 1, true, "sent", transportMessageId = "root-t"))
        engine.receive(envelope(peer, sequence = 2), TaoWire.messagePayload("Reply", "r1", threadRootId = "root"))
        assertEquals(listOf("root", "r1"), engine.deleteMessages(peer, listOf("root")).map { it.messageId })
        assertTrue(engine.allMessages(peer).isEmpty())
    }

    @Test fun inWeTheRootsAuthorTakesEveryonesReplies() {
        val engine = engine()
        fun we(sender: String, payload: JSONObject, sequence: Long) =
            engine.receive(envelope(sender, recipient = me, sequence = sequence, chatId = TaoWe.CHAT_ID), payload)
        we(anna, TaoWire.weMessagePayload("Anna's root", "root"), 1)
        we(boris, TaoWire.weMessagePayload("Boris replies", "b1", threadRootId = "root"), 2)
        we(me, TaoWire.weMessagePayload("I reply", "m1", threadRootId = "root"), 3)
        // Boris cannot take Anna's thread.
        we(boris, TaoWire.delete(listOf("root"), chat = TaoWe.CHAT_ID), 4)
        assertEquals(listOf("root", "b1", "m1"), engine.allMessages(TaoWe.CHAT_ID).map { it.messageId })
        // A reply to her root still comes in after Boris named it.
        we(boris, TaoWire.weMessagePayload("Still here", "b2", threadRootId = "root"), 5)
        assertEquals(3, engine.replyCount(TaoWe.CHAT_ID, "root"))
        // Anna can, with everyone's replies; later ones are dropped.
        we(anna, TaoWire.delete(listOf("root"), chat = TaoWe.CHAT_ID), 6)
        assertTrue(engine.allMessages(TaoWe.CHAT_ID).isEmpty())
        assertEquals(TaoIngestResult.Dropped, we(boris, TaoWire.weMessagePayload("Too late", "b3", threadRootId = "root"), 7))
        assertTrue(engine.isDeleted(TaoWe.CHAT_ID, "b1", boris))
        // Our own copy of a reply that went: dropped too.
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(me, me, sequence = 3, chatId = TaoWe.CHAT_ID),
            TaoWire.weMessagePayload("I reply", "m1", threadRootId = "root"), live = false))
    }

    @Test fun theBrokerIsAskedInWeOnlyForOurOwn() {
        val ours = TaoMessage("root", TaoWe.CHAT_ID, "Mine", 1, 1, true, "sent", transportMessageId = "root-t")
        val theirs = TaoMessage("b1", TaoWe.CHAT_ID, "Reply", 2, 2, false, "received", transportMessageId = "b1-t", threadRootId = "root", authorId = boris)
        val request = taoDeleteRequest(TaoWe.CHAT_ID, listOf(ours, theirs))
        assertEquals(listOf("root"), request.getJSONArray("client_message_ids").strings())
        assertEquals(listOf("root-t"), request.getJSONArray("message_ids").strings())
        // Only someone else's: nothing to ask, the thread goes with the root.
        assertEquals(1, taoDeleteRequest(TaoWe.CHAT_ID, listOf(theirs)).length())
        // In a direct chat every message is the broker's to delete.
        assertEquals(listOf("root", "b1"), taoDeleteRequest(peer, listOf(ours.copy(contactId = peer), theirs.copy(contactId = peer)))
            .getJSONArray("client_message_ids").strings())
    }

    private fun JSONArray.strings() = (0 until length()).map(::getString)
}
