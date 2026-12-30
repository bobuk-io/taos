package team.oranges.tao

import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * docs/client.md "Local store encryption" on Android: `tao.db` version 15 → 16 seals every content
 * column in one go — verified before the plaintext goes, and gone from the file afterwards — what
 * was there reads back the same, the conversion runs once and can run again over a half-sealed store,
 * a store under another key does not open, and the file-vault ledgers convert the same way.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoLocalStoreMigrationTest {
    private lateinit var context: Context
    private val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
    private val name = "tao-migration-test.db"
    private val contact = "peer-account"

    private val inline = TaoAttachment("image", "MARKER-inline-photo.jpg", "image/jpeg", data = TaoBlobCrypto.encode("MARKER-INLINE-BYTES".toByteArray()))
    private val messages = listOf(
        TaoMessage("m1", contact, "MARKER-text-one", 1_790_000_000_000, 1, false, "received", attachments = listOf(inline),
            forwardedFrom = TaoForwardOrigin("someone", "MARKER-forwarded-name"),
            replyTo = TaoReplyTo("m0", "someone", "MARKER-quoted-text", "image")),
        TaoMessage("m2", contact, "MARKER-card-comment", 1_790_000_001_000, 2, true, "sent",
            contactCard = TaoContactCard("card-account", "MARKER-card-name", "person", "sign-key", "enc-key")),
        TaoMessage("m3", contact, "MARKER-location-fallback", 1_790_000_002_000, 3, false, "received",
            location = TaoLocation(50.4501, 30.5241, 12.0, 1_790_000_002_000, "MARKER-place", "MARKER-address")),
        TaoMessage("m4", contact, "MARKER-secret-text", 1_790_000_003_000, 4, false, "received",
            secretRequest = TaoSecretRequest("request-1", "MARKER-secret-prompt", null)),
        TaoMessage("m5", contact, "MARKER-pending", 1_790_000_004_000, null, true, "pending")
    )
    private val outbox = TaoOutboxEntry("m5", contact, TaoOutboxEntry.MESSAGE, "{\"ciphertext\":\"opaque\"}", "{\"text\":\"MARKER-payload\"}", "MARKER-outbox-text")
    private val edit = TaoRetainedEdit(contact, "m1", false, "MARKER-edited-text", 1_790_000_005_000, 6, "edit-1")
    private val composer = TaoComposerState("MARKER-draft", "m2", "MARKER-pre-edit",
        listOf(TaoPickedFile(Uri.parse("file:///data/camera/photo.jpg"), "MARKER-staged.jpg", "image/jpeg")), replyToId = "m1")

    @Before fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        context.deleteDatabase(name)
    }

    @After fun tearDown() {
        context.deleteDatabase(name)
    }

    /** A version-15 store as the previous release left it: every column plain. */
    private fun seedVersion15(keepSealed: Set<String> = emptySet()) {
        TaoLocalStore(context, name, sealer).use { store ->
            store.commit(TaoChatChanges(messages = messages, edits = listOf(edit)), queued = listOf(outbox))
            store.saveComposers(mapOf(TaoComposerKey(contact) to composer))
        }
        raw { database ->
            for ((table, columns) in TaoLocalStore.SEALED_COLUMNS) {
                database.rawQuery("SELECT rowid, ${columns.joinToString()} FROM $table", null).use { rows ->
                    while (rows.moveToNext()) {
                        val values = android.content.ContentValues()
                        columns.forEachIndexed { index, column ->
                            if (rows.getType(index + 1) == Cursor.FIELD_TYPE_BLOB && "$table.$column" !in keepSealed) {
                                values.put(column, sealer.openColumn(table, column, rows.getBlob(index + 1)))
                            }
                        }
                        if (values.size() > 0) database.update(table, values, "rowid = ?", arrayOf(rows.getLong(0).toString()))
                    }
                }
            }
            database.version = 15
        }
    }

    private fun <T> raw(block: (SQLiteDatabase) -> T): T =
        SQLiteDatabase.openDatabase(context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE).use(block)

    /** Every value of a sealed column, by type: what the file holds. */
    private fun sealedTypes(): Map<String, Set<Int>> = raw { database ->
        TaoLocalStore.SEALED_COLUMNS.flatMap { (table, columns) ->
            columns.map { column ->
                val types: Set<Int> = database.rawQuery("SELECT $column FROM $table", null).use { rows ->
                    buildSet { while (rows.moveToNext()) add(rows.getType(0)) }
                }
                "$table.$column" to types
            }
        }.toMap()
    }

    private fun filesText(): String = listOf("", "-wal", "-journal").map { File(context.getDatabasePath(name).path + it) }
        .filter(File::exists).joinToString("\n") { String(it.readBytes(), Charsets.ISO_8859_1) }

    private fun assertReadsBack(store: TaoLocalStore) {
        assertEquals(messages.map { it.copy(sentAt = taoTimestampMillis(it.sentAt)) }, store.messages(contact))
        assertEquals(listOf(outbox), store.outbox())
        assertEquals(mapOf(TaoComposerKey(contact) to composer), store.composers())
        assertEquals(listOf(edit), store.loadChats().edits)
    }

    @Test fun version15IsSealedOnceAndReadsBackTheSame() {
        seedVersion15()
        assertTrue(sealedTypes().values.flatten().none { it == Cursor.FIELD_TYPE_BLOB })
        assertTrue(filesText().contains("MARKER-text-one"))

        var sealings = 0
        TaoLocalStore(context, name, sealer, onSealing = { sealings++ }).use { store ->
            store.writableDatabase
            assertEquals(1, sealings)
            assertReadsBack(store)
        }
        // Each value is sealed bytes now — or NULL — and the file keeps none of the plaintext it had.
        sealedTypes().forEach { (column, types) -> assertTrue("$column: $types", types.all { it == Cursor.FIELD_TYPE_BLOB || it == Cursor.FIELD_TYPE_NULL }) }
        assertTrue(sealedTypes().getValue("messages.text") == setOf(Cursor.FIELD_TYPE_BLOB))
        val text = filesText()
        assertFalse(Regex("MARKER-[a-z-]+").findAll(text).map { it.value }.toList().toString(), text.contains("MARKER-"))
        assertTrue("names and ids stay plain", text.contains("peer-account"))

        // Opened again: nothing more to convert.
        TaoLocalStore(context, name, sealer, onSealing = { sealings++ }).use { store ->
            assertReadsBack(store)
        }
        assertEquals(1, sealings)
    }

    @Test fun theConversionFinishesAHalfSealedStore() {
        seedVersion15(keepSealed = setOf("messages.text", "outbox.payload_json"))
        TaoLocalStore(context, name, sealer).use { store -> assertReadsBack(store) }
        assertFalse(filesText().contains("MARKER-"))
    }

    @Test fun whatIsWrittenNowIsSealed() {
        TaoLocalStore(context, name, sealer).use { store ->
            store.commit(TaoChatChanges(messages = messages, edits = listOf(edit)), queued = listOf(outbox))
            store.saveComposers(mapOf(TaoComposerKey(contact) to composer))
            assertReadsBack(store)
        }
        sealedTypes().forEach { (column, types) -> assertTrue("$column: $types", types.all { it == Cursor.FIELD_TYPE_BLOB || it == Cursor.FIELD_TYPE_NULL }) }
    }

    @Test fun aChatsPinsAndBannerAreKeptSealedAndGoWithTheirChatOrTheHistory() {
        val metadata = TaoChatMetadata(listOf(TaoPin("pin-1", TaoMessageRef("m1", null), 5), TaoPin("pin-2", TaoMessageRef("m2", "transport-2"), 6)),
            TaoBanner("MARKER-banner", "banner-1", 7))
        TaoLocalStore(context, name, sealer).use { store ->
            store.saveChatMetadata(contact, metadata)
            store.saveChatMetadata("other", TaoChatMetadata(metadata.pins))
        }
        assertFalse(filesText().contains("MARKER-"))
        assertFalse(filesText().contains("pin-1"))
        TaoLocalStore(context, name, sealer).use { store ->
            assertEquals(mapOf(contact to metadata, "other" to TaoChatMetadata(metadata.pins)), store.chatMetadata())
            store.saveChatMetadata("other", TaoChatMetadata())
            assertEquals(setOf(contact), store.chatMetadata().keys)
            store.commit(TaoChatChanges(removedContacts = listOf(contact)))
            assertTrue(store.chatMetadata().isEmpty())
            store.saveChatMetadata(contact, metadata)
            store.clearHistory()
            assertTrue(store.chatMetadata().isEmpty())
        }
    }

    @Test fun aStoreUnderAnotherKeyDoesNotOpen() {
        TaoLocalStore(context, name, sealer).use { store -> store.commit(TaoChatChanges(messages = messages)) }
        TaoLocalStore(context, name, TaoLocalSealer(TaoLocalSealer.randomKey())).use { store ->
            assertThrows(TaoLocalStoreUnreadable::class.java) { store.loadChats() }
        }
    }

    @Test fun aPlainLedgerIsSealedAndAForeignOneStartsOver() {
        val root = File(context.filesDir, "file-vault-test").apply { deleteRecursively(); mkdirs() }
        val file = taoVaultJournalFile(root, "https://taos.example", "account", "device", "vault")
        assertTrue(file.name.endsWith(".tsl"))
        val legacy = taoVaultLegacyFile(file)
        val grant = JSONObject().put("payload", JSONObject().put("attachment", JSONObject().put("filename", "MARKER-ledger.pdf")))
        legacy.writeText(JSONObject().put("pending", JSONObject().put("file-1", grant)).toString())

        assertEquals(listOf("file-1"), TaoFileVaultJournal(file, sealer).pendingIds)
        assertFalse(legacy.exists())
        assertTrue(file.exists())
        assertFalse(String(file.readBytes(), Charsets.ISO_8859_1).contains("MARKER-"))
        assertEquals(listOf("file-1"), TaoFileVaultJournal(file, sealer).pendingIds)

        // Sealed under a key this install no longer has: the queue starts over.
        assertTrue(TaoFileVaultJournal(file, TaoLocalSealer(TaoLocalSealer.randomKey())).pendingIds.isEmpty())
        assertFalse(file.exists())
        root.deleteRecursively()
    }
}
