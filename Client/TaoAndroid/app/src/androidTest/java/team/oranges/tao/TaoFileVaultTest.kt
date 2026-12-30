package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.util.UUID

class TaoFileVaultTest {
    private val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())

    @Test fun capabilityBackfillAndStableRetryEnvelope() {
        assertNull(TaoFileVaultConfig.advertised(JSONObject("{\"file_vault\":{\"account_id\":\"vault\"}}")))
        val config = TaoFileVaultConfig.advertised(JSONObject("{\"capabilities\":[\"file-vault\"],\"file_vault\":{\"account_id\":\"vault\",\"label\":\"household\"}}"))
        assertEquals("household", config!!.label)
        val context = ApplicationProvider.getApplicationContext<Context>()
        val root = File(context.cacheDir, "vault-test-" + UUID.randomUUID()).apply { mkdirs() }
        try {
            val blob = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 3)
            val file = TaoAttachment("file", "private.pdf", "application/pdf", blob = blob)
            val saved = TaoMessage("saved-client", "own", "do not share this note", 1792562866670, 1, true, "sent", attachments = listOf(file, file, TaoAttachment("file", "inline.txt", "text/plain", data = "aW5saW5l")))
            val path = File(root, "jobs.json")
            var journal = TaoFileVaultJournal(path, sealer)
            journal.enqueue(listOf(saved, saved.copy(contactId = "peer"), saved.copy(outgoing = false)), "own")
            assertEquals(listOf(blob.fileId), journal.pendingIds)
            val payload = JSONObject(journal.payload(blob.fileId))
            assertEquals("saved-client", payload.getString("source_message_id"))
            assertEquals(1792562866670, payload.getLong("saved_at"))
            assertTrue(payload.getBoolean("quiet"))
            assertEquals("", payload.getJSONObject("attachment").getString("data"))
            assertFalse(payload.has("text"))
            journal.rememberEnvelope(blob.fileId, JSONObject().put("message_id", "stable-envelope"))
            journal = TaoFileVaultJournal(path, sealer)
            assertEquals("stable-envelope", journal.envelope(blob.fileId)!!.getString("message_id"))
            journal.finish(blob.fileId, shared = true)
            journal.enqueue(listOf(saved), "own")
            assertTrue(journal.pendingIds.isEmpty())
            assertEquals(1, journal.completedCount)
        } finally { root.deleteRecursively() }
    }

    @Test fun onlyLocalIntakeOrExplicitOnBackfillsAndDesiredOffPersists() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val root = File(context.cacheDir, "vault-policy-" + UUID.randomUUID()).apply { mkdirs() }
        try {
            val blob = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 3)
            val message = TaoMessage("saved-client", "own", "private note", 1792562866670, 1, true, "sent",
                attachments = listOf(TaoAttachment("file", "file.pdf", "application/pdf", blob = blob)))
            val candidates = TaoFileVaultJournal.candidates(listOf(message), "own")
            val book = TaoFileVaultDeviceState(File(root, "device.json"), sealer)
            val first = TaoFileVaultJournal(File(root, "vault-A.json"), sealer)
            book.stage(first, true, "vault-A")
            assertTrue(first.pendingIds.isEmpty()) // Enabling elsewhere/new device does NOT scan retained history.
            book.desire(true, "vault-A", candidates)
            val wanted = book.snapshot().getJSONObject("desired")
            book.confirm(wanted.getString("revision"), "vault-B")
            val changed = TaoFileVaultJournal(File(root, "vault-B.json"), sealer)
            book.stage(changed, true, "vault-B")
            assertTrue(changed.pendingIds.isEmpty()) // A changed vault cannot inherit an old full-history backfill.
            book.noteLocal(candidates)
            book.stage(changed, true, "vault-B")
            assertEquals(listOf(blob.fileId), changed.pendingIds)
            book.desire(false, "vault-B", emptyList())
            val restarted = TaoFileVaultDeviceState(File(root, "device.json"), sealer)
            assertFalse(restarted.snapshot().getJSONObject("desired").getBoolean("enabled"))
            assertEquals(0, restarted.snapshot().optJSONObject("local")?.length() ?: 0)
        } finally { root.deleteRecursively() }
    }

    @Test fun incomingGrantNeverDiscoversContactOrStoresVisibleMessage() = runBlocking {
        fun identity(seed: Int) = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
            .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
            .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString())
        val context = ApplicationProvider.getApplicationContext<Context>()
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        identity(1).use { me -> identity(2).use { vault ->
            val own = me.publicIdentity()
            identityStore.saveServerUrl("https://file-vault.invalid")
            identityStore.saveIdentity(me)
            try {
                val repository = TaoRepository(TaoAccountScope.primary(context))
                repository.initialize()
                val plaintext = "{\"version\":\"v1\",\"kind\":\"tao-silence-file-grant\",\"attachment\":null}"
                val encrypted = vault.createMessageEnvelope("vault-device", own.accountId, own.encryptionPublicKey, plaintext, "suppress", null)
                val envelope = RemoteEnvelope(encrypted.messageId, encrypted.senderAccountId, encrypted.senderDeviceId,
                    encrypted.recipientAccountId, encrypted.sentAt, encrypted.nonce, encrypted.ciphertext, encrypted.envelopeSignature, 1, null,
                    version = encrypted.version)
                assertFalse(TaoChatEngine(own.accountId).needsDiscovery(envelope, TaoWire.decode(plaintext)))
                repository.ingestEnvelopes(listOf(envelope), live = true)
                assertTrue(repository.state.value.chats.isEmpty())
                assertTrue(repository.localHistorySearchMessages().isEmpty())
            } finally {
                identityStore.removeIdentity()
                context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
            }
        } }
    }
}
