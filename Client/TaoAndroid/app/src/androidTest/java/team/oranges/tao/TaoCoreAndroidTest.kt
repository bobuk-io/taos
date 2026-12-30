package team.oranges.tao

import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import team.oranges.tao.core.TaoIdentity

@RunWith(AndroidJUnit4::class)
class TaoCoreAndroidTest {
    @Test
    fun localHistoryKeepsServerOrderAndRetryableOutbox() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.deleteDatabase("tao.db")
        val store = TaoLocalStore(context)
        try {
            val queued = TaoMessage("outgoing", "contact", "Queued", 3, null, true, "pending")
            store.commit(
                TaoChatChanges(messages = listOf(
                    TaoMessage("later", "contact", "Later", 2, 20, false, "received"),
                    TaoMessage("earlier", "contact", "Earlier", 1, 10, false, "received"),
                    queued
                )),
                queued = listOf(TaoOutboxEntry("outgoing", "contact", TaoOutboxEntry.MESSAGE, "{}", "{\"kind\":\"tao-silence-message\"}", "Queued"))
            )

            val pending = store.outbox().single()
            assertEquals("outgoing", pending.id)
            assertEquals(TaoOutboxEntry.MESSAGE, pending.role)
            // Accepted: marked sent and its self-sync copy queued, in one transaction.
            store.commit(TaoChatChanges(messages = listOf(queued.copy(status = "sent", serverSequence = 30))), sent = listOf("outgoing"),
                queued = listOf(TaoOutboxEntry("sync", "contact", TaoOutboxEntry.SYNC, "{}")))

            val messages = store.messages("contact")
            assertEquals(listOf("earlier", "later", "outgoing"), messages.map { it.messageId })
            assertEquals(30L, messages.last().serverSequence)
            assertEquals("sent", messages.last().status)
            assertEquals(TaoOutboxEntry.SYNC, store.outbox().single().role)
            store.commit(TaoChatChanges(), sent = listOf("sync"))
            assertEquals(0, store.outbox().size)
        } finally {
            store.close()
            context.deleteDatabase("tao.db")
        }
    }

    @Test
    fun theEngineStateSurvivesAReload() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.deleteDatabase("tao.db")
        val store = TaoLocalStore(context)
        try {
            val message = TaoMessage("m", "peer", "Hello", 1_800_000_000_000L, 4, true, "sent",
                origin = TaoMessageOrigin("browser", "Chrome"), transportMessageId = "t", threadRootId = "root",
                reactions = mapOf("👍" to setOf("peer", "me")), readBy = setOf("peer"), edited = true,
                streamPosition = TaoStreamPosition(1_800_000_000_000L, 4), secretRequest = TaoSecretRequest("r", "PIN", null),
                forwardedFrom = TaoForwardOrigin("someone", "Someone"), buttonsUsed = true)
            store.commit(TaoChatChanges(
                messages = listOf(message),
                contacts = listOf(TaoContact("peer", "Peer", "enc", "sign", "bot", iamSent = true)),
                chatStates = mapOf("peer" to TaoChatState(2, "m")),
                appliedDeltas = listOf("delta"),
                edits = listOf(TaoRetainedEdit("peer", "m", true, "Hello", 1_800_000_000_000L, 9, "edit"))
            ))
            store.markSecretAnswered("r")
            val loaded = store.loadChats()
            assertEquals(message, loaded.messages.single())
            assertEquals(true, loaded.contacts.single().iamSent)
            assertEquals(mapOf("peer" to 2), loaded.unread)
            assertEquals(mapOf("peer" to "m"), loaded.firstUnread)
            assertEquals(listOf("delta"), loaded.appliedDeltas)
            assertEquals(9L, loaded.edits.single().sequence)
            assertEquals(setOf("r"), store.answeredSecrets())
            // A contact removed on another device takes its chat with it.
            store.commit(TaoChatChanges(removedContacts = listOf("peer"), chatStates = mapOf("peer" to TaoChatState(0, null))))
            assertEquals(emptyList<TaoMessage>(), store.messages("peer"))
            assertEquals(emptyList<TaoContact>(), store.contacts())
        } finally {
            store.close()
            context.deleteDatabase("tao.db")
        }
    }

    @Test
    fun aVersion6CacheGainsPinsAndComposersInPlace() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.deleteDatabase("tao.db")
        // The cache as version 6 left it on a phone: a chat with an unread message.
        android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(context.getDatabasePath("tao.db"), null).use { old ->
            listOf(
                "CREATE TABLE contacts (account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT NOT NULL, encryption_public_key TEXT NOT NULL, " +
                    "signing_public_key TEXT NOT NULL, kind TEXT NOT NULL, avatar_json TEXT, iam_sent INTEGER NOT NULL DEFAULT 0)",
                "CREATE TABLE messages (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, sent_at INTEGER NOT NULL, " +
                    "server_sequence INTEGER, outgoing INTEGER NOT NULL, status TEXT NOT NULL, origin_surface TEXT, origin_label TEXT, " +
                    "attachments_json TEXT NOT NULL DEFAULT '[]', attachment_metadata_json TEXT NOT NULL DEFAULT '[]', transport_message_id TEXT, " +
                    "thread_root_id TEXT, reactions_json TEXT NOT NULL DEFAULT '{}', read_by_json TEXT NOT NULL DEFAULT '[]', edited INTEGER NOT NULL DEFAULT 0, " +
                    "streaming INTEGER NOT NULL DEFAULT 0, stream_position_json TEXT, secret_request_json TEXT, forwarded_from_json TEXT, " +
                    "buttons_used INTEGER NOT NULL DEFAULT 0)",
                "CREATE TABLE outbox (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, envelope_json TEXT NOT NULL, " +
                    "self_sync INTEGER NOT NULL DEFAULT 0, payload_json TEXT, role TEXT)",
                "CREATE TABLE retained_message_edits (contact_id TEXT NOT NULL, target_message_id TEXT NOT NULL, outgoing INTEGER NOT NULL, " +
                    "text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, control_id TEXT NOT NULL, PRIMARY KEY(contact_id, target_message_id, outgoing))",
                "CREATE TABLE chat_state (contact_id TEXT PRIMARY KEY NOT NULL, unread INTEGER NOT NULL, first_unread TEXT)",
                "CREATE TABLE applied_deltas (envelope_id TEXT PRIMARY KEY NOT NULL)",
                "CREATE TABLE answered_secrets (request_id TEXT PRIMARY KEY NOT NULL)",
                "INSERT INTO contacts (account_id, display_name, encryption_public_key, signing_public_key, kind) VALUES ('peer', 'Peer', 'enc', 'sign', 'person')",
                "INSERT INTO messages (message_id, contact_id, text, sent_at, outgoing, status) VALUES ('m', 'peer', 'Hello', 1800000000000, 0, 'received')",
                "INSERT INTO chat_state (contact_id, unread, first_unread) VALUES ('peer', 1, 'm')",
                "PRAGMA user_version = 6"
            ).forEach(old::execSQL)
        }
        val store = TaoLocalStore(context)
        try {
            val upgraded = store.loadChats()
            assertEquals("Hello", upgraded.messages.single().text)
            assertEquals(mapOf("peer" to 1), upgraded.unread)
            assertEquals(mapOf("peer" to "m"), upgraded.firstUnread)
            assertEquals(emptyMap<String, Long>(), upgraded.pinned)
            assertEquals(emptyMap<TaoComposerKey, TaoComposerState>(), store.composers())
            // Pins and composers now persist; a chat that is only pinned keeps its row.
            store.commit(TaoChatChanges(chatStates = mapOf("peer" to TaoChatState(0, null, 42L))))
            val draft = TaoComposerState(text = "Edited text", editingId = "m", preEditText = "Half a thought",
                staged = listOf(TaoPickedFile(android.net.Uri.parse("content://picker/1"), "a.pdf", "application/pdf"),
                    TaoPickedFile(android.net.Uri.parse("content://picker/2"), "b.jpg", "image/jpeg")))
            store.saveComposers(mapOf(TaoComposerKey("peer") to draft, TaoComposerKey("peer", "m") to TaoComposerState(text = "In the thread")))
            val reloaded = store.loadChats()
            assertEquals(mapOf("peer" to 42L), reloaded.pinned)
            assertEquals(emptyMap<String, Int>(), reloaded.unread.filterValues { it > 0 })
            assertEquals(mapOf(TaoComposerKey("peer") to draft, TaoComposerKey("peer", "m") to TaoComposerState(text = "In the thread")), store.composers())
            store.saveComposers(mapOf(TaoComposerKey("peer", "m") to TaoComposerState()))
            assertEquals(setOf(TaoComposerKey("peer")), store.composers().keys)
            // A contact removed elsewhere takes its pin and composers with it.
            store.commit(TaoChatChanges(removedContacts = listOf("peer"), chatStates = mapOf("peer" to TaoChatState(0, null))))
            assertEquals(emptyMap<String, Long>(), store.loadChats().pinned)
            assertEquals(emptyMap<TaoComposerKey, TaoComposerState>(), store.composers())
        } finally {
            store.close()
            context.deleteDatabase("tao.db")
        }
    }

    @Test
    fun aVersion7CacheGainsThreadNoticesInPlace() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.deleteDatabase("tao.db")
        // The cache as version 7 left it on a phone: a pinned chat with an unread message and a draft.
        android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(context.getDatabasePath("tao.db"), null).use { old ->
            listOf(
                "CREATE TABLE contacts (account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT NOT NULL, encryption_public_key TEXT NOT NULL, " +
                    "signing_public_key TEXT NOT NULL, kind TEXT NOT NULL, avatar_json TEXT, iam_sent INTEGER NOT NULL DEFAULT 0)",
                "CREATE TABLE messages (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, sent_at INTEGER NOT NULL, " +
                    "server_sequence INTEGER, outgoing INTEGER NOT NULL, status TEXT NOT NULL, origin_surface TEXT, origin_label TEXT, " +
                    "attachments_json TEXT NOT NULL DEFAULT '[]', attachment_metadata_json TEXT NOT NULL DEFAULT '[]', transport_message_id TEXT, " +
                    "thread_root_id TEXT, reactions_json TEXT NOT NULL DEFAULT '{}', read_by_json TEXT NOT NULL DEFAULT '[]', edited INTEGER NOT NULL DEFAULT 0, " +
                    "streaming INTEGER NOT NULL DEFAULT 0, stream_position_json TEXT, secret_request_json TEXT, forwarded_from_json TEXT, " +
                    "buttons_used INTEGER NOT NULL DEFAULT 0)",
                "CREATE TABLE outbox (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL, envelope_json TEXT NOT NULL, " +
                    "self_sync INTEGER NOT NULL DEFAULT 0, payload_json TEXT, role TEXT)",
                "CREATE TABLE retained_message_edits (contact_id TEXT NOT NULL, target_message_id TEXT NOT NULL, outgoing INTEGER NOT NULL, " +
                    "text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, control_id TEXT NOT NULL, PRIMARY KEY(contact_id, target_message_id, outgoing))",
                "CREATE TABLE chat_state (contact_id TEXT PRIMARY KEY NOT NULL, unread INTEGER NOT NULL, first_unread TEXT, pinned_at INTEGER)",
                "CREATE TABLE applied_deltas (envelope_id TEXT PRIMARY KEY NOT NULL)",
                "CREATE TABLE answered_secrets (request_id TEXT PRIMARY KEY NOT NULL)",
                "CREATE TABLE composers (contact_id TEXT NOT NULL, thread_root_id TEXT NOT NULL DEFAULT '', text TEXT NOT NULL, " +
                    "editing_id TEXT, pre_edit_text TEXT, staged_json TEXT, PRIMARY KEY(contact_id, thread_root_id))",
                "INSERT INTO contacts (account_id, display_name, encryption_public_key, signing_public_key, kind) VALUES ('peer', 'Peer', 'enc', 'sign', 'person')",
                "INSERT INTO messages (message_id, contact_id, text, sent_at, outgoing, status) VALUES ('m', 'peer', 'Hello', 1800000000000, 0, 'received')",
                "INSERT INTO chat_state (contact_id, unread, first_unread, pinned_at) VALUES ('peer', 1, 'm', 42)",
                // A single staged file, as the tray kept one before a message carried several.
                "INSERT INTO composers (contact_id, text, staged_json) VALUES ('peer', 'Half a thought', " +
                    "'{\"uri\":\"content://picker/1\",\"filename\":\"a.pdf\",\"mime_type\":\"application/pdf\"}')",
                "PRAGMA user_version = 7"
            ).forEach(old::execSQL)
        }
        val store = TaoLocalStore(context)
        try {
            val upgraded = store.loadChats()
            assertEquals("Hello", upgraded.messages.single().text)
            assertEquals(mapOf("peer" to 1), upgraded.unread)
            assertEquals(mapOf("peer" to 42L), upgraded.pinned)
            assertEquals(mapOf(TaoComposerKey("peer") to TaoComposerState(text = "Half a thought",
                staged = listOf(TaoPickedFile(android.net.Uri.parse("content://picker/1"), "a.pdf", "application/pdf")))), store.composers())
            assertEquals(emptyMap<String, Map<String, TaoThreadNotice>>(), upgraded.threadNotices)
            // Thread notices now persist, replaced per chat as they change.
            store.commit(TaoChatChanges(threadNotices = mapOf("peer" to mapOf("m" to TaoThreadNotice(2, "r2"), "n" to TaoThreadNotice(1, "r3")))))
            assertEquals(mapOf("peer" to mapOf("m" to TaoThreadNotice(2, "r2"), "n" to TaoThreadNotice(1, "r3"))), store.loadChats().threadNotices)
            store.commit(TaoChatChanges(threadNotices = mapOf("peer" to mapOf("n" to TaoThreadNotice(1, "r3")))))
            assertEquals(mapOf("peer" to mapOf("n" to TaoThreadNotice(1, "r3"))), store.loadChats().threadNotices)
            // A contact removed elsewhere takes its notices with it.
            store.commit(TaoChatChanges(removedContacts = listOf("peer")))
            assertEquals(emptyMap<String, Map<String, TaoThreadNotice>>(), store.loadChats().threadNotices)
        } finally {
            store.close()
            context.deleteDatabase("tao.db")
        }
    }

    @Test
    fun aMarkedCopyNeverOverwritesStoredInlineBytes() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.deleteDatabase("tao.db")
        val store = TaoLocalStore(context)
        try {
            val photo = TaoAttachment("image", "p.png", "image/png", data = "AAAA")
            val message = TaoMessage("m", "peer", "", 1, 1, false, "received", attachments = listOf(photo))
            store.commit(TaoChatChanges(messages = listOf(message)))
            val held = store.loadChats().messages.single()
            assertTrue(held.attachments.single().isStoredInline)
            // A reaction lands on the copy in memory; the row keeps its bytes.
            store.commit(TaoChatChanges(messages = listOf(held.copy(reactions = mapOf("👍" to setOf("me"))))))
            assertEquals(listOf(photo), store.attachments("peer", "m"))
            assertEquals(mapOf("👍" to setOf("me")), store.messages("peer").single().reactions)
        } finally {
            store.close()
            context.deleteDatabase("tao.db")
        }
    }

    @Test
    fun aNewAccountRegistersAndMovesThroughItsTransferLink() {
        TaoIdentity.generate().use { created ->
            val account = created.publicIdentity()
            val registration = org.json.JSONObject(created.registrationJson("Android"))
            assertEquals(account.signingPublicKey, registration.getString("signing_public_key"))
            val link = created.transferLink("android-device", "Pixel", "https://taos.example/", "")
            assertTrue(link.startsWith("taos://transfer-account?payload="))
            // The link carries the account's server, normalized (docs/protocol.md "Account Transfer QR").
            val info = team.oranges.tao.core.readTransferPayload(link)
            assertEquals(account.accountId, info.accountId)
            assertEquals("https://taos.example", info.serverUrl)
            TaoIdentity.importTransferQr(link).use { moved -> assertEquals(account.accountId, moved.publicIdentity().accountId) }
        }
    }

    @Test
    fun importsSignsAndEncryptsThroughAndroidJna() {
        val identity = TaoIdentity.importRawJson(
            """{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}"""
        )
        try {
            val publicIdentity = identity.publicIdentity()
            assertEquals("AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO", publicIdentity.accountId)

            val signedRequest = identity.signRequest(
                "GET",
                "/v1/roster",
                byteArrayOf(),
                "android-test-device"
            )
            assertEquals(publicIdentity.accountId, signedRequest.accountId)
            assertFalse(signedRequest.signature.isBlank())

            val envelope = identity.createMessageEnvelope(
                "android-test-device",
                publicIdentity.accountId,
                publicIdentity.encryptionPublicKey,
                "Android/JNA smoke test",
                null,
                null
            )
            assertEquals(
                "Android/JNA smoke test",
                identity.decryptEnvelope(envelope)
            )

            val store = TaoIdentityStore(TaoAccountScope.primary(ApplicationProvider.getApplicationContext()))
            store.saveIdentity(identity)
            val restored = checkNotNull(store.loadIdentity())
            try {
                assertEquals(publicIdentity.accountId, restored.publicIdentity().accountId)
            } finally {
                restored.close()
                store.removeIdentity()
            }
        } finally {
            identity.close()
        }
    }
}
