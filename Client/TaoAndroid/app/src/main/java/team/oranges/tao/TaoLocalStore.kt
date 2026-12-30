package team.oranges.tao

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Uri
import androidx.core.database.sqlite.transaction
import org.json.JSONArray
import org.json.JSONObject

/** Everything the chat engine starts from (`TaoChatEngine.load`). */
internal data class TaoStoredChats(
    val contacts: List<TaoContact>,
    val messages: List<TaoMessage>,
    val unread: Map<String, Int>,
    val firstUnread: Map<String, String>,
    val appliedDeltas: List<String>,
    val edits: List<TaoRetainedEdit>,
    val pinned: Map<String, Long> = emptyMap(),
    val threadNotices: Map<String, Map<String, TaoThreadNotice>> = emptyMap(),
    val deletions: List<TaoDeletion> = emptyList(),
    val readMarks: Map<String, TaoReadMark> = emptyMap(),
    val readStateRevision: Long = 0L,
    val groups: List<TaoGroupRecord> = emptyList(),
    val memberPins: List<TaoContact> = emptyList(),
    val groupMeta: TaoGroupMeta = TaoGroupMeta(),
    val sharedHold: TaoSharedHold = TaoSharedHold()
)

/** The Server feed as the store keeps it (docs/client.md "System messages"). */
internal data class TaoStoredSystemFeed(val messages: List<TaoSystemMessage>, val readUpToId: Long, val serverName: String?)

/** Which message waits, and in which chat ([TaoLocalStore.outboxHeads]). */
internal data class TaoOutboxHead(val id: String, val contactId: String)

/**
 * One signed envelope waiting for the broker, in send order. `role` says what its acceptance does:
 * a [MESSAGE] is marked sent and queues its self-sync copy made from `payloadJson`, a [CONTROL]
 * (reaction, edit) queues its copy, [DIRECT] (read receipt, IAM, secret answer) and [SYNC] (a copy)
 * only leave the queue, and [SAVED] goes to Saved Messages, which is its own copy.
 */
internal data class TaoOutboxEntry(
    val id: String,
    val contactId: String,
    val role: String,
    val envelopeJson: String,
    val payloadJson: String? = null,
    val text: String = ""
) {
    companion object {
        const val MESSAGE = "message"
        const val SAVED = "saved"
        const val CONTROL = "control"
        const val DIRECT = "direct"
        const val SYNC = "sync"
        /** A We message: `envelopeJson` is `{"copies":[…]}`, all of them; `payloadJson` what more copies are sealed from (docs/client.md "We"). */
        const val WE = "we"
        /** A reaction, an edit or a tombstone in We: copies like a [WE] message's, none of them announced, and no bubble to mark sent. */
        const val WE_CONTROL = "we-control"
        /**
         * `POST /v1/messages/delete` (docs/protocol.md "Deleting Messages"): `envelopeJson` is its
         * body. It follows the chat's tombstone in the outbox and is retried like any send.
         */
        const val DELETE = "delete"
        /** A group message: as a [WE] one, to `POST /v1/groups/{id}/messages` (docs/client.md "Groups"). */
        const val GROUP = "group"
        /** A reaction, an edit or a tombstone in a group: as a [WE_CONTROL]. */
        const val GROUP_CONTROL = "group-control"
        /**
         * A group copy held for one member whose key changed (docs/group-chats.md §4.2): `envelopeJson`
         * is `{"group_id":…,"account_id":…,"announce":…}`, `payloadJson` what it is sealed from once the
         * key is accepted. Its `contactId` is the group and the member, so it holds nothing else back.
         */
        const val GROUP_HELD = "group-held"
    }
}

/**
 * The account's local cache (docs/client.md "Local Snapshots"): contacts, messages, the per-chat
 * unread state, pins and thread notices, the composers, the messages deleted for both sides, the
 * broker's read state as last applied and the outbox. A cache, not the source of truth — history rebuilds the messages; pins, notices and
 * composers are this device's own.
 *
 * Every column of [SEALED_COLUMNS] holds its value sealed under the install's store key
 * (docs/client.md "Local store encryption"); names, ids, times and states stay plain, and no
 * statement filters, orders or searches by a sealed column. A value that does not open throws
 * [TaoLocalStoreUnreadable]. `onSealing` hears that the one-time conversion to version 16 begins.
 */
internal class TaoLocalStore(
    context: Context,
    databaseName: String = "tao.db",
    private val sealer: TaoLocalSealer = TaoAccountScope.primary(context).storeKey.sealer(),
    private val onSealing: () -> Unit = {}
) : SQLiteOpenHelper(context, databaseName, null, 28), AutoCloseable { // The helper itself is one only from Android 10.
    /** Set by the conversion: the plaintext it replaced still sits in free pages until the file is rewritten. */
    private var sealedPlaintext = false

    override fun onCreate(database: SQLiteDatabase) {
        createContacts(database)
        database.execSQL(
            """CREATE TABLE messages (
                message_id TEXT PRIMARY KEY NOT NULL,
                contact_id TEXT NOT NULL,
                text TEXT NOT NULL,
                sent_at INTEGER NOT NULL,
                server_sequence INTEGER,
                outgoing INTEGER NOT NULL,
                status TEXT NOT NULL,
                origin_surface TEXT,
                origin_label TEXT,
                attachments_json TEXT NOT NULL DEFAULT '[]',
                attachment_metadata_json TEXT NOT NULL DEFAULT '[]'
            )""".trimIndent()
        )
        database.execSQL(
            """CREATE TABLE outbox (
                message_id TEXT PRIMARY KEY NOT NULL,
                contact_id TEXT NOT NULL,
                text TEXT NOT NULL,
                envelope_json TEXT NOT NULL,
                self_sync INTEGER NOT NULL DEFAULT 0,
                payload_json TEXT
            )""".trimIndent()
        )
        createEdits(database)
        addVersion6(database)
        addVersion7(database)
        addVersion8(database)
        addVersion9(database)
        addVersion10(database)
        addVersion11(database)
        addVersion12(database)
        addVersion13(database)
        addVersion14(database)
        addVersion15(database)
        addVersion17(database)
        addVersion18(database)
        addVersion19(database)
        addVersion20(database)
        addVersion21(database)
        addVersion22(database)
        addVersion23(database)
        addVersion25(database)
        addVersion26(database)
        addVersion27(database)
        addVersion28(database)
    }

    private fun createContacts(database: SQLiteDatabase) {
        database.execSQL(
            """CREATE TABLE IF NOT EXISTS contacts (
                account_id TEXT PRIMARY KEY NOT NULL,
                display_name TEXT NOT NULL,
                encryption_public_key TEXT NOT NULL,
                signing_public_key TEXT NOT NULL,
                kind TEXT NOT NULL,
                avatar_json TEXT,
                iam_sent INTEGER NOT NULL DEFAULT 0
            )""".trimIndent()
        )
    }

    private fun columns(database: SQLiteDatabase, table: String): Set<String> =
        database.rawQuery("PRAGMA table_info($table)", null).use { rows -> buildSet { while (rows.moveToNext()) add(rows.getString(1)) } }

    private fun createEdits(database: SQLiteDatabase) {
        database.execSQL("""CREATE TABLE IF NOT EXISTS retained_message_edits (
            contact_id TEXT NOT NULL, target_message_id TEXT NOT NULL, outgoing INTEGER NOT NULL,
            text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, control_id TEXT NOT NULL,
            PRIMARY KEY(contact_id, target_message_id, outgoing))""")
    }

    /**
     * Version 6: the message state the chat engine keeps, the per-chat unread state, applied stream
     * deltas, answered secret requests, and what each outbox envelope is.
     */
    private fun addVersion6(database: SQLiteDatabase) {
        for (column in listOf(
            "transport_message_id TEXT", "thread_root_id TEXT", "reactions_json TEXT NOT NULL DEFAULT '{}'",
            "read_by_json TEXT NOT NULL DEFAULT '[]'", "edited INTEGER NOT NULL DEFAULT 0", "streaming INTEGER NOT NULL DEFAULT 0",
            "stream_position_json TEXT", "secret_request_json TEXT", "forwarded_from_json TEXT", "buttons_used INTEGER NOT NULL DEFAULT 0"
        )) database.execSQL("ALTER TABLE messages ADD COLUMN $column")
        database.execSQL("ALTER TABLE outbox ADD COLUMN role TEXT")
        database.execSQL("CREATE TABLE IF NOT EXISTS chat_state (contact_id TEXT PRIMARY KEY NOT NULL, unread INTEGER NOT NULL, first_unread TEXT)")
        database.execSQL("CREATE TABLE IF NOT EXISTS applied_deltas (envelope_id TEXT PRIMARY KEY NOT NULL)")
        database.execSQL("CREATE TABLE IF NOT EXISTS answered_secrets (request_id TEXT PRIMARY KEY NOT NULL)")
    }

    /**
     * Version 7: pinned chats, and each composer as it was left — text, the edit in progress with
     * the draft it interrupted, the staged files (docs/client.md "Local State That Is Per Chat"):
     * `staged_json` is their array, or one file alone as it was written before a message carried several.
     */
    private fun addVersion7(database: SQLiteDatabase) {
        database.execSQL("ALTER TABLE chat_state ADD COLUMN pinned_at INTEGER")
        database.execSQL("""CREATE TABLE IF NOT EXISTS composers (
            contact_id TEXT NOT NULL, thread_root_id TEXT NOT NULL DEFAULT '', text TEXT NOT NULL,
            editing_id TEXT, pre_edit_text TEXT, staged_json TEXT,
            PRIMARY KEY(contact_id, thread_root_id))""")
    }

    /** Version 8: the replies that came into threads nobody was looking at (docs/client-ui.md §4.7.6), per chat and root. */
    private fun addVersion8(database: SQLiteDatabase) {
        database.execSQL("""CREATE TABLE IF NOT EXISTS thread_notices (
            contact_id TEXT NOT NULL, root_id TEXT NOT NULL, count INTEGER NOT NULL, latest_reply_id TEXT NOT NULL,
            PRIMARY KEY(contact_id, root_id))""")
    }

    /** Version 9: a contact's video avatar, as the roster or an IAM named it (docs/protocol.md "Video avatars"); older rows have none. */
    private fun addVersion9(database: SQLiteDatabase) {
        if ("avatar_video_json" !in columns(database, "contacts")) database.execSQL("ALTER TABLE contacts ADD COLUMN avatar_video_json TEXT")
    }

    /** Version 10: We (docs/client.md "We") — who wrote each message there, and the members its copies are sealed for. */
    private fun addVersion10(database: SQLiteDatabase) {
        if ("author_id" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN author_id TEXT")
        database.execSQL("""CREATE TABLE IF NOT EXISTS we_members (
            account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT,
            encryption_public_key TEXT NOT NULL, signing_public_key TEXT NOT NULL)""")
    }

    /**
     * Version 11: the messages deleted for both sides, per chat — in We with their author — so a copy
     * that comes later is dropped (docs/protocol.md "Deleting Messages"), and a message's contact card.
     */
    private fun addVersion11(database: SQLiteDatabase) {
        if ("contact_card_json" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN contact_card_json TEXT")
        database.execSQL("""CREATE TABLE IF NOT EXISTS deleted_messages (
            contact_id TEXT NOT NULL, message_id TEXT NOT NULL, author_id TEXT NOT NULL DEFAULT '',
            PRIMARY KEY(contact_id, message_id, author_id))""")
    }

    /** Version 12: a message's location (docs/protocol.md "Locations"); its `text` is only the fallback line then. */
    private fun addVersion12(database: SQLiteDatabase) {
        if ("location_json" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN location_json TEXT")
    }

    /**
     * Version 13: the broker's read state as last applied here (docs/protocol.md "Read State") —
     * each chat's read position and Mark as Unread, and the revision they are at — so a relaunch
     * starts from it. Account state: Clear Local History and a removed contact leave it.
     */
    private fun addVersion13(database: SQLiteDatabase) {
        database.execSQL("""CREATE TABLE IF NOT EXISTS read_state (
            chat_id TEXT PRIMARY KEY NOT NULL, server_sequence INTEGER NOT NULL, unread INTEGER NOT NULL DEFAULT 0)""")
        database.execSQL("CREATE TABLE IF NOT EXISTS read_state_revision (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), revision INTEGER NOT NULL)")
    }

    /** docs/client.md "Key pinning and the safety code": the verified bundle, the key held aside and the verified mark, per contact. */
    private fun addVersion14(database: SQLiteDatabase) {
        val existing = columns(database, "contacts")
        if ("key_bundle_json" !in existing) database.execSQL("ALTER TABLE contacts ADD COLUMN key_bundle_json TEXT")
        if ("pending_keys_json" !in existing) database.execSQL("ALTER TABLE contacts ADD COLUMN pending_keys_json TEXT")
        if ("keys_verified_at" !in existing) database.execSQL("ALTER TABLE contacts ADD COLUMN keys_verified_at INTEGER")
    }

    /** docs/protocol.md "Account trust": a contact the server reads; a row kept before it (null) reads as e2e. */
    private fun addVersion15(database: SQLiteDatabase) {
        if ("trust" !in columns(database, "contacts")) database.execSQL("ALTER TABLE contacts ADD COLUMN trust TEXT")
    }

    /**
     * Version 17: groups (docs/client.md "Groups") — each group as this device last checked it, the
     * pinned keys of members who are not contacts, the server admin pinned and the groups revision —
     * and whom each group message was addressed to.
     */
    private fun addVersion17(database: SQLiteDatabase) {
        if ("addressed_to_json" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN addressed_to_json TEXT")
        database.execSQL("CREATE TABLE IF NOT EXISTS groups (group_id TEXT PRIMARY KEY NOT NULL, state_json TEXT NOT NULL)")
        database.execSQL("CREATE TABLE IF NOT EXISTS member_pins (account_id TEXT PRIMARY KEY NOT NULL, pin_json TEXT NOT NULL)")
        database.execSQL("CREATE TABLE IF NOT EXISTS group_meta (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), meta_json TEXT NOT NULL)")
    }

    /** Version 18: the sound a contact's messages knock with (docs/protocol.md "Notification sounds"); a row kept before it has none. */
    private fun addVersion18(database: SQLiteDatabase) {
        if ("notification_sound" !in columns(database, "contacts")) database.execSQL("ALTER TABLE contacts ADD COLUMN notification_sound TEXT")
    }

    /**
     * Version 19: replies (docs/client.md "Replies") — the `reply_to` a message carried, sealed, and
     * the message each composer's next send quotes. Rows kept before it quote nothing.
     */
    private fun addVersion19(database: SQLiteDatabase) {
        if ("reply_to_json" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN reply_to_json TEXT")
        if ("reply_to_id" !in columns(database, "composers")) database.execSQL("ALTER TABLE composers ADD COLUMN reply_to_id TEXT")
    }

    /** Version 20: the roster's technical mark (docs/client.md "Technical accounts"); a row kept before it is an ordinary contact. */
    private fun addVersion20(database: SQLiteDatabase) {
        if ("technical" !in columns(database, "contacts")) database.execSQL("ALTER TABLE contacts ADD COLUMN technical INTEGER NOT NULL DEFAULT 0")
    }

    /**
     * Version 21: the Server feed (docs/client.md "System messages") — each line, the server's by its
     * id and the client's own, sealed like the history; and the feed's read mark and title.
     */
    private fun addVersion21(database: SQLiteDatabase) {
        database.execSQL("CREATE TABLE IF NOT EXISTS system_messages (message_key TEXT PRIMARY KEY NOT NULL, message_json TEXT NOT NULL)")
        database.execSQL("CREATE TABLE IF NOT EXISTS system_meta (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), meta_json TEXT NOT NULL)")
    }

    /**
     * Version 22 (docs/client.md "Key rotation"): when a contact's rotation along its chain was taken —
     * the chat's footnote until the person dismisses it. A row kept before it has none.
     */
    private fun addVersion22(database: SQLiteDatabase) {
        if ("keys_reissued_at" !in columns(database, "contacts")) database.execSQL("ALTER TABLE contacts ADD COLUMN keys_reissued_at INTEGER")
    }

    /**
     * Version 23 (docs/protocol.md): per message the latest reaction of each reactor and emoji and a numbered
     * stream's next `seq` with the deltas waiting for a gap; and the group and We copies held for a member list not
     * applied yet, with the lines for copies not shown. A row kept before it has none.
     */
    private fun addVersion23(database: SQLiteDatabase) {
        val existing = columns(database, "messages")
        if ("reaction_marks_json" !in existing) database.execSQL("ALTER TABLE messages ADD COLUMN reaction_marks_json TEXT")
        if ("stream_order_json" !in existing) database.execSQL("ALTER TABLE messages ADD COLUMN stream_order_json TEXT")
        database.execSQL("CREATE TABLE IF NOT EXISTS shared_hold (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), hold_json TEXT NOT NULL)")
    }

    /**
     * Version 25: each chat's pins and its bot's banner as the server last had them (docs/client-ui.md §4.7.4), sealed: a
     * launch without the server shows them. A chat without a row was never asked about.
     */
    private fun addVersion25(database: SQLiteDatabase) {
        database.execSQL("CREATE TABLE IF NOT EXISTS chat_metadata (contact_id TEXT PRIMARY KEY NOT NULL, pins_json TEXT, banner_json TEXT)")
    }

    /** Version 26: the sender asked for no link preview (docs/protocol.md "Link Previews"). History says it of the rows kept before. */
    private fun addVersion26(database: SQLiteDatabase) {
        if ("no_link_preview" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN no_link_preview INTEGER NOT NULL DEFAULT 0")
    }

    /** Version 27: the account's muted chats as the broker last gave them (docs/client.md "Muting a chat"), sealed. */
    private fun addVersion27(database: SQLiteDatabase) {
        database.execSQL("CREATE TABLE IF NOT EXISTS mutes (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 0), mutes_json TEXT NOT NULL)")
    }

    /** Version 28: the call a message tells of (docs/protocol.md "The call in the chat"), and a bot's summary of one, both sealed. */
    private fun addVersion28(database: SQLiteDatabase) {
        if ("call_json" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN call_json TEXT")
        if ("call_summary_json" !in columns(database, "messages")) database.execSQL("ALTER TABLE messages ADD COLUMN call_summary_json TEXT")
    }

    /**
     * Version 16: every value of [SEALED_COLUMNS] sealed, in the upgrade's one transaction — each
     * sealed copy read back before it replaces the plaintext, so a crash leaves either the old rows
     * or all of them sealed, and the next open finishes.
     */
    private fun sealPlaintext(database: SQLiteDatabase) {
        onSealing()
        for ((table, sealedColumns) in SEALED_COLUMNS) {
            val present = columns(database, table)
            val names = sealedColumns.filter { it in present }
            if (names.isEmpty()) continue
            database.wideQuery(table, listOf("rowid") + names, names.toSet()).use { rows ->
                while (rows.moveToNext()) {
                    val values = ContentValues()
                    names.forEachIndexed { index, column ->
                        if (rows.getType(index + 1) != Cursor.FIELD_TYPE_STRING) return@forEachIndexed
                        val plain = rows.getString(index + 1)
                        val sealed = sealer.sealColumn(table, column, plain)
                        check(sealer.openColumn(table, column, sealed) == plain) { "A sealed copy did not read back." }
                        values.put(column, sealed)
                    }
                    if (values.size() > 0) database.update(table, values, "rowid = ?", arrayOf(rows.getLong(0).toString()))
                }
            }
        }
        sealedPlaintext = true
    }

    /**
     * After the conversion the file is rewritten and the write-ahead log emptied, so the replaced
     * plaintext does not linger in free pages for whoever copies the files.
     */
    override fun onOpen(database: SQLiteDatabase) {
        super.onOpen(database)
        if (!sealedPlaintext) return
        sealedPlaintext = false
        runCatching { database.execSQL("VACUUM") }
        runCatching { database.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { it.moveToFirst() } }
    }

    override fun onUpgrade(database: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) database.execSQL("ALTER TABLE messages ADD COLUMN server_sequence INTEGER")
        if (oldVersion < 3) {
            database.execSQL("ALTER TABLE messages ADD COLUMN origin_surface TEXT")
            database.execSQL("ALTER TABLE messages ADD COLUMN origin_label TEXT")
        }
        if (oldVersion < 4) {
            database.execSQL("ALTER TABLE messages ADD COLUMN attachments_json TEXT NOT NULL DEFAULT '[]'")
            database.execSQL("ALTER TABLE outbox ADD COLUMN payload_json TEXT")
        }
        if (oldVersion < 5) {
            database.execSQL("ALTER TABLE messages ADD COLUMN attachment_metadata_json TEXT NOT NULL DEFAULT '[]'")
            database.wideQuery("messages", listOf("message_id", "attachments_json"), setOf("attachments_json")).use { rows ->
                while (rows.moveToNext()) database.execSQL("UPDATE messages SET attachment_metadata_json = ? WHERE message_id = ?",
                    arrayOf(metadataJson(TaoAttachment.decode(JSONArray(rows.getString(1)))), rows.getString(0)))
            }
            createEdits(database)
        }
        if (oldVersion < 6) {
            // A cache whose contacts table never existed simply gets one; the roster refills it.
            val contactColumns = columns(database, "contacts")
            if (contactColumns.isEmpty()) createContacts(database)
            else {
                if ("avatar_json" !in contactColumns) database.execSQL("ALTER TABLE contacts ADD COLUMN avatar_json TEXT")
                if ("iam_sent" !in contactColumns) database.execSQL("ALTER TABLE contacts ADD COLUMN iam_sent INTEGER NOT NULL DEFAULT 0")
            }
            addVersion6(database)
            // Edits used to be read through a side table on every query; the row holds the text now.
            database.execSQL("""UPDATE messages SET edited = 1, text = (SELECT e.text FROM retained_message_edits e
                WHERE e.contact_id = messages.contact_id AND e.target_message_id = messages.message_id AND e.outgoing = messages.outgoing)
                WHERE EXISTS (SELECT 1 FROM retained_message_edits e WHERE e.contact_id = messages.contact_id
                AND e.target_message_id = messages.message_id AND e.outgoing = messages.outgoing)""")
        }
        if (oldVersion < 7) addVersion7(database)
        if (oldVersion < 8) addVersion8(database)
        if (oldVersion < 9) addVersion9(database)
        if (oldVersion < 10) addVersion10(database)
        if (oldVersion < 11) addVersion11(database)
        if (oldVersion < 12) addVersion12(database)
        if (oldVersion < 13) addVersion13(database)
        if (oldVersion < 14) addVersion14(database)
        if (oldVersion < 15) addVersion15(database)
        if (oldVersion < 16) sealPlaintext(database)
        if (oldVersion < 17) addVersion17(database)
        if (oldVersion < 18) addVersion18(database)
        if (oldVersion < 19) addVersion19(database)
        if (oldVersion < 20) addVersion20(database)
        if (oldVersion < 21) addVersion21(database)
        if (oldVersion < 22) addVersion22(database)
        if (oldVersion < 23) addVersion23(database)
        // Version 24 repairs: for a day (27 October 2026) builds numbered another step 12, so a store they made skipped the
        // real one and has no `messages.location_json`, which every read of the messages names. A no-op for any other store.
        if (oldVersion < 24) addVersion12(database)
        if (oldVersion < 25) addVersion25(database)
        if (oldVersion < 26) addVersion26(database)
        if (oldVersion < 27) addVersion27(database)
        if (oldVersion < 28) addVersion28(database)
    }

    // MARK: Sealed columns

    private fun ContentValues.putSealed(table: String, column: String, value: String?) {
        if (value == null) putNull(column) else put(column, sealer.sealColumn(table, column, value))
    }

    /** A sealed column's text; a plain one is a value from before version 16 that nothing rewrote. */
    private fun Cursor.opened(index: Int, table: String, column: String): String =
        if (getType(index) == Cursor.FIELD_TYPE_BLOB) sealer.openColumn(table, column, getBlob(index)) else getString(index)

    private fun Cursor.openedOrNull(index: Int, table: String, column: String): String? = if (isNull(index)) null else opened(index, table, column)

    // MARK: The chat engine's state

    fun loadChats(): TaoStoredChats {
        val database = readableDatabase
        val unread = HashMap<String, Int>()
        val firstUnread = HashMap<String, String>()
        val pinned = HashMap<String, Long>()
        database.rawQuery("SELECT contact_id, unread, first_unread, pinned_at FROM chat_state", null).use { rows ->
            while (rows.moveToNext()) {
                unread[rows.getString(0)] = rows.getInt(1)
                if (!rows.isNull(2)) firstUnread[rows.getString(0)] = rows.getString(2)
                if (!rows.isNull(3)) pinned[rows.getString(0)] = rows.getLong(3)
            }
        }
        val deltas = database.rawQuery("SELECT envelope_id FROM applied_deltas", null).use { rows ->
            buildList { while (rows.moveToNext()) add(rows.getString(0)) }
        }
        val edits = database.wideQuery("retained_message_edits",
            listOf("contact_id", "target_message_id", "outgoing", "text", "sent_at", "server_sequence", "control_id"), setOf("text")
        ).use { rows ->
            buildList {
                while (rows.moveToNext()) add(TaoRetainedEdit(rows.getString(0), rows.getString(1), rows.getInt(2) != 0, rows.opened(3, "retained_message_edits", "text"),
                    rows.getLong(4), if (rows.isNull(5)) null else rows.getLong(5), rows.getString(6)))
            }
        }
        val notices = HashMap<String, MutableMap<String, TaoThreadNotice>>()
        database.rawQuery("SELECT contact_id, root_id, count, latest_reply_id FROM thread_notices", null).use { rows ->
            while (rows.moveToNext()) notices.getOrPut(rows.getString(0)) { HashMap() }[rows.getString(1)] = TaoThreadNotice(rows.getInt(2), rows.getString(3))
        }
        val deletions = database.rawQuery("SELECT contact_id, message_id, author_id FROM deleted_messages", null).use { rows ->
            buildList { while (rows.moveToNext()) add(TaoDeletion(rows.getString(0), rows.getString(1), rows.getString(2).ifEmpty { null })) }
        }
        val readMarks = database.rawQuery("SELECT chat_id, server_sequence, unread FROM read_state", null).use { rows ->
            buildMap { while (rows.moveToNext()) put(rows.getString(0), TaoReadMark(rows.getLong(1), rows.getInt(2) != 0)) }
        }
        val readStateRevision = database.rawQuery("SELECT revision FROM read_state_revision WHERE id = 0", null).use { row ->
            if (row.moveToFirst()) row.getLong(0) else 0L
        }
        val groups = database.wideQuery("groups", listOf("state_json"), setOf("state_json")).use { rows ->
            buildList { while (rows.moveToNext()) TaoGroupRecord.fromJson(JSONObject(rows.opened(0, "groups", "state_json")))?.let(::add) }
        }
        val pins = database.wideQuery("member_pins", listOf("pin_json"), setOf("pin_json")).use { rows ->
            buildList { while (rows.moveToNext()) taoPinFromJson(JSONObject(rows.opened(0, "member_pins", "pin_json")))?.let(::add) }
        }
        val meta = database.wideQuery("group_meta", listOf("meta_json"), setOf("meta_json"), "WHERE id = 0").use { row ->
            if (row.moveToFirst()) TaoGroupMeta.fromJson(JSONObject(row.opened(0, "group_meta", "meta_json"))) else TaoGroupMeta()
        }
        val shared = database.wideQuery("shared_hold", listOf("hold_json"), setOf("hold_json"), "WHERE id = 0").use { row ->
            if (row.moveToFirst()) TaoSharedHold.fromJson(JSONObject(row.opened(0, "shared_hold", "hold_json"))) else TaoSharedHold()
        }
        return TaoStoredChats(contacts(), readMessages(null, "attachments_json", compact = true), unread, firstUnread, deltas, edits, pinned, notices, deletions,
            readMarks, readStateRevision, groups, pins, meta, shared)
    }

    /**
     * One engine drain and what it did to the outbox, in one transaction: a message is never marked
     * sent without its self-sync copy queued, nor queued without its row.
     */
    fun commit(changes: TaoChatChanges, sent: Collection<String> = emptyList(), queued: List<TaoOutboxEntry> = emptyList()) {
        if (changes.isEmpty && sent.isEmpty() && queued.isEmpty()) return
        writableDatabase.transaction {
            sent.forEach { delete("outbox", "message_id = ?", arrayOf(it)) }
            queued.forEach { entry ->
                insertWithOnConflict("outbox", null, ContentValues().apply {
                    put("message_id", entry.id); put("contact_id", entry.contactId); putSealed("outbox", "text", entry.text)
                    put("envelope_json", entry.envelopeJson); put("role", entry.role)
                    put("self_sync", if (entry.role == TaoOutboxEntry.SYNC) 1 else 0)
                    putSealed("outbox", "payload_json", entry.payloadJson)
                }, SQLiteDatabase.CONFLICT_REPLACE)
            }
            applyChanges(this, changes)
        }
    }

    private fun applyChanges(database: SQLiteDatabase, changes: TaoChatChanges) = with(database) {
        changes.removedContacts.forEach { accountId ->
            delete("contacts", "account_id = ?", arrayOf(accountId))
            delete("messages", "contact_id = ?", arrayOf(accountId))
            delete("chat_state", "contact_id = ?", arrayOf(accountId))
            delete("composers", "contact_id = ?", arrayOf(accountId))
            delete("thread_notices", "contact_id = ?", arrayOf(accountId))
            delete("chat_metadata", "contact_id = ?", arrayOf(accountId))
        }
        changes.contacts.forEach { insertWithOnConflict("contacts", null, it.toContentValues(), SQLiteDatabase.CONFLICT_REPLACE) }
        // A deleted message takes its bytes, its search entry and its kept edit with it.
        changes.removedMessages.forEach { message ->
            delete("messages", "contact_id = ? AND message_id = ?", arrayOf(message.contactId, message.messageId))
            listOfNotNull(message.messageId, message.transportMessageId).forEach { id ->
                delete("retained_message_edits", "contact_id = ? AND target_message_id = ?", arrayOf(message.contactId, id))
            }
        }
        changes.deletions.forEach { deletion ->
            insertWithOnConflict("deleted_messages", null, ContentValues().apply {
                put("contact_id", deletion.contactId); put("message_id", deletion.messageId); put("author_id", deletion.authorId.orEmpty())
            }, SQLiteDatabase.CONFLICT_IGNORE)
        }
        changes.messages.forEach { message ->
            if (message.attachments.any(TaoAttachment::isStoredInline)) {
                // The row holds the bytes this copy only names: everything else changes, they stay.
                update("messages", message.toContentValues().apply { remove("attachments_json"); remove("attachment_metadata_json") },
                    "message_id = ?", arrayOf(message.messageId))
            } else {
                insertWithOnConflict("messages", null, message.toContentValues(), SQLiteDatabase.CONFLICT_REPLACE)
            }
        }
        // A transcript made here goes into the stored attachments themselves: the copy in memory may only name them.
        changes.transcripts.forEach { transcript ->
            val where = arrayOf(transcript.contactId, transcript.messageId)
            val stored = wideQuery("messages", listOf("attachments_json"), WIDE_MESSAGE_COLUMNS, "WHERE contact_id = ? AND message_id = ?", where).use { row ->
                if (row.moveToFirst()) TaoAttachment.decode(JSONArray(row.opened(0, "messages", "attachments_json"))) else null
            } ?: return@forEach
            val audio = stored.getOrNull(transcript.index)?.takeIf { it.kind == "audio" } ?: return@forEach
            val updated = stored.toMutableList().also { it[transcript.index] = audio.copy(description = transcript.text) }
            update("messages", ContentValues().apply {
                putSealed("messages", "attachments_json", TaoAttachment.encode(updated).toString())
                putSealed("messages", "attachment_metadata_json", metadataJson(updated))
            }, "contact_id = ? AND message_id = ?", where)
        }
        changes.chatStates.forEach { (contactId, state) ->
            if (state.isEmpty) delete("chat_state", "contact_id = ?", arrayOf(contactId))
            else insertWithOnConflict("chat_state", null, ContentValues().apply {
                put("contact_id", contactId); put("unread", state.unread)
                if (state.firstUnreadId == null) putNull("first_unread") else put("first_unread", state.firstUnreadId)
                if (state.pinnedAt == null) putNull("pinned_at") else put("pinned_at", state.pinnedAt)
            }, SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.appliedDeltas.forEach {
            insertWithOnConflict("applied_deltas", null, ContentValues().apply { put("envelope_id", it) }, SQLiteDatabase.CONFLICT_IGNORE)
        }
        changes.threadNotices.forEach { (contactId, notices) ->
            delete("thread_notices", "contact_id = ?", arrayOf(contactId))
            notices.forEach { (rootId, notice) ->
                insert("thread_notices", null, ContentValues().apply {
                    put("contact_id", contactId); put("root_id", rootId); put("count", notice.count); put("latest_reply_id", notice.latestReplyId)
                })
            }
        }
        changes.edits.forEach { edit ->
            insertWithOnConflict("retained_message_edits", null, ContentValues().apply {
                put("contact_id", edit.contactId); put("target_message_id", edit.targetId); put("outgoing", if (edit.outgoing) 1 else 0)
                putSealed("retained_message_edits", "text", edit.text); put("sent_at", edit.sentAt); put("control_id", edit.envelopeId)
                if (edit.sequence == null) putNull("server_sequence") else put("server_sequence", edit.sequence)
            }, SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.readMarks.forEach { (chatId, mark) ->
            insertWithOnConflict("read_state", null, ContentValues().apply {
                put("chat_id", chatId); put("server_sequence", mark.serverSequence); put("unread", if (mark.unread) 1 else 0)
            }, SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.readStateRevision?.let { revision ->
            insertWithOnConflict("read_state_revision", null, ContentValues().apply { put("id", 0); put("revision", revision) }, SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.groups.removedGroups.forEach { delete("groups", "group_id = ?", arrayOf(it)) }
        changes.groups.groups.forEach { record ->
            insertWithOnConflict("groups", null, ContentValues().apply {
                put("group_id", record.groupId); putSealed("groups", "state_json", record.toJson().toString())
            }, SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.groups.pins.forEach { pin ->
            insertWithOnConflict("member_pins", null, ContentValues().apply {
                put("account_id", pin.accountId); putSealed("member_pins", "pin_json", taoPinJson(pin).toString())
            }, SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.groups.meta?.let { meta ->
            insertWithOnConflict("group_meta", null, ContentValues().apply { put("id", 0); putSealed("group_meta", "meta_json", meta.toJson().toString()) },
                SQLiteDatabase.CONFLICT_REPLACE)
        }
        changes.groups.shared?.let { shared ->
            insertWithOnConflict("shared_hold", null, ContentValues().apply { put("id", 0); putSealed("shared_hold", "hold_json", shared.toJson().toString()) },
                SQLiteDatabase.CONFLICT_REPLACE)
        }
    }

    /**
     * Clear Local History ([TaoChatEngine.clearHistory]): the messages and what points at them go,
     * the banners with them — the server has both;
     * contacts, pinned chats, composers, answered secrets, what was deleted for both sides and the
     * outbox — sends still on their way — stay.
     */
    fun clearHistory() {
        writableDatabase.transaction {
            listOf("messages", "applied_deltas", "retained_message_edits", "thread_notices", "chat_metadata").forEach { delete(it, null, null) }
            delete("chat_state", "pinned_at IS NULL", null)
            update("chat_state", ContentValues().apply { put("unread", 0); putNull("first_unread") }, null, null)
        }
    }

    // MARK: Contacts and messages

    /** An avatar comes as the broker stores it, up to 4 MiB: past the cursor window too ([wideQuery]). */
    fun contacts(): List<TaoContact> = readableDatabase.wideQuery("contacts",
        listOf("account_id", "display_name", "encryption_public_key", "signing_public_key", "kind", "avatar_json", "iam_sent", "avatar_video_json",
            "key_bundle_json", "pending_keys_json", "keys_verified_at", "trust", "notification_sound", "technical", "keys_reissued_at"),
        setOf("avatar_json", "avatar_video_json", "key_bundle_json", "pending_keys_json"), "ORDER BY display_name COLLATE NOCASE"
    ).use { cursor ->
        buildList {
            while (cursor.moveToNext()) add(TaoContact(
                cursor.getString(0), cursor.getString(1), cursor.getString(2), cursor.getString(3), cursor.getString(4),
                avatar = cursor.stringOrNull(5)?.let { json -> runCatching { TaoAttachment.fromJson(JSONObject(json)) }.getOrNull() },
                iamSent = cursor.getInt(6) != 0,
                avatarVideo = cursor.stringOrNull(7)?.let { json -> runCatching { TaoAvatarVideo.fromJson(JSONObject(json)) }.getOrNull() },
                keyBundle = cursor.stringOrNull(8)?.let { json -> runCatching { TaoKeyBundle.fromJson(JSONObject(json)) }.getOrNull() },
                pendingKeys = cursor.stringOrNull(9)?.let { json -> runCatching { TaoPendingKeys.fromJson(JSONObject(json)) }.getOrNull() },
                keysVerifiedAt = if (cursor.isNull(10)) null else cursor.getLong(10),
                trust = TaoTrust.of(cursor.stringOrNull(11)),
                notificationSound = TaoNotificationSounds.parse(cursor.stringOrNull(12)),
                technical = cursor.getInt(13) != 0,
                keysReissuedAt = if (cursor.isNull(14)) null else cursor.getLong(14)
            ))
        }
    }

    fun messages(contactId: String): List<TaoMessage> = readMessages(contactId, "attachments_json")
    fun historySearchMessages(contactId: String): List<TaoMessage> = readMessages(contactId, "attachment_metadata_json")

    private fun metadataJson(attachments: List<TaoAttachment>) = TaoAttachment.encode(attachments.map { it.copy(data = "", blob = null, poster = null) }).toString()

    /** One message's attachments with their bytes, for showing or opening one of them. */
    fun attachments(contactId: String, messageId: String): List<TaoAttachment> = readableDatabase.wideQuery(
        "messages", listOf("attachments_json"), WIDE_MESSAGE_COLUMNS, "WHERE contact_id = ? AND message_id = ?", arrayOf(contactId, messageId)
    ).use { row -> if (row.moveToFirst()) TaoAttachment.decode(JSONArray(row.opened(0, "messages", "attachments_json"))) else emptyList() }

    private fun readMessages(contactId: String?, attachmentColumn: String, compact: Boolean = false): List<TaoMessage> = readableDatabase.wideQuery("messages",
        listOf("message_id", "contact_id", "text", "sent_at", "server_sequence", "outgoing", "status", "origin_surface", "origin_label", attachmentColumn,
            "transport_message_id", "thread_root_id", "reactions_json", "read_by_json", "edited", "streaming", "stream_position_json",
            "secret_request_json", "forwarded_from_json", "buttons_used", "author_id", "contact_card_json", "location_json", "addressed_to_json",
            "reply_to_json", "reaction_marks_json", "stream_order_json", "no_link_preview", "call_json", "call_summary_json"),
        WIDE_MESSAGE_COLUMNS, if (contactId == null) "" else "WHERE contact_id = ?", contactId?.let { arrayOf(it) }
    ).use { cursor ->
        taoOrderMessages(buildList {
            while (cursor.moveToNext()) add(cursor.toMessage(attachmentColumn).let { if (compact) it.copy(attachments = it.attachments.map(TaoAttachment::compacted)) else it })
        })
    }

    private fun Cursor.toMessage(attachmentColumn: String) = TaoMessage(
        messageId = getString(0),
        contactId = getString(1),
        text = opened(2, "messages", "text"),
        sentAt = taoTimestampMillis(getLong(3)),
        serverSequence = if (isNull(4)) null else getLong(4),
        outgoing = getInt(5) != 0,
        status = getString(6),
        origin = if (isNull(7) && isNull(8)) null else TaoMessageOrigin(stringOrNull(7), stringOrNull(8)),
        attachments = TaoAttachment.decode(JSONArray(opened(9, "messages", attachmentColumn))),
        transportMessageId = stringOrNull(10),
        threadRootId = stringOrNull(11),
        reactions = JSONObject(getString(12)).let { json ->
            json.keys().asSequence().associateWith { emoji -> json.getJSONArray(emoji).let { a -> (0 until a.length()).map(a::getString).toSet() } }
        },
        readBy = JSONArray(getString(13)).let { a -> (0 until a.length()).map(a::getString).toSet() },
        edited = getInt(14) != 0,
        streaming = getInt(15) != 0,
        streamPosition = stringOrNull(16)?.let { JSONObject(it) }?.let {
            TaoStreamPosition(it.getLong("sent_at"), if (it.isNull("sequence")) null else it.getLong("sequence"))
        },
        secretRequest = openedOrNull(17, "messages", "secret_request_json")?.let { JSONObject(it) }?.let {
            TaoSecretRequest(it.getString("request_id"), it.getString("prompt"), if (it.isNull("placeholder")) null else it.getString("placeholder"))
        },
        forwardedFrom = openedOrNull(18, "messages", "forwarded_from_json")?.let { JSONObject(it) }?.let { TaoForwardOrigin(it.getString("account_id"), it.optString("display_name")) },
        buttonsUsed = getInt(19) != 0,
        authorId = stringOrNull(20),
        contactCard = openedOrNull(21, "messages", "contact_card_json")?.let { JSONObject(it) }?.let {
            TaoContactCard(it.getString("account_id"), it.optString("display_name"), if (it.isNull("kind")) null else it.optString("kind").ifEmpty { null },
                it.getString("signing_public_key"), it.getString("encryption_public_key"))
        },
        location = openedOrNull(22, "messages", "location_json")?.let { TaoLocation.fromJson(JSONObject(it)) },
        addressedTo = stringOrNull(23)?.let { JSONArray(it) }?.let { array -> (0 until array.length()).mapNotNull { array.opt(it) as? String } }.orEmpty(),
        replyTo = openedOrNull(24, "messages", "reply_to_json")?.let { TaoReplyTo.fromJson(JSONObject(it)) },
        reactionMarks = stringOrNull(25)?.let { runCatching { taoReactionMarks(JSONObject(it)) }.getOrNull() }.orEmpty(),
        streamOrder = openedOrNull(26, "messages", "stream_order_json")?.let { runCatching { TaoStreamOrder.fromJson(JSONObject(it)) }.getOrNull() },
        noLinkPreview = getInt(27) != 0,
        call = openedOrNull(28, "messages", "call_json")?.let { TaoCallRecord.fromJson(JSONObject(it)) },
        callSummary = openedOrNull(29, "messages", "call_summary_json")?.let { TaoCallSummary.fromJson(JSONObject(it)) }
    )

    private fun Cursor.stringOrNull(index: Int): String? = if (isNull(index)) null else getString(index)

    // MARK: Composers

    fun composers(): Map<TaoComposerKey, TaoComposerState> = readableDatabase.wideQuery("composers",
        listOf("contact_id", "thread_root_id", "text", "editing_id", "pre_edit_text", "staged_json", "reply_to_id"), setOf("text", "pre_edit_text", "staged_json")
    ).use { rows ->
        buildMap {
            while (rows.moveToNext()) put(
                TaoComposerKey(rows.getString(0), rows.getString(1).ifEmpty { null }),
                TaoComposerState(rows.opened(2, "composers", "text"), rows.stringOrNull(3), rows.openedOrNull(4, "composers", "pre_edit_text"),
                    rows.openedOrNull(5, "composers", "staged_json")?.let(::stagedFiles).orEmpty(), rows.stringOrNull(6))
            )
        }
    }

    /** A composer's tray: an array of files, or — as a single staged file was kept before — one file alone. */
    private fun stagedFiles(json: String): List<TaoPickedFile> {
        fun file(it: JSONObject) = runCatching { TaoPickedFile(Uri.parse(it.getString("uri")), it.getString("filename"), it.getString("mime_type"),
            recording = it.optBoolean("recording")) }.getOrNull()
        return runCatching {
            if (json.trimStart().startsWith("[")) JSONArray(json).let { array -> (0 until array.length()).mapNotNull { array.optJSONObject(it)?.let(::file) } }
            else listOfNotNull(file(JSONObject(json)))
        }.getOrDefault(emptyList())
    }

    /** Writes each composer as it is now; a null or empty one is gone. */
    fun saveComposers(composers: Map<TaoComposerKey, TaoComposerState?>) {
        if (composers.isEmpty()) return
        writableDatabase.transaction {
            for ((key, composer) in composers) {
                val where = arrayOf(key.contactId, key.threadRootId.orEmpty())
                if (composer == null || composer.isEmpty) { delete("composers", "contact_id = ? AND thread_root_id = ?", where); continue }
                insertWithOnConflict("composers", null, ContentValues().apply {
                    put("contact_id", key.contactId); put("thread_root_id", key.threadRootId.orEmpty()); putSealed("composers", "text", composer.text)
                    if (composer.editingId == null) putNull("editing_id") else put("editing_id", composer.editingId)
                    putSealed("composers", "pre_edit_text", composer.preEditText)
                    if (composer.replyToId == null) putNull("reply_to_id") else put("reply_to_id", composer.replyToId)
                    putSealed("composers", "staged_json", composer.staged.takeIf { it.isNotEmpty() }?.let { staged ->
                        JSONArray(staged.map { file ->
                            JSONObject().put("uri", file.uri.toString()).put("filename", file.filename).put("mime_type", file.mimeType)
                                .apply { if (file.recording) put("recording", true) }
                        }).toString()
                    })
                }, SQLiteDatabase.CONFLICT_REPLACE)
            }
        }
    }

    // MARK: Pins and banners

    /** Every chat's pins and banner as last kept. */
    fun chatMetadata(): Map<String, TaoChatMetadata> = readableDatabase.wideQuery("chat_metadata",
        listOf("contact_id", "pins_json", "banner_json"), setOf("pins_json", "banner_json")
    ).use { rows ->
        buildMap {
            while (rows.moveToNext()) {
                val pins = rows.openedOrNull(1, "chat_metadata", "pins_json")
                val banner = rows.openedOrNull(2, "chat_metadata", "banner_json")
                put(rows.getString(0), TaoChatMetadata(
                    pins?.let { json -> runCatching { JSONArray(json).let { array -> (0 until array.length()).map { TaoPin.fromJson(array.getJSONObject(it)) } } }.getOrNull() }.orEmpty(),
                    banner?.let { json -> runCatching { TaoBanner.fromJson(JSONObject(json)) }.getOrNull() }))
            }
        }
    }

    /** A chat's pins and banner as they are now; with neither its row goes. */
    fun saveChatMetadata(contactId: String, metadata: TaoChatMetadata) {
        if (metadata.isEmpty) { writableDatabase.delete("chat_metadata", "contact_id = ?", arrayOf(contactId)); return }
        writableDatabase.insertWithOnConflict("chat_metadata", null, ContentValues().apply {
            put("contact_id", contactId)
            putSealed("chat_metadata", "pins_json", metadata.pins.takeIf { it.isNotEmpty() }?.let { pins -> JSONArray(pins.map(TaoPin::toJson)).toString() })
            putSealed("chat_metadata", "banner_json", metadata.banner?.toJson()?.toString())
        }, SQLiteDatabase.CONFLICT_REPLACE)
    }

    // MARK: The outbox

    /** Every entry at once; what sends or checks them takes them one by one, as each may carry a whole file. */
    fun outbox(): List<TaoOutboxEntry> = buildList { forEachOutbox(::add) }

    fun forEachOutbox(block: (TaoOutboxEntry) -> Unit) {
        readOutbox("ORDER BY rowid", null).use { rows -> while (rows.moveToNext()) block(rows.toOutboxEntry()) }
    }

    /** What waits, in send order, without the envelopes. */
    fun outboxHeads(): List<TaoOutboxHead> = readableDatabase.rawQuery("SELECT message_id, contact_id FROM outbox ORDER BY rowid", null).use { rows ->
        buildList { while (rows.moveToNext()) add(TaoOutboxHead(rows.getString(0), rows.getString(1))) }
    }

    /** One entry as it is now; null once it is gone. */
    fun outboxEntry(id: String): TaoOutboxEntry? =
        readOutbox("WHERE message_id = ?", arrayOf(id)).use { row -> if (row.moveToFirst()) row.toOutboxEntry() else null }

    private fun readOutbox(tail: String, args: Array<String>?): Cursor = readableDatabase.wideQuery("outbox",
        listOf("message_id", "contact_id", "role", "self_sync", "envelope_json", "payload_json", "text"), setOf("envelope_json", "payload_json", "text"), tail, args)

    private fun Cursor.toOutboxEntry() = TaoOutboxEntry(
        id = getString(0),
        contactId = getString(1),
        // Rows queued before version 6 carry no role: a copy or a chat message.
        role = stringOrNull(2) ?: if (getInt(3) != 0) TaoOutboxEntry.SYNC else TaoOutboxEntry.MESSAGE,
        envelopeJson = getString(4),
        payloadJson = openedOrNull(5, "outbox", "payload_json"),
        text = opened(6, "outbox", "text")
    )

    // MARK: The Server feed (docs/client.md "System messages")

    /** The feed's lines oldest first, its read mark and its title, as the last run left them. */
    fun systemFeed(): TaoStoredSystemFeed {
        val database = readableDatabase
        val messages = database.wideQuery("system_messages", listOf("message_json"), setOf("message_json")).use { rows ->
            buildList { while (rows.moveToNext()) TaoSystemMessage.fromJson(JSONObject(rows.opened(0, "system_messages", "message_json")))?.let(::add) }
        }
        val meta = database.wideQuery("system_meta", listOf("meta_json"), setOf("meta_json"), "WHERE id = 0").use { row ->
            if (row.moveToFirst()) JSONObject(row.opened(0, "system_meta", "meta_json")) else JSONObject()
        }
        return TaoStoredSystemFeed(TaoSystemMessages.merge(emptyList(), messages), meta.optLong("read_up_to_id", 0L),
            meta.optString("server_name").takeIf(String::isNotBlank))
    }

    /** The feed as it is now: its lines (those it no longer has go), its read mark and its title. */
    fun saveSystemFeed(feed: TaoStoredSystemFeed) {
        writableDatabase.transaction {
            delete("system_messages", null, null)
            feed.messages.forEach { message ->
                insert("system_messages", null, ContentValues().apply {
                    put("message_key", message.key); putSealed("system_messages", "message_json", message.toJson().toString())
                })
            }
            val meta = JSONObject().put("read_up_to_id", feed.readUpToId).apply { feed.serverName?.let { put("server_name", it) } }
            insertWithOnConflict("system_meta", null, ContentValues().apply { put("id", 0); putSealed("system_meta", "meta_json", meta.toString()) },
                SQLiteDatabase.CONFLICT_REPLACE)
        }
    }

    // MARK: Muted chats

    fun mutes(): TaoMutes = readableDatabase.wideQuery("mutes", listOf("mutes_json"), setOf("mutes_json"), "WHERE id = 0").use { row ->
        if (row.moveToFirst()) TaoMutes.fromJson(JSONObject(row.opened(0, "mutes", "mutes_json"))) else TaoMutes()
    }

    fun saveMutes(mutes: TaoMutes) {
        writableDatabase.insertWithOnConflict("mutes", null, ContentValues().apply { put("id", 0); putSealed("mutes", "mutes_json", mutes.toJson().toString()) },
            SQLiteDatabase.CONFLICT_REPLACE)
    }

    // MARK: We

    /** The We members as the broker last listed them; empty when this account is not in We. */
    fun weMembers(): List<TaoWeMember> = readableDatabase.rawQuery(
        "SELECT account_id, display_name, encryption_public_key, signing_public_key FROM we_members", null
    ).use { rows ->
        buildList { while (rows.moveToNext()) add(TaoWeMember(rows.getString(0), rows.stringOrNull(1), rows.getString(2), rows.getString(3))) }
    }

    fun saveWeMembers(members: List<TaoWeMember>) {
        writableDatabase.transaction {
            delete("we_members", null, null)
            members.forEach { member ->
                insert("we_members", null, ContentValues().apply {
                    put("account_id", member.accountId)
                    if (member.displayName == null) putNull("display_name") else put("display_name", member.displayName)
                    put("encryption_public_key", member.encryptionPublicKey); put("signing_public_key", member.signingPublicKey)
                })
            }
        }
    }

    fun answeredSecrets(): Set<String> = readableDatabase.rawQuery("SELECT request_id FROM answered_secrets", null).use { rows ->
        buildSet { while (rows.moveToNext()) add(rows.getString(0)) }
    }

    fun markSecretAnswered(requestId: String) {
        writableDatabase.insertWithOnConflict("answered_secrets", null, ContentValues().apply { put("request_id", requestId) },
            SQLiteDatabase.CONFLICT_IGNORE)
    }

    internal companion object {
        /** The message columns no limit keeps short ([wideQuery]): a file inside its message is the largest of them. */
        private val WIDE_MESSAGE_COLUMNS = setOf("text", "attachments_json", "attachment_metadata_json", "reactions_json", "read_by_json", "secret_request_json",
            "forwarded_from_json", "contact_card_json", "location_json", "addressed_to_json", "reply_to_json", "reaction_marks_json", "stream_order_json", "no_link_preview")

        /** docs/client.md "Local store encryption": the columns that hold message content, sealed as `db/<table>.<column>`. */
        val SEALED_COLUMNS: Map<String, List<String>> = mapOf(
            "messages" to listOf("text", "attachments_json", "attachment_metadata_json", "contact_card_json", "location_json",
                "forwarded_from_json", "secret_request_json", "reply_to_json", "stream_order_json", "call_json", "call_summary_json"),
            "outbox" to listOf("text", "payload_json"),
            "retained_message_edits" to listOf("text"),
            "composers" to listOf("text", "pre_edit_text", "staged_json"),
            // Version 17 (docs/client.md "Groups"): a group's title, members and names; a member's keys and name; the server admin.
            "groups" to listOf("state_json"),
            "member_pins" to listOf("pin_json"),
            "group_meta" to listOf("meta_json"),
            // Version 21 (docs/client.md "System messages"): the Server feed's lines, and its read mark and title.
            "system_messages" to listOf("message_json"),
            "system_meta" to listOf("meta_json"),
            // Version 23 (docs/protocol.md): the held group and We copies, their plaintexts among them.
            "shared_hold" to listOf("hold_json"),
            // Version 25: a chat's pins and its bot's banner, a text like a message's.
            "chat_metadata" to listOf("pins_json", "banner_json"),
            // Version 27: which chats are muted, and until when.
            "mutes" to listOf("mutes_json")
        )
    }

    private fun TaoContact.toContentValues() = ContentValues().apply {
        put("account_id", accountId)
        put("display_name", displayName)
        put("encryption_public_key", encryptionPublicKey)
        put("signing_public_key", signingPublicKey)
        put("kind", kind)
        if (avatar == null) putNull("avatar_json") else put("avatar_json", avatar.toJson().toString())
        put("iam_sent", if (iamSent) 1 else 0)
        if (avatarVideo == null) putNull("avatar_video_json") else put("avatar_video_json", avatarVideo.toJson().toString())
        if (keyBundle == null) putNull("key_bundle_json") else put("key_bundle_json", keyBundle.toJson().toString())
        if (pendingKeys == null) putNull("pending_keys_json") else put("pending_keys_json", pendingKeys.toJson().toString())
        if (keysVerifiedAt == null) putNull("keys_verified_at") else put("keys_verified_at", keysVerifiedAt)
        put("trust", trust)
        if (notificationSound == null) putNull("notification_sound") else put("notification_sound", notificationSound)
        put("technical", if (technical) 1 else 0)
        if (keysReissuedAt == null) putNull("keys_reissued_at") else put("keys_reissued_at", keysReissuedAt)
    }

    private fun TaoMessage.toContentValues() = ContentValues().apply {
        put("message_id", messageId)
        put("contact_id", contactId)
        putSealed("messages", "text", text)
        put("sent_at", taoTimestampMillis(sentAt))
        if (serverSequence == null) putNull("server_sequence") else put("server_sequence", serverSequence)
        put("outgoing", if (outgoing) 1 else 0)
        put("status", status)
        if (origin?.surface == null) putNull("origin_surface") else put("origin_surface", origin.surface)
        if (origin?.label == null) putNull("origin_label") else put("origin_label", origin.label)
        putSealed("messages", "attachments_json", TaoAttachment.encode(attachments).toString())
        putSealed("messages", "attachment_metadata_json", metadataJson(attachments))
        if (transportMessageId == null) putNull("transport_message_id") else put("transport_message_id", transportMessageId)
        if (threadRootId == null) putNull("thread_root_id") else put("thread_root_id", threadRootId)
        put("reactions_json", JSONObject().apply { reactions.forEach { (emoji, who) -> put(emoji, JSONArray(who.sorted())) } }.toString())
        put("read_by_json", JSONArray(readBy.sorted()).toString())
        put("edited", if (edited) 1 else 0)
        put("streaming", if (streaming) 1 else 0)
        if (streamPosition == null) putNull("stream_position_json")
        else put("stream_position_json", JSONObject().put("sent_at", streamPosition.sentAt).put("sequence", streamPosition.sequence ?: JSONObject.NULL).toString())
        putSealed("messages", "secret_request_json", secretRequest?.let {
            JSONObject().put("request_id", it.requestId).put("prompt", it.prompt).put("placeholder", it.placeholder ?: JSONObject.NULL).toString()
        })
        putSealed("messages", "forwarded_from_json", forwardedFrom?.let {
            JSONObject().put("account_id", it.accountId).put("display_name", it.displayName).toString()
        })
        put("buttons_used", if (buttonsUsed) 1 else 0)
        if (authorId == null) putNull("author_id") else put("author_id", authorId)
        putSealed("messages", "contact_card_json", contactCard?.let {
            JSONObject().put("account_id", it.accountId).put("display_name", it.displayName).put("kind", it.kind ?: JSONObject.NULL)
                .put("signing_public_key", it.signingPublicKey).put("encryption_public_key", it.encryptionPublicKey).toString()
        })
        putSealed("messages", "location_json", location?.toJson()?.toString())
        if (addressedTo.isEmpty()) putNull("addressed_to_json") else put("addressed_to_json", JSONArray(addressedTo).toString())
        putSealed("messages", "reply_to_json", replyTo?.toJson()?.toString())
        if (reactionMarks.isEmpty()) putNull("reaction_marks_json") else put("reaction_marks_json", taoReactionMarksJson(reactionMarks).toString())
        putSealed("messages", "stream_order_json", streamOrder?.toJson()?.toString())
        put("no_link_preview", if (noLinkPreview) 1 else 0)
        putSealed("messages", "call_json", call?.toJson()?.toString())
        putSealed("messages", "call_summary_json", callSummary?.toJson()?.toString())
    }
}

/** A member's pin as the store keeps it (docs/group-chats.md §4.2): a contact's key fields, its name and kind. */
internal fun taoPinJson(pin: TaoContact): JSONObject = JSONObject()
    .put("account_id", pin.accountId).put("display_name", pin.displayName).put("kind", pin.kind)
    .put("signing_public_key", pin.signingPublicKey).put("encryption_public_key", pin.encryptionPublicKey)
    .put("key_bundle", pin.keyBundle?.toJson() ?: JSONObject.NULL).put("pending_keys", pin.pendingKeys?.toJson() ?: JSONObject.NULL)
    .put("keys_verified_at", pin.keysVerifiedAt ?: JSONObject.NULL)

internal fun taoPinFromJson(json: JSONObject): TaoContact? {
    val accountId = json.optString("account_id").takeIf(String::isNotEmpty) ?: return null
    val encryption = json.optString("encryption_public_key").takeIf(String::isNotEmpty) ?: return null
    return TaoContact(accountId, json.optString("display_name").ifEmpty { taoShortAccount(accountId) }, encryption, json.optString("signing_public_key"),
        json.optString("kind").ifEmpty { "person" }, keyBundle = TaoKeyBundle.fromJson(json.optJSONObject("key_bundle")),
        pendingKeys = TaoPendingKeys.fromJson(json.optJSONObject("pending_keys")),
        keysVerifiedAt = if (json.isNull("keys_verified_at") || !json.has("keys_verified_at")) null else json.optLong("keys_verified_at"))
}
