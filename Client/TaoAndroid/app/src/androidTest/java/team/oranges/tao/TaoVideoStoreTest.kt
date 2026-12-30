package team.oranges.tao

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The local cache keeps what videos carry: a contact's video avatar (store version 9) and a video's poster, length and size. */
class TaoVideoStoreTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val name = "video-store-test.db"

    @Test fun aStoreFromBeforeVideoAvatarsStillLoadsItsContacts() {
        val path = context.getDatabasePath(name).apply { delete(); parentFile?.mkdirs() }
        SQLiteDatabase.openOrCreateDatabase(path, null).use { old ->
            old.execSQL("""CREATE TABLE contacts (account_id TEXT PRIMARY KEY NOT NULL, display_name TEXT NOT NULL, encryption_public_key TEXT NOT NULL,
                signing_public_key TEXT NOT NULL, kind TEXT NOT NULL, avatar_json TEXT, iam_sent INTEGER NOT NULL DEFAULT 0)""")
            // A version 8 store has its messages (later versions add columns to them), outbox, composers and per-chat state too;
            // TaoLocalStoreUpgradeTest opens a store of every version.
            old.execSQL("""CREATE TABLE messages (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL,
                sent_at INTEGER NOT NULL, server_sequence INTEGER, outgoing INTEGER NOT NULL, status TEXT NOT NULL, origin_surface TEXT,
                origin_label TEXT, attachments_json TEXT NOT NULL DEFAULT '[]', attachment_metadata_json TEXT NOT NULL DEFAULT '[]',
                transport_message_id TEXT, thread_root_id TEXT, reactions_json TEXT NOT NULL DEFAULT '{}', read_by_json TEXT NOT NULL DEFAULT '[]',
                edited INTEGER NOT NULL DEFAULT 0, streaming INTEGER NOT NULL DEFAULT 0, stream_position_json TEXT, secret_request_json TEXT,
                forwarded_from_json TEXT, buttons_used INTEGER NOT NULL DEFAULT 0)""")
            old.execSQL("""CREATE TABLE outbox (message_id TEXT PRIMARY KEY NOT NULL, contact_id TEXT NOT NULL, text TEXT NOT NULL,
                envelope_json TEXT NOT NULL, self_sync INTEGER NOT NULL DEFAULT 0, payload_json TEXT, role TEXT)""")
            old.execSQL("CREATE TABLE chat_state (contact_id TEXT PRIMARY KEY NOT NULL, unread INTEGER NOT NULL, first_unread TEXT, pinned_at INTEGER)")
            old.execSQL("CREATE TABLE applied_deltas (envelope_id TEXT PRIMARY KEY NOT NULL)")
            old.execSQL("CREATE TABLE answered_secrets (request_id TEXT PRIMARY KEY NOT NULL)")
            old.execSQL("""CREATE TABLE retained_message_edits (contact_id TEXT NOT NULL, target_message_id TEXT NOT NULL, outgoing INTEGER NOT NULL,
                text TEXT NOT NULL, sent_at INTEGER NOT NULL, server_sequence INTEGER, control_id TEXT NOT NULL,
                PRIMARY KEY(contact_id, target_message_id, outgoing))""")
            old.execSQL("""CREATE TABLE composers (contact_id TEXT NOT NULL, thread_root_id TEXT NOT NULL DEFAULT '', text TEXT NOT NULL,
                editing_id TEXT, pre_edit_text TEXT, staged_json TEXT, PRIMARY KEY(contact_id, thread_root_id))""")
            old.execSQL("""CREATE TABLE thread_notices (contact_id TEXT NOT NULL, root_id TEXT NOT NULL, count INTEGER NOT NULL,
                latest_reply_id TEXT NOT NULL, PRIMARY KEY(contact_id, root_id))""")
            old.insert("contacts", null, ContentValues().apply {
                put("account_id", "peer"); put("display_name", "Peer"); put("encryption_public_key", "e"); put("signing_public_key", "s"); put("kind", "person")
            })
            old.version = 8
        }
        val store = TaoLocalStore(context, path.path)
        try {
            val peer = store.contacts().single()
            assertEquals("Peer", peer.displayName)
            assertNull(peer.avatarVideo)
            val video = TaoAvatarVideo("video/mp4", "f".repeat(64), 812_345)
            store.commit(TaoChatChanges(contacts = listOf(peer.copy(avatarVideo = video))))
            assertEquals(video, store.contacts().single().avatarVideo)
            store.commit(TaoChatChanges(contacts = listOf(peer)))
            assertNull(store.contacts().single().avatarVideo)
        } finally { store.close(); path.delete() }
    }

    @Test fun aVideoKeepsItsPosterLengthAndSizeButSearchDoesNot() {
        val path = context.getDatabasePath(name).apply { delete() }
        val store = TaoLocalStore(context, path.path)
        try {
            val (cipher, key) = TaoBlobCrypto.encrypt(byteArrayOf(1, 2, 3))
            val video = TaoAttachment("video", "clip.mp4", "video/mp4", blob = TaoBlobDescriptor("a".repeat(32), key, TaoBlobCrypto.sha256(cipher), 3),
                poster = TaoPoster("image/jpeg", "AAAA"), durationMs = 12_480, width = 720, height = 1280)
            store.commit(TaoChatChanges(messages = listOf(TaoMessage("m", "peer", "", 1000, 1, false, "received", attachments = listOf(video)))))
            assertEquals(video, store.messages("peer").single().attachments.single())
            assertEquals(video.copy(blob = null, poster = null), store.historySearchMessages("peer").single().attachments.single())
        } finally { store.close(); path.delete() }
    }
}
