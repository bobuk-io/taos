package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.async
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.After
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import team.oranges.tao.core.MessageEnvelopeData

class TaoRepositoryIntegrationTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"
    private val identities = mutableListOf<TaoIdentity>()
    private fun identity(seed: Int): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
        .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
        .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString()).also { identities += it }
    /** The transfer link another device of [identity] would show: it carries the server the account lives on. */
    private fun transfer(identity: TaoIdentity, serverUrl: String = server) = identity.transferLink("other-device", "Other", serverUrl, "")
    private fun remote(identity: TaoIdentity): RemoteContact = identity.publicIdentity().let { RemoteContact(it.accountId, "Contact", it.encryptionPublicKey, it.signingPublicKey, "person") }
    private fun MessageEnvelopeData.remote(sequence: Long) = RemoteEnvelope(messageId, senderAccountId, senderDeviceId, recipientAccountId, sentAt, nonce, ciphertext, envelopeSignature, sequence, chatId, version = version)
    private fun metadata(message: TaoMessage) = message.attachments.joinToString("\n") { it.filename + " " + (it.description ?: "") }
    private fun clean() {
        TaoIdentityStore(TaoAccountScope.primary(context)).removeIdentity()
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }
    @Before fun setup() { clean(); TaoIdentityStore(TaoAccountScope.primary(context)).saveServerUrl(server) }

    /** A store holding one contact and one queued message, as an account leaves it. */
    private fun TaoLocalStore.seed(peer: RemoteContact, name: String, id: String, text: String, envelope: String) = commit(
        TaoChatChanges(
            contacts = listOf(TaoContact(peer.accountId, name, peer.encryptionPublicKey, peer.signingPublicKey, "person")),
            messages = listOf(TaoMessage(id, peer.accountId, text, 1000, null, true, "pending"))
        ),
        queued = listOf(TaoOutboxEntry(id, peer.accountId, TaoOutboxEntry.MESSAGE, envelope, null, text))
    )
    @After fun teardown() { clean(); identities.forEach { it.close() } }

    @Test fun pausedBootstrapCannotReinstallAAfterImportB() = runBlocking {
        val a = identity(1); val b = identity(3); val peer = remote(identity(7))
        TaoIdentityStore(TaoAccountScope.primary(context)).saveIdentity(a)
        TaoLocalStore(context).use { old -> old.seed(peer, "Shared", "A-outbox", "private-only-A", "pending-A") }
        val opened = kotlinx.coroutines.CompletableDeferred<Unit>()
        val release = kotlinx.coroutines.CompletableDeferred<Unit>()
        val repository = TaoRepository(TaoAccountScope.primary(context)) { account ->
            if (account == a.publicIdentity().accountId) { opened.complete(Unit); release.await() }
        }
        val startup = async { repository.initialize() }
        kotlinx.coroutines.withTimeout(20000) { opened.await() }
        val importing = async { repository.importAccount(transfer(b)) }
        kotlinx.coroutines.delay(100)
        assertFalse(importing.isCompleted) // Import cannot publish while A's bootstrap owns the gate.
        release.complete(Unit)
        kotlinx.coroutines.withTimeout(20000) { startup.await(); importing.await() }
        assertEquals(b.publicIdentity().accountId, repository.state.value.accountId)
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "private-only-A").isEmpty())
        val bPath = TaoStoreScope.database(context.getDatabasePath("tao.db"), server, b.publicIdentity().accountId)
        TaoLocalStore(context, bPath.path).use { bound -> assertTrue(bound.outbox().isEmpty()) }
        repository.openChat(b.publicIdentity().accountId) // Saved Messages
        repository.sendMessage("queued-only-B")
        TaoLocalStore(context, bPath.path).use { bound -> assertEquals("queued-only-B", bound.outbox().single().text) }
        TaoLocalStore(context).use { old -> assertEquals("A-outbox", old.outbox().single().id) }
        repository.initialize() // A late/repeated bootstrap cannot replace the imported binding either.
        assertEquals(b.publicIdentity().accountId, repository.state.value.accountId)
    }

    @Test fun importBeforeBootstrapClaimsPersistedAAndLateInitializeKeepsB() = runBlocking {
        val a = identity(1); val b = identity(3); val peer = remote(identity(7))
        TaoIdentityStore(TaoAccountScope.primary(context)).saveIdentity(a)
        TaoLocalStore(context).use { old -> old.seed(peer, "Shared", "pre-bootstrap-A", "private-only-A", "pending-A") }
        val repository = TaoRepository(TaoAccountScope.primary(context))
        repository.importAccount(transfer(b))
        repository.initialize()
        assertEquals(b.publicIdentity().accountId, repository.state.value.accountId)
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "private-only-A").isEmpty())
        assertEquals(context.getDatabasePath("tao.db"), TaoStoreScope.database(context.getDatabasePath("tao.db"), server, a.publicIdentity().accountId))
        TaoLocalStore(context).use { old -> assertEquals("pre-bootstrap-A", old.outbox().single().id) }
    }

    @Test fun providerSwitchPreservesClaimedLegacyHistoryAndIsolatesSharedPeer() = runBlocking {
        val a = identity(1); val b = identity(3); val peer = identity(7); val contact = remote(peer)
        TaoIdentityStore(TaoAccountScope.primary(context)).saveIdentity(a)
        TaoLocalStore(context).use { old -> old.seed(contact, "Shared peer", "private-A", "only account A", "pending-A") }
        val repository = TaoRepository(TaoAccountScope.primary(context))
        repository.initialize()
        assertEquals(1, taoHistorySearch(repository.localHistorySearchMessages(), "account A").size)
        repository.importAccount(transfer(b))
        val bPath = TaoStoreScope.database(context.getDatabasePath("tao.db"), server, b.publicIdentity().accountId)
        TaoLocalStore(context, bPath.path).use { store ->
            store.commit(TaoChatChanges(
                contacts = listOf(TaoContact(contact.accountId, "Shared peer", contact.encryptionPublicKey, contact.signingPublicKey, "person")),
                messages = listOf(TaoMessage("private-B", contact.accountId, "only account B", 1000, 1, false, "received"))
            ))
        }
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "account A").isEmpty())
        assertEquals(1, taoHistorySearch(repository.localHistorySearchMessages(), "account B").size)
        repository.importAccount(transfer(a))
        assertEquals(1, taoHistorySearch(repository.localHistorySearchMessages(), "account A").size)
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "account B").isEmpty())
        TaoLocalStore(context).use { assertEquals("private-A", it.outbox().single().id) }
        repository.importAccount(transfer(a, "https://127.0.0.1:10"))
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "account A").isEmpty())
    }

    @Test fun siblingSavedEnvelopeMetadataAndCurrentEditsReachRealProvider() = runBlocking {
        val own = identity(1); val peer = identity(7); val me = own.publicIdentity()
        TaoIdentityStore(TaoAccountScope.primary(context)).saveIdentity(own)
        val repository = TaoRepository(TaoAccountScope.primary(context)); repository.initialize(); repository.openChat(me.accountId)
        val attachment = TaoAttachment("audio", "filename-only.m4a", "audio/mp4", description = "transcript-only phrase",
            blob = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 0))
        val payload = JSONObject().put("version", "v1").put("kind", "tao-silence-message").put("text", "old-unique-caption")
            .put("client_message_id", "saved-client-id").put("sync_recipient_account_id", me.accountId).put("attachments", TaoAttachment.encode(listOf(attachment)))
        val original = own.createMessageEnvelope("sibling-device", me.accountId, me.encryptionPublicKey, payload.toString(), "suppress", null).remote(10)
        repository.ingestEnvelopes(listOf(original), live = false)
        val snapshot = repository.localHistorySearchMessages()
        assertEquals(1, taoHistorySearch(snapshot, "filename-only", additionalMetadata = ::metadata).size)
        assertEquals(1, taoHistorySearch(snapshot, "transcript-only", additionalMetadata = ::metadata).size)
        assertEquals("", snapshot.single().attachments.single().data)
        assertNull(snapshot.single().attachments.single().blob) // Search projection excludes file keys/bodies.
        assertEquals(attachment, repository.state.value.openMessages.single().attachments.single())
        suspend fun edit(sender: TaoIdentity, text: String, sequence: Long, target: String = "saved-client-id") {
            val control = JSONObject().put("version", "v1").put("kind", "tao-silence-edit").put("text", text)
                .put("target_client_message_id", target).put("sync_recipient_account_id", me.accountId)
                .put("edited_at", 1_790_000_000_000L + sequence) // The latest `edited_at` stands, whatever came last.
            val envelope = sender.createMessageEnvelope("sibling-device", me.accountId, me.encryptionPublicKey, control.toString(), "suppress", null).remote(sequence)
            repository.ingestEnvelopes(listOf(envelope), live = false)
        }
        edit(peer, "forged", 11)
        assertEquals(1, taoHistorySearch(repository.localHistorySearchMessages(), "old-unique").size)
        edit(own, "replacement-unique-caption", 20)
        repository.ingestEnvelopes(listOf(original), live = false) // Replayed original never resurrects old text.
        edit(own, "older-edit", 15)
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "old-unique").isEmpty())
        assertEquals(1, taoHistorySearch(repository.localHistorySearchMessages(), "replacement-unique").size)
        assertEquals("replacement-unique-caption", repository.state.value.openMessages.single().text)
        // The newest edit can arrive before its original message during history hydration.
        edit(own, "early-edit-wins", 30, "late-original")
        payload.put("client_message_id", "late-original").put("text", "late-old-text")
        repository.ingestEnvelopes(listOf(own.createMessageEnvelope("sibling-device", me.accountId, me.encryptionPublicKey, payload.toString(), "suppress", null).remote(25)), live = false)
        assertTrue(taoHistorySearch(repository.localHistorySearchMessages(), "late-old-text").isEmpty())
        assertEquals(1, taoHistorySearch(repository.localHistorySearchMessages(), "early-edit-wins").size)
    }
}
