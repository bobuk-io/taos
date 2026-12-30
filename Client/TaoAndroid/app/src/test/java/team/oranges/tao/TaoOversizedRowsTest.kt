package team.oranges.tao

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * SQLite hands rows over through a 2 MB window, and one that does not fit throws. A row that large —
 * a file put inside its message, an avatar as the broker stores it — reads back like any other, so
 * neither the outbox nor the launch stops at it (docs/client.md "Local Snapshots").
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoOversizedRowsTest {
    private lateinit var context: Context
    private val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
    private val name = "tao-oversized-test.db"
    private val contact = "peer-account"

    @Before fun setUp() { context = ApplicationProvider.getApplicationContext(); context.deleteDatabase(name) }
    @After fun tearDown() { context.deleteDatabase(name) }

    private fun open() = TaoLocalStore(context, name, sealer)
    /** Text no shorter than `size` bytes, with characters of two bytes, so a chunk boundary may cut one. */
    private fun text(size: Int, seed: Int = 0) = buildString { var n = seed; while (length < size) { append("${n++}é|") } }

    @Test fun anOversizedOutboxRowReadsBackAndHoldsNothingBack() {
        val large = TaoOutboxEntry("m1", contact, TaoOutboxEntry.MESSAGE, JSONObject().put("ciphertext", text(3_000_000)).toString(),
            JSONObject().put("text", text(2_500_000, 7)).toString(), "caption")
        val small = TaoOutboxEntry("m2", contact, TaoOutboxEntry.MESSAGE, "{}", "{}", "after it")
        open().use { it.commit(TaoChatChanges(), queued = listOf(large, small)) }
        open().use { store -> assertEquals(listOf(large, small), store.outbox()) }
    }

    @Test fun anOversizedMessageReadsBack() {
        val inline = TaoAttachment("image", "photo.jpg", "image/jpeg", data = TaoBlobCrypto.encode(ByteArray(3_000_000) { (it * 31).toByte() }))
        val message = TaoMessage("m1", contact, "caption", 1_790_000_000_000, null, true, "pending", attachments = listOf(inline))
        open().use { it.commit(TaoChatChanges(messages = listOf(message))) }
        open().use { store ->
            assertEquals(listOf("m1"), store.loadChats().messages.map { it.messageId })
            assertEquals(listOf(inline), store.attachments(contact, "m1"))
        }
    }

    /** The queue is walked by its heads, one envelope in memory at a time ([TaoRepository]'s flush). */
    @Test fun theOutboxIsReadEntryByEntry() {
        val large = TaoOutboxEntry("m1", contact, TaoOutboxEntry.MESSAGE, text(3_000_000), null, "caption")
        val small = TaoOutboxEntry("m2", "other", TaoOutboxEntry.DIRECT, "{}")
        open().use { store ->
            store.commit(TaoChatChanges(), queued = listOf(large, small))
            assertEquals(listOf(TaoOutboxHead("m1", contact), TaoOutboxHead("m2", "other")), store.outboxHeads())
            assertEquals(large, store.outboxEntry("m1"))
            store.commit(TaoChatChanges(), sent = listOf("m1"))
            assertNull(store.outboxEntry("m1"))
            assertEquals(listOf(small), store.outbox())
        }
    }

    @Test fun anAvatarAsLargeAsTheBrokerTakesReadsBack() {
        val avatar = TaoAttachment("image", "avatar.png", "image/png", data = TaoBlobCrypto.encode(ByteArray(4 * 1024 * 1024) { (it * 7).toByte() }))
        val people = listOf(TaoContact("a", "Ann", "enc", "sign", "person", avatar = avatar), TaoContact("b", "Bob", "enc", "sign", "person"))
        open().use { it.commit(TaoChatChanges(contacts = people)) }
        open().use { store -> assertEquals(people, store.contacts()) }
    }

    @Test fun aPastedDraftOfMegabytesReadsBack() {
        val composer = TaoComposerState(text(3_000_000), staged = listOf(TaoPickedFile(Uri.parse("file:///kept/1.sealed"), "voice.m4a", "audio/mp4", recording = true)))
        open().use { it.saveComposers(mapOf(TaoComposerKey(contact) to composer)) }
        open().use { store -> assertEquals(mapOf(TaoComposerKey(contact) to composer), store.composers()) }
    }

    /** A store from before the sealing holds plain text: a chunk may end inside a character, and the update must still get through it. */
    @Test fun anOversizedPlainRowSurvivesTheUpdateThatSealsIt() {
        val message = TaoMessage("m1", contact, "short", 1_790_000_000_000, null, true, "pending")
        open().use { it.commit(TaoChatChanges(messages = listOf(message)), queued = listOf(TaoOutboxEntry("m1", contact, TaoOutboxEntry.MESSAGE, "{}", "{}", "short"))) }
        val large = text(2_500_001)
        SQLiteDatabase.openDatabase(context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE).use { database ->
            database.execSQL("UPDATE messages SET text = ?", arrayOf(large))
            database.execSQL("UPDATE outbox SET payload_json = ?", arrayOf(large))
            database.version = 15
        }
        open().use { store ->
            assertEquals(large, store.loadChats().messages.single().text)
            assertEquals(large, store.outbox().single().payloadJson)
        }
    }
}
