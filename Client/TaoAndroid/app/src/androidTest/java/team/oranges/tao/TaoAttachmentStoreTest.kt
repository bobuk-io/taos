package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TaoAttachmentStoreTest {
    @Test fun descriptorsAndLegacyInlineSurviveOutboxAndHistoryWithoutFetching() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        // Isolated database context so this test never touches the user's store.
        val isolated = object : android.content.ContextWrapper(context) {
            override fun getDatabasePath(name: String) = super.getDatabasePath("attachment-test-$name")
            override fun openOrCreateDatabase(name: String, mode: Int, factory: android.database.sqlite.SQLiteDatabase.CursorFactory?) =
                android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(getDatabasePath(name), factory)
            override fun openOrCreateDatabase(name: String, mode: Int, factory: android.database.sqlite.SQLiteDatabase.CursorFactory?, errorHandler: android.database.DatabaseErrorHandler?) =
                android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(getDatabasePath(name).path, factory, errorHandler)
        }
        isolated.getDatabasePath("tao.db").delete()
        val store = TaoLocalStore(isolated)
        try {
            val (cipher, key) = TaoBlobCrypto.encrypt(byteArrayOf(1, 2, 3))
            val attachment = TaoAttachment("file", "private.txt", "text/plain", blob = TaoBlobDescriptor("a".repeat(32), key, TaoBlobCrypto.sha256(cipher), 3))
            val legacy = TaoAttachment("file", "legacy.txt", "text/plain", TaoBlobCrypto.encode(byteArrayOf(4)))
            val list = listOf(attachment, legacy)
            val payload = JSONObject().put("kind", "tao-silence-message").put("text", "caption")
                .put("sync_recipient_account_id", "own").put("attachments", TaoAttachment.encode(list)).toString()
            val saved = TaoMessage("saved", "own", "caption", 1000, null, true, "pending", attachments = list)
            store.commit(TaoChatChanges(messages = listOf(saved)), queued = listOf(TaoOutboxEntry("saved", "own", TaoOutboxEntry.SAVED, "{}", payload, "caption")))
            assertEquals(list, store.messages("own").single().attachments)
            assertEquals(list.map { it.copy(data = "", blob = null) }, store.historySearchMessages("own").single().attachments)
            assertEquals(payload, store.outbox().single().payloadJson)
            store.commit(TaoChatChanges(messages = listOf(saved.copy(status = "sent", serverSequence = 10))), sent = listOf("saved"))
            assertTrue(store.outbox().isEmpty()) // Saved must not create a second self-copy.
            assertEquals(10L, store.messages("own").single().serverSequence)
            store.commit(TaoChatChanges(messages = listOf(TaoMessage("history", "own", "", 1000, 11, true, "sent", attachments = list))))
            assertEquals(list, store.messages("own").first { it.messageId == "history" }.attachments)
            assertEquals(list, TaoAttachment.decode(JSONObject(payload).getJSONArray("attachments")))
        } finally { store.close(); isolated.getDatabasePath("tao.db").delete() }
    }
    @Test fun baselineV3MigrationPreservesLegacyMessagesAndUnsentOutbox() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val path = java.io.File(context.cacheDir, "attachment-upgrade-test.db")
        path.delete()
        android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(path, null).use { old ->
            old.execSQL("CREATE TABLE messages(message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, outgoing INTEGER NOT NULL, status TEXT NOT NULL, origin_surface TEXT, origin_label TEXT)")
            old.execSQL("CREATE TABLE outbox(message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, envelope_json TEXT NOT NULL, self_sync INTEGER NOT NULL DEFAULT 0)")
            old.execSQL("INSERT INTO messages VALUES ('old', 'peer', 'retained history', 1000, NULL, 1, 'pending', NULL, NULL)")
            old.execSQL("INSERT INTO outbox VALUES ('old', 'peer', 'retained history', '{}', 0)")
            old.version = 3
        }
        try {
            TaoLocalStore(context, path.path).use { migrated ->
                assertEquals("retained history", migrated.messages("peer").single().text)
                assertTrue(migrated.historySearchMessages("peer").single().attachments.isEmpty())
                val entry = migrated.outbox().single()
                assertEquals("old", entry.id)
                assertEquals(TaoOutboxEntry.MESSAGE, entry.role) // queued before roles existed: a chat message
                assertEquals("retained history", migrated.loadChats().messages.single().text)
            }
        } finally { path.delete() }
    }

    @Test fun version5EditsFoldIntoTheirMessages() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val path = java.io.File(context.cacheDir, "edit-upgrade-test.db")
        path.delete()
        android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(path, null).use { old ->
            old.execSQL("CREATE TABLE contacts (account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT NOT NULL, encryption_public_key TEXT NOT NULL, signing_public_key TEXT NOT NULL, kind TEXT NOT NULL)")
            old.execSQL("CREATE TABLE messages (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, outgoing INTEGER NOT NULL, status TEXT NOT NULL, origin_surface TEXT, origin_label TEXT, attachments_json TEXT NOT NULL DEFAULT '[]', attachment_metadata_json TEXT NOT NULL DEFAULT '[]')")
            old.execSQL("CREATE TABLE outbox (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, envelope_json TEXT NOT NULL, self_sync INTEGER NOT NULL DEFAULT 0, payload_json TEXT)")
            old.execSQL("CREATE TABLE retained_message_edits (contact_id TEXT NOT NULL, target_message_id TEXT NOT NULL, outgoing INTEGER NOT NULL, text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, control_id TEXT NOT NULL, PRIMARY KEY(contact_id, target_message_id, outgoing))")
            old.execSQL("INSERT INTO contacts VALUES ('peer', 'Peer', 'enc', 'sign', 'person')")
            old.execSQL("INSERT INTO messages (message_id, contact_id, text, sent_at, server_sequence, outgoing, status) VALUES ('m', 'peer', 'typo', 1000, 1, 0, 'received')")
            old.execSQL("INSERT INTO retained_message_edits VALUES ('peer', 'm', 0, 'fixed', 2000, 2, 'edit')")
            old.execSQL("INSERT INTO outbox VALUES ('copy', 'peer', 'x', '{}', 1, NULL)")
            old.version = 5
        }
        try {
            TaoLocalStore(context, path.path).use { migrated ->
                val loaded = migrated.loadChats()
                assertEquals("fixed", loaded.messages.single().text)
                assertTrue(loaded.messages.single().edited)
                assertEquals("fixed", loaded.edits.single().text)
                assertEquals(TaoOutboxEntry.SYNC, migrated.outbox().single().role)
                assertEquals(false, loaded.contacts.single().iamSent)
                // docs/protocol.md "Account trust": a contact kept before trust was stored reads as e2e.
                assertEquals(TaoTrust.E2E, loaded.contacts.single().trust)
            }
        } finally { path.delete() }
    }

    @Test fun aServerTrustedContactKeepsItsTrust() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val path = java.io.File(context.cacheDir, "contact-trust-test.db")
        path.delete()
        try {
            TaoLocalStore(context, path.path).use { store ->
                store.commit(TaoChatChanges(contacts = listOf(TaoContact("admin", "Admin", "enc", "sign", "bot", trust = TaoTrust.SERVER),
                    TaoContact("peer", "Peer", "enc", "sign", "person"))), queued = emptyList())
            }
            TaoLocalStore(context, path.path).use { store ->
                assertEquals(mapOf("admin" to TaoTrust.SERVER, "peer" to TaoTrust.E2E), store.contacts().associate { it.accountId to it.trust })
            }
        } finally { path.delete() }
    }

    // Settings › Storage › Clear Local History: the messages and what points at them go; the rest stays.
    @Test fun clearingHistoryKeepsContactsPinsComposersAndTheOutbox() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val path = java.io.File(context.cacheDir, "clear-history-test.db")
        path.delete()
        try {
            TaoLocalStore(context, path.path).use { store ->
                val peer = TaoContact("peer", "Peer", "enc", "sign", "person")
                store.commit(TaoChatChanges(
                    contacts = listOf(peer, TaoContact("bot", "Bot", "enc", "sign", "bot")),
                    messages = listOf(TaoMessage("m", "peer", "hello", 1000, 1, false, "received"), TaoMessage("b", "bot", "hi", 1000, 2, false, "received")),
                    chatStates = mapOf("peer" to TaoChatState(1, "m", pinnedAt = 5), "bot" to TaoChatState(1, "b")),
                    appliedDeltas = listOf("delta"),
                    edits = listOf(TaoRetainedEdit("peer", "m", false, "edited", 2000, 3, "edit")),
                    threadNotices = mapOf("peer" to mapOf("m" to TaoThreadNotice(1, "r")))
                ), queued = listOf(TaoOutboxEntry("out", "peer", TaoOutboxEntry.MESSAGE, "{}", null, "on its way")))
                store.saveComposers(mapOf(TaoComposerKey("peer", null) to TaoComposerState("draft")))
                store.markSecretAnswered("secret")

                store.clearHistory()
                val loaded = store.loadChats()
                assertTrue(loaded.messages.isEmpty())
                assertEquals(emptyMap<String, Int>(), loaded.unread.filterValues { it > 0 })
                assertEquals(emptyMap<String, String>(), loaded.firstUnread)
                assertEquals(mapOf("peer" to 5L), loaded.pinned)
                assertTrue(loaded.appliedDeltas.isEmpty() && loaded.edits.isEmpty() && loaded.threadNotices.isEmpty())
                assertEquals(listOf("Bot", "Peer"), loaded.contacts.map { it.displayName })
                assertEquals("out", store.outbox().single().id)
                assertEquals("draft", store.composers().getValue(TaoComposerKey("peer", null)).text)
                assertEquals(setOf("secret"), store.answeredSecrets())
            }
        } finally { path.delete() }
    }

    @Test fun aTranscriptMadeHereReachesAStoredInlineNote() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val path = java.io.File(context.cacheDir, "transcript-test.db")
        path.delete()
        try {
            TaoLocalStore(context, path.path).use { store ->
                val peer = TaoContact("peer", "Peer", "enc", "sign", "person")
                val note = TaoAttachment("audio", "voice.m4a", "audio/mp4", TaoBlobCrypto.encode(byteArrayOf(1, 2, 3)))
                store.commit(TaoChatChanges(contacts = listOf(peer), messages = listOf(TaoMessage("n", "peer", "", 1000, 1, false, "received", attachments = listOf(note)))))
                // The engine holds the note as the store hands it over: named, its bytes left in the row.
                val engine = TaoChatEngine("own").apply { load(store.loadChats().contacts, store.loadChats().messages) }
                assertTrue(engine.messages("peer").single().attachments.single().isStoredInline)
                assertTrue(engine.setTranscript("peer", "n", 0, "On my way"))
                store.commit(engine.drainChanges())
                val stored = store.messages("peer").single().attachments.single()
                assertEquals("On my way", stored.description)
                assertEquals(note.data, stored.data)
                assertEquals("On my way", store.historySearchMessages("peer").single().attachments.single().description)
                assertEquals("On my way", store.loadChats().messages.single().attachments.single().description)
            }
        } finally { path.delete() }
    }
}
