package team.oranges.tao

import androidx.test.core.app.ApplicationProvider
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * docs/protocol.md "Reactions, Edits, Read Receipts, and Streaming" on the shared vectors
 * `Bot/tests/update_order_vectors.json`, through the chat engine itself: each case starts from a
 * message and ingests its updates as envelopes, in the order listed.
 */
class TaoUpdateOrderTest {
    private val vectors = JSONObject(File("../../../Bot/tests/update_order_vectors.json").readText())
    private val me = "me-account"
    private val bob = "bob-account"
    private val carol = "carol-account"

    private fun cases(section: String): List<JSONObject> = vectors.getJSONArray(section).let { a -> (0 until a.length()).map(a::getJSONObject) }
    private fun JSONObject.updates(): List<JSONObject> = getJSONArray("updates").let { a -> (0 until a.length()).map(a::getJSONObject) }
    private fun JSONObject.long(key: String): Long? = if (!has(key) || isNull(key)) null else getLong(key)

    private fun engine() = TaoChatEngine(me).apply {
        load(contacts = listOf(TaoContact(bob, "Bob", "bob-key", "bob-sign", "bot"), TaoWe.contact()), messages = emptyList())
    }

    private fun envelope(sender: String, id: String, sentAt: Long, chatId: String? = null, sequence: Long? = null) =
        RemoteEnvelope(id, sender, "device", me, sentAt, "nonce", "cipher", "sig", sequence, null, chatId)

    private fun TaoChatEngine.receive(envelope: RemoteEnvelope, payload: JSONObject, live: Boolean = true) =
        ingest(envelope, TaoWire.decode(payload.toString()), live)

    // MARK: The shared vectors

    @Test fun editsAreTheVectors() {
        for (case in cases("edits")) {
            val engine = engine()
            engine.receive(envelope(bob, "original-envelope", 500), TaoWire.messagePayload("original", "m"))
            for (update in case.updates()) {
                val payload = JSONObject().put("version", "v1").put("kind", TaoWire.EDIT).put("target_client_message_id", "m").put("text", update.getString("text"))
                update.long("edited_at")?.let { payload.put("edited_at", it) }
                engine.receive(envelope(bob, update.getString("message_id"), update.getLong("sent_at")), payload)
            }
            val message = engine.message(bob, "m")!!
            assertEquals(case.getString("name"), case.getString("text"), message.text)
            assertEquals(case.getString("name"), case.getBoolean("edited"), message.edited)
        }
    }

    @Test fun reactionsAreTheVectors() {
        for (case in cases("reactions")) {
            // In We, where several people react to one message.
            val engine = engine()
            engine.receive(envelope(carol, "original-envelope", 500, chatId = TaoWe.CHAT_ID), TaoWire.weMessagePayload("original", "m"))
            for (update in case.updates()) {
                val payload = TaoWire.reaction("m", update.getString("emoji"), update.getString("action") == "add", chat = TaoWe.CHAT_ID)
                payload.remove("reacted_at")
                update.long("reacted_at")?.let { payload.put("reacted_at", it) }
                engine.receive(envelope(update.getString("reactor"), update.getString("message_id"), update.getLong("sent_at"), chatId = TaoWe.CHAT_ID), payload)
            }
            val expected = case.getJSONObject("reactions").let { json ->
                json.keys().asSequence().associateWith { emoji -> json.getJSONArray(emoji).let { a -> (0 until a.length()).map(a::getString) } }
            }
            val shown = engine.message(TaoWe.CHAT_ID, "m")!!.reactions.mapValues { it.value.sorted() }
            assertEquals(case.getString("name"), expected, shown)
        }
    }

    @Test fun streamsAreTheVectors() {
        for (case in cases("streams")) {
            val engine = engine()
            engine.receive(envelope(bob, "anchor-envelope", 500), TaoWire.messagePayload("", "anchor").put("streaming", true))
            assertTrue(engine.message(bob, "anchor")!!.streaming)
            for (update in case.updates()) {
                val payload = JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "anchor")
                if (update.getString("state") == "done") {
                    payload.put("state", "done")
                    if (update.has("text")) payload.put("text", update.getString("text"))
                } else {
                    payload.put("state", "append").put("delta", update.getString("delta"))
                    update.long("seq")?.let { payload.put("seq", it) }
                }
                engine.receive(envelope(bob, update.getString("message_id"), 600), payload)
            }
            val message = engine.message(bob, "anchor")!!
            assertEquals(case.getString("name"), case.getString("text"), message.text)
            assertEquals(case.getString("name"), case.getBoolean("streaming"), message.streaming)
        }
    }

    // MARK: Around the vectors

    @Test fun theWireCarriesTheTimesAndTheSeq() {
        val reaction = TaoWire.decode(TaoWire.reaction("t", "🔥", add = false, now = 42).toString()) as TaoPayload.Update
        assertEquals(TaoUpdate.Reaction("t", "🔥", add = false, reactedAt = 42), reaction.update)
        val edit = TaoWire.decode(TaoWire.edit("t", "fixed", now = 43).toString()) as TaoPayload.Update
        assertEquals(TaoUpdate.Edit("t", "fixed", editedAt = 43), edit.update)
        val stream = JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "t").put("delta", "x")
        assertEquals(7L, ((TaoWire.decode(stream.put("seq", 7).toString()) as TaoPayload.Update).update as TaoUpdate.StreamDelta).seq)
        // A seq below 1, or not a whole number, is none: the delta applies as it arrives.
        assertNull(((TaoWire.decode(stream.put("seq", 0).toString()) as TaoPayload.Update).update as TaoUpdate.StreamDelta).seq)
        assertNull(((TaoWire.decode(stream.put("seq", "3").toString()) as TaoPayload.Update).update as TaoUpdate.StreamDelta).seq)
    }

    @Test fun keysCompareTimeFirstThenTheIdByteForByte() {
        assertTrue(TaoUpdateKey(2, "a") > TaoUpdateKey(1, "z"))
        assertTrue(TaoUpdateKey(1, "b") > TaoUpdateKey(1, "a"))
        assertTrue(TaoUpdateKey.of(1_790_000_000_000, 0, "a") > TaoUpdateKey.local(1_790_000_000_000))
        // An older sender's seconds are normalized to milliseconds, as everywhere else.
        assertEquals(TaoUpdateKey(1_790_000_000_000, "m"), TaoUpdateKey.of(null, 1_790_000_000, "m"))
        assertEquals(0, TaoUpdateKey(1, "a").compareTo(TaoUpdateKey(1, "a")))
        // Bytes, not UTF-16 units: "é" (0xC3 0xA9) sorts after "z" (0x7A), and "￿" (0xEF…) before "😀" (0xF0…).
        assertTrue(TaoUpdateKey(1, "é") > TaoUpdateKey(1, "z"))
        assertTrue(TaoUpdateKey(1, "😀") > TaoUpdateKey(1, "￿"))
    }

    @Test fun ourOwnEditAndReactionAreKeyedByTheTimeTheyAreSentWith() {
        val engine = engine()
        engine.receive(envelope(me, "mine-envelope", 500).copy(recipientAccountId = me), TaoWire.messagePayload("draft", "mine", syncRecipientAccountId = bob))
        engine.receive(envelope(bob, "theirs-envelope", 501), TaoWire.messagePayload("theirs", "theirs"))
        assertTrue(engine.editOwnMessage(bob, "mine", "edited here", editedAt = 2_000))
        // Another device's older edit loses; its newer one wins; the same time from another envelope wins over ours ("" sorts first).
        engine.receive(envelope(me, "older", 1_000).copy(recipientAccountId = me), TaoWire.edit("mine", "older", syncRecipientAccountId = bob, now = 1_500))
        assertEquals("edited here", engine.message(bob, "mine")!!.text)
        engine.receive(envelope(me, "same-time", 1_000).copy(recipientAccountId = me), TaoWire.edit("mine", "same time", syncRecipientAccountId = bob, now = 2_000))
        assertEquals("same time", engine.message(bob, "mine")!!.text)
        assertEquals(TaoUpdateKey.of(2_000, 1_000, "same-time"), engine.drainChanges().edits.single().updateKey)

        assertEquals(true, engine.toggleReaction(bob, "theirs", "👍", now = 5_000))
        // A replayed older remove of ours does not take it back; the copy of our own add changes nothing.
        engine.receive(envelope(me, "old-remove", 1_000).copy(recipientAccountId = me),
            TaoWire.reaction("theirs", "👍", add = false, syncRecipientAccountId = bob, now = 4_000))
        assertEquals(mapOf("👍" to setOf(me)), engine.message(bob, "theirs")!!.reactions)
        assertEquals(false, engine.toggleReaction(bob, "theirs", "👍", now = 6_000))
        assertTrue(engine.message(bob, "theirs")!!.reactions.isEmpty())
        assertEquals(TaoReactionMark(TaoUpdateKey.local(6_000), added = false), engine.message(bob, "theirs")!!.reactionMarks[taoReactionSlot(me, "👍")])
    }

    @Test fun streamOrderAndReactionMarksSurviveARestart() {
        val engine = engine()
        engine.receive(envelope(bob, "anchor-envelope", 500), TaoWire.messagePayload("", "anchor").put("streaming", true))
        fun delta(text: String, seq: Long) = JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "anchor")
            .put("delta", text).put("seq", seq)
        engine.receive(envelope(bob, "d1", 600), delta("A", 1))
        engine.receive(envelope(bob, "d3", 601), delta("C", 3))
        engine.receive(envelope(bob, "r1", 602), TaoWire.reaction("anchor", "👍", add = false, now = 9_000))
        val changes = engine.drainChanges()
        val restarted = TaoChatEngine(me).apply {
            load(listOf(TaoContact(bob, "Bob", "bob-key", "bob-sign", "bot")), changes.messages, deltas = changes.appliedDeltas)
        }
        assertEquals(TaoStreamOrder(2, mapOf(3L to "C")), restarted.message(bob, "anchor")!!.streamOrder)
        restarted.receive(envelope(bob, "d2", 603), delta("B", 2))
        assertEquals("ABC", restarted.message(bob, "anchor")!!.text)
        // The remove came first and stays a tombstone: an older add does nothing.
        restarted.receive(envelope(bob, "r0", 603), TaoWire.reaction("anchor", "👍", add = true, now = 8_000))
        assertTrue(restarted.message(bob, "anchor")!!.reactions.isEmpty())
        // The repeat of a delta from before the restart is dropped by its transport id.
        restarted.receive(envelope(bob, "d1", 600), delta("A", 1))
        assertEquals("ABC", restarted.message(bob, "anchor")!!.text)
    }

    // MARK: Deletes (docs/protocol.md "Deleting Messages")

    @Test fun aReplayedOriginalNeverBringsADeletedMessageBack() {
        for (chat in listOf(bob, TaoWe.CHAT_ID)) {
            val we = chat == TaoWe.CHAT_ID
            val engine = engine()
            val original = envelope(bob, "orig-$chat", 500, chatId = TaoWe.CHAT_ID.takeIf { we }, sequence = 1)
            val payload = if (we) TaoWire.weMessagePayload("Gone", "c1") else TaoWire.messagePayload("Gone", "c1")
            engine.receive(original, payload)
            engine.receive(envelope(bob, "tomb-$chat", 501, chatId = TaoWe.CHAT_ID.takeIf { we }, sequence = 2),
                TaoWire.delete(listOf("c1"), chat = TaoWe.CHAT_ID.takeIf { we }))
            assertNull(engine.message(chat, "c1"))
            // The very envelope again, live and from history, and after a restart from what the store keeps.
            assertEquals(TaoIngestResult.Dropped, engine.receive(original, payload))
            assertEquals(TaoIngestResult.Dropped, engine.receive(original, payload, live = false))
            val restarted = TaoChatEngine(me).apply {
                load(listOf(TaoContact(bob, "Bob", "bob-key", "bob-sign", "bot"), TaoWe.contact()), emptyList(), deletions = engine.drainChanges().deletions)
            }
            assertEquals(TaoIngestResult.Dropped, restarted.receive(original, payload, live = false))
            assertEquals(TaoIngestResult.Dropped, restarted.receive(original, payload))
            assertTrue(restarted.messages(chat).isEmpty())
        }
    }
}

/** The order state and the held group and We copies as the store keeps them (store version 23). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoUpdateOrderStoreTest {
    private val context = ApplicationProvider.getApplicationContext<android.content.Context>()
    private val name = "tao-update-order-test.db"
    private val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())

    @After fun tearDown() { context.deleteDatabase(name) }

    @Test fun marksStreamOrderAndHeldCopiesReadBack() {
        val message = TaoMessage("m1", "peer", "AB", 1_790_000_000_000, 1, false, "received", streaming = true,
            reactions = mapOf("👍" to setOf("anna")),
            reactionMarks = mapOf(taoReactionSlot("anna", "👍") to TaoReactionMark(TaoUpdateKey(10, "r-1"), true),
                taoReactionSlot("boris", "👍") to TaoReactionMark(TaoUpdateKey(11, ""), false)),
            streamOrder = TaoStreamOrder(3, mapOf(5L to "MARKER-waiting-delta")))
        val held = TaoHeldCopy("grp_0123456789012345678901",
            RemoteEnvelope("env-1", "boris", "phone", "anna", 1_800_000_000_000, "nonce", "cipher", "sig", 42, null, "grp_0123456789012345678901", "v2"),
            "{\"text\":\"MARKER-held-plaintext\"}", 1_800_000_000_500, live = true, isMessage = true)
        val shared = TaoSharedHold(listOf(held), listOf(TaoSharedNotice("env-0", "we", TaoSharedNotice.Kind.REMOVED, "boris", 40, 1_799_000_000_000)))
        TaoLocalStore(context, name, sealer).use { store ->
            store.commit(TaoChatChanges(messages = listOf(message), groups = TaoGroupChanges(shared = shared)))
            assertEquals(listOf(message), store.messages("peer"))
            assertEquals(shared, store.loadChats().sharedHold)
        }
        val text = listOf("", "-wal", "-journal").map { File(context.getDatabasePath(name).path + it) }.filter(File::exists)
            .joinToString("\n") { String(it.readBytes(), Charsets.ISO_8859_1) }
        assertFalse("the waiting delta and the held plaintext are sealed", text.contains("MARKER-"))
    }
}
