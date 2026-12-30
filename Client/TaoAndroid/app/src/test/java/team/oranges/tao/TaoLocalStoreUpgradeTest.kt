package team.oranges.tao

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * A store of every version there was opens with this build: what it held reads back, and its tables end up with the
 * columns of a store made new. [STEPS] is what each version's own build ran, kept here as it was then — never edited
 * to follow [TaoLocalStore] — so a migration that forgets a table or a column fails for the versions it breaks.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoLocalStoreUpgradeTest {
    private lateinit var context: Context
    private val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
    private val name = "tao-upgrade-test.db"

    @Before fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        listOf(name, "fresh-$name").forEach { context.deleteDatabase(it) }
    }

    @After fun tearDown() = setUp()

    private fun seed(version: Int, steps: List<String>) {
        val path = context.getDatabasePath(name).apply { parentFile?.mkdirs() }
        SQLiteDatabase.openOrCreateDatabase(path, null).use { old ->
            steps.forEach(old::execSQL)
            fun ContentValues.content(table: String, column: String, value: String) =
                if (version >= 16) put(column, sealer.sealColumn(table, column, value)) else put(column, value)
            old.insertOrThrow("contacts", null, ContentValues().apply {
                put("account_id", "peer"); put("display_name", "Peer"); put("encryption_public_key", "e"); put("signing_public_key", "s"); put("kind", "person")
            })
            old.insertOrThrow("messages", null, ContentValues().apply {
                put("message_id", "m1"); put("contact_id", "peer"); content("messages", "text", "Hello"); put("sent_at", 1_790_000_000_000)
                put("outgoing", 0); put("status", "received")
                if (version >= 2) put("server_sequence", 7)
                // The columns' plain default '[]' is what an older row without files holds; a sealed store wrote it sealed.
                if (version >= 16) listOf("attachments_json", "attachment_metadata_json").forEach { content("messages", it, "[]") }
            })
            old.insertOrThrow("outbox", null, ContentValues().apply {
                put("message_id", "o1"); put("contact_id", "peer"); content("outbox", "text", "Waiting"); put("envelope_json", "{}")
            })
            if (version >= 5) old.insertOrThrow("retained_message_edits", null, ContentValues().apply {
                put("contact_id", "peer"); put("target_message_id", "elsewhere"); put("outgoing", 0); content("retained_message_edits", "text", "Edited")
                put("sent_at", 1_790_000_000_000); put("control_id", "c1")
            })
            if (version >= 7) old.insertOrThrow("composers", null, ContentValues().apply {
                put("contact_id", "peer"); content("composers", "text", "Draft")
            })
            old.version = version
        }
    }

    private fun columns(database: SQLiteDatabase): Map<String, Set<String>> {
        val tables = database.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'android_metadata'", null)
            .use { rows -> buildList { while (rows.moveToNext()) add(rows.getString(0)) } }
        return tables.associateWith { table ->
            database.rawQuery("PRAGMA table_info($table)", null).use { rows ->
                // Name, type, NOT NULL, default, primary key: all but the order, which ALTER TABLE cannot keep.
                buildSet { while (rows.moveToNext()) add((1..5).joinToString("|") { rows.getString(it) ?: "" }) }
            }
        }
    }

    private fun assertOpens(label: String, version: Int, leftovers: Map<String, Set<String>> = emptyMap()) {
        val fresh = TaoLocalStore(context, "fresh-$name", sealer).use { columns(it.writableDatabase) }
        TaoLocalStore(context, name, sealer).use { store ->
            val upgraded = columns(store.writableDatabase)
            assertEquals(label, fresh.keys, upgraded.keys)
            fresh.forEach { (table, expected) -> assertEquals("$label: $table", expected + leftovers[table].orEmpty(), upgraded[table]) }

            val chats = store.loadChats()
            assertEquals(label, "Peer", chats.contacts.single().displayName)
            val message = chats.messages.single()
            assertEquals(label, "Hello", message.text)
            assertEquals(label, if (version >= 2) 7L else null, message.serverSequence)
            assertEquals(label, "Waiting", store.outbox().single().text)
            assertEquals(label, if (version >= 5) listOf("Edited") else emptyList<String>(), chats.edits.map { it.text })
            assertEquals(label, if (version >= 7) "Draft" else null, store.composers()[TaoComposerKey("peer")]?.text)

            // And it takes everything this build writes.
            store.commit(TaoChatChanges(messages = listOf(message.copy(messageId = "m2", location = TaoLocation(50.0, 30.0, null, 1_790_000_000_000, "Place", null), noLinkPreview = true,
                call = TaoCallRecord("c1", "video", "answered", 204_000), callSummary = TaoCallSummary("c1", 204_000, listOf("m1"))))))
            assertEquals(label, listOf(null, TaoCallSummary("c1", 204_000, listOf("m1"))), listOf("m1", "m2").map { id -> store.messages("peer").single { it.messageId == id }.callSummary })
            assertEquals(label, listOf(false, true), listOf("m1", "m2").map { id -> store.messages("peer").single { it.messageId == id }.noLinkPreview })
            assertEquals(label, listOf(null, TaoCallRecord("c1", "video", "answered", 204_000)), listOf("m1", "m2").map { id -> store.messages("peer").single { it.messageId == id }.call })
            assertEquals(label, "Place", store.messages("peer").single { it.messageId == "m2" }.location?.title)
        }
    }

    @Test fun aStoreOfEveryVersionOpensWhole() {
        for (version in STEPS.keys) {
            setUp()
            seed(version, STEPS.filterKeys { it <= version }.values.flatten())
            assertOpens("version $version", version)
        }
        assertEquals((1..27).toList(), STEPS.keys.toList())
    }

    /** The builds of 27 October 2026 that numbered another step 12: their stores had no `location_json` and were never given one. */
    @Test fun aStoreOfTheOtherVersion12GetsItsLocations() {
        val other = listOf("ALTER TABLE deleted_messages ADD COLUMN sent_at INTEGER", "ALTER TABLE deleted_messages ADD COLUMN server_sequence INTEGER")
        val leftovers = mapOf("deleted_messages" to setOf("sent_at|INTEGER|0||0", "server_sequence|INTEGER|0||0"))
        // As that build left it, and as every later build before the repair did.
        for (version in listOf(12) + (13..23)) {
            setUp()
            seed(version, STEPS.filterKeys { it < 12 }.values.flatten() + other + STEPS.filterKeys { it in 13..version }.values.flatten())
            assertOpens("the other 12, at $version", version, leftovers)
        }
    }

    @Test fun anEditKeptBesideItsMessageMovesIntoTheRow() {
        seed(5, STEPS.filterKeys { it <= 5 }.values.flatten())
        SQLiteDatabase.openDatabase(context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE).use {
            it.execSQL("UPDATE retained_message_edits SET target_message_id = 'm1'")
        }
        TaoLocalStore(context, name, sealer).use { store ->
            val message = store.messages("peer").single()
            assertEquals("Edited", message.text)
            assertTrue(message.edited)
        }
    }

    private companion object {
        /** What each version's build added. Versions 1 and 4 are only known from the steps that lead out of them. */
        val STEPS: Map<Int, List<String>> = linkedMapOf(
            1 to listOf(
                """CREATE TABLE contacts (account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT NOT NULL, encryption_public_key TEXT NOT NULL,
                    signing_public_key TEXT NOT NULL, kind TEXT NOT NULL)""",
                """CREATE TABLE messages (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, sent_at INTEGER NOT NULL,
                    outgoing INTEGER NOT NULL, status TEXT NOT NULL)""",
                """CREATE TABLE outbox (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, envelope_json TEXT NOT NULL,
                    self_sync INTEGER NOT NULL DEFAULT 0)"""),
            2 to listOf("ALTER TABLE messages ADD COLUMN server_sequence INTEGER"),
            3 to listOf("ALTER TABLE messages ADD COLUMN origin_surface TEXT", "ALTER TABLE messages ADD COLUMN origin_label TEXT"),
            4 to listOf("ALTER TABLE messages ADD COLUMN attachments_json TEXT NOT NULL DEFAULT '[]'", "ALTER TABLE outbox ADD COLUMN payload_json TEXT"),
            5 to listOf("ALTER TABLE messages ADD COLUMN attachment_metadata_json TEXT NOT NULL DEFAULT '[]'",
                """CREATE TABLE retained_message_edits (contact_id TEXT NOT NULL, target_message_id TEXT NOT NULL, outgoing INTEGER NOT NULL,
                    text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, control_id TEXT NOT NULL,
                    PRIMARY KEY(contact_id, target_message_id, outgoing))"""),
            6 to listOf("ALTER TABLE contacts ADD COLUMN avatar_json TEXT", "ALTER TABLE contacts ADD COLUMN iam_sent INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE messages ADD COLUMN transport_message_id TEXT", "ALTER TABLE messages ADD COLUMN thread_root_id TEXT",
                "ALTER TABLE messages ADD COLUMN reactions_json TEXT NOT NULL DEFAULT '{}'", "ALTER TABLE messages ADD COLUMN read_by_json TEXT NOT NULL DEFAULT '[]'",
                "ALTER TABLE messages ADD COLUMN edited INTEGER NOT NULL DEFAULT 0", "ALTER TABLE messages ADD COLUMN streaming INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE messages ADD COLUMN stream_position_json TEXT", "ALTER TABLE messages ADD COLUMN secret_request_json TEXT",
                "ALTER TABLE messages ADD COLUMN forwarded_from_json TEXT", "ALTER TABLE messages ADD COLUMN buttons_used INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE outbox ADD COLUMN role TEXT",
                "CREATE TABLE chat_state (contact_id TEXT PRIMARY KEY NOT NULL, unread INTEGER NOT NULL, first_unread TEXT)",
                "CREATE TABLE applied_deltas (envelope_id TEXT PRIMARY KEY NOT NULL)",
                "CREATE TABLE answered_secrets (request_id TEXT PRIMARY KEY NOT NULL)"),
            7 to listOf("ALTER TABLE chat_state ADD COLUMN pinned_at INTEGER",
                """CREATE TABLE composers (contact_id TEXT NOT NULL, thread_root_id TEXT NOT NULL DEFAULT '', text TEXT NOT NULL,
                    editing_id TEXT, pre_edit_text TEXT, staged_json TEXT, PRIMARY KEY(contact_id, thread_root_id))"""),
            8 to listOf("""CREATE TABLE thread_notices (contact_id TEXT NOT NULL, root_id TEXT NOT NULL, count INTEGER NOT NULL,
                    latest_reply_id TEXT NOT NULL, PRIMARY KEY(contact_id, root_id))"""),
            9 to listOf("ALTER TABLE contacts ADD COLUMN avatar_video_json TEXT"),
            10 to listOf("ALTER TABLE messages ADD COLUMN author_id TEXT",
                """CREATE TABLE we_members (account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT, encryption_public_key TEXT NOT NULL,
                    signing_public_key TEXT NOT NULL)"""),
            11 to listOf("ALTER TABLE messages ADD COLUMN contact_card_json TEXT",
                """CREATE TABLE deleted_messages (contact_id TEXT NOT NULL, message_id TEXT NOT NULL, author_id TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY(contact_id, message_id, author_id))"""),
            12 to listOf("ALTER TABLE messages ADD COLUMN location_json TEXT"),
            13 to listOf("CREATE TABLE read_state (chat_id TEXT PRIMARY KEY NOT NULL, server_sequence INTEGER NOT NULL, unread INTEGER NOT NULL DEFAULT 0)",
                "CREATE TABLE read_state_revision (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), revision INTEGER NOT NULL)"),
            14 to listOf("ALTER TABLE contacts ADD COLUMN key_bundle_json TEXT", "ALTER TABLE contacts ADD COLUMN pending_keys_json TEXT",
                "ALTER TABLE contacts ADD COLUMN keys_verified_at INTEGER"),
            15 to listOf("ALTER TABLE contacts ADD COLUMN trust TEXT"),
            16 to emptyList(), // The content columns sealed; no column changed.
            17 to listOf("ALTER TABLE messages ADD COLUMN addressed_to_json TEXT",
                "CREATE TABLE groups (group_id TEXT PRIMARY KEY NOT NULL, state_json TEXT NOT NULL)",
                "CREATE TABLE member_pins (account_id TEXT PRIMARY KEY NOT NULL, pin_json TEXT NOT NULL)",
                "CREATE TABLE group_meta (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), meta_json TEXT NOT NULL)"),
            18 to listOf("ALTER TABLE contacts ADD COLUMN notification_sound TEXT"),
            19 to listOf("ALTER TABLE messages ADD COLUMN reply_to_json TEXT", "ALTER TABLE composers ADD COLUMN reply_to_id TEXT"),
            20 to listOf("ALTER TABLE contacts ADD COLUMN technical INTEGER NOT NULL DEFAULT 0"),
            21 to listOf("CREATE TABLE system_messages (message_key TEXT PRIMARY KEY NOT NULL, message_json TEXT NOT NULL)",
                "CREATE TABLE system_meta (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), meta_json TEXT NOT NULL)"),
            22 to listOf("ALTER TABLE contacts ADD COLUMN keys_reissued_at INTEGER"),
            23 to listOf("ALTER TABLE messages ADD COLUMN reaction_marks_json TEXT", "ALTER TABLE messages ADD COLUMN stream_order_json TEXT",
                "CREATE TABLE shared_hold (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), hold_json TEXT NOT NULL)"),
            24 to emptyList(), // The repair of the other version 12.
            25 to listOf("CREATE TABLE chat_metadata (contact_id TEXT PRIMARY KEY NOT NULL, pins_json TEXT, banner_json TEXT)"),
            26 to listOf("ALTER TABLE messages ADD COLUMN no_link_preview INTEGER NOT NULL DEFAULT 0"),
            27 to listOf("CREATE TABLE mutes (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), mutes_json TEXT NOT NULL)")
        )
    }
}
