package team.oranges.tao

import android.content.Context
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Send, voice notes, pins and our own profile against a broker that answers, is silent, or comes back. */
class TaoComposerRepositoryTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val broker = TaoFakeBroker()
    private val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
    private val me = identity.publicIdentity()
    private val store = TaoIdentityStore(TaoAccountScope.primary(context))
    private lateinit var repository: TaoRepository

    private fun clean() {
        store.removeIdentity()
        store.saveOwnProfile(me.accountId, TaoOwnProfile(null, null, null))
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        TaoAccountScope.primary(context).keptRecordings.directory.deleteRecursively()
        File(context.cacheDir, "camera").listFiles()?.forEach { it.delete() }
    }

    @Before fun setUp() {
        clean()
        store.saveServerUrl(broker.url); store.saveIdentity(identity)
        repository = open()
    }

    /** Leaving the chat writes the composers now: a batch due later would find its database deleted. */
    @After fun tearDown() { runBlocking { opened.forEach { it.closeChat() } }; broker.close(); clean(); identity.close() }

    private val opened = mutableListOf<TaoRepository>()
    private fun open() = runBlocking { TaoRepository(TaoAccountScope.primary(context)).also { opened += it; it.initialize(); it.openChat(me.accountId) } }

    private fun stage(name: String, size: Int = 20_000): TaoPickedFile {
        val file = File(File(context.cacheDir, "camera").apply { mkdirs() }, name).apply { writeBytes(ByteArray(size) { it.toByte() }) }
        return TaoPickedFile(Uri.fromFile(file), name, "image/jpeg")
    }
    private fun compose(text: String, vararg files: TaoPickedFile) = repository.updateComposer(me.accountId, null) { it.copy(text = text, staged = files.toList()) }
    private val composer get() = repository.composer(me.accountId, null)
    private val sent get() = repository.state.value.openMessages
    private val failure get() = repository.composerSends.value[TaoComposerKey(me.accountId)]?.failure

    @Test fun aServerThatDoesNotAnswerLeavesTheFilesInTheTrayAndSaysSo() = runBlocking<Unit> {
        broker.capabilities = null
        val photo = stage("photo.jpg")
        compose("caption", photo)
        repository.sendComposer(me.accountId, null, "caption")
        assertTrue(sent.isEmpty())
        assertEquals(TaoComposerState("caption", staged = listOf(photo)), composer)
        assertTrue(File(photo.uri.path!!).exists())
        assertEquals(context.getString(R.string.files_kept_offline), failure)
        repository.dismissSendFailure(me.accountId, null)
        assertNull(failure)

        broker.capabilities = listOf("encrypted-files", "raw-file-upload")
        repository.sendComposer(me.accountId, null, "caption")
        assertNotNull(sent.single().attachments.single().blob)
        assertTrue(composer.isEmpty)
        assertFalse(File(photo.uri.path!!).exists())
    }

    @Test fun leavingTheChatDuringTheUploadStillEmptiesTheComposerAndSendsOnce() = runBlocking<Unit> {
        val held = CountDownLatch(1); val release = CountDownLatch(1)
        broker.beforeUpload = { held.countDown(); release.await(20, TimeUnit.SECONDS) }
        compose("caption", stage("photo.jpg"))
        val screen = launch(Dispatchers.Default) { repository.sendComposer(me.accountId, null, "caption") }
        assertTrue(held.await(20, TimeUnit.SECONDS))
        repository.closeChat()
        screen.cancel() // The screen's scope goes with the screen.
        // Back in the chat: it still says it is sending, and a second Send does nothing.
        repository.openChat(me.accountId)
        assertTrue(repository.composerSends.value.getValue(TaoComposerKey(me.accountId)).sending)
        assertEquals(1, composer.staged.size)
        repository.sendComposer(me.accountId, null, "caption")
        val added = stage("added.jpg")
        repository.updateComposer(me.accountId, null) { it.copy(text = "caption and more", staged = it.staged + added) }
        release.countDown()
        withTimeout(20_000) { repository.composerSends.first { it.isEmpty() } }
        assertEquals("caption", sent.single().text)
        assertEquals(1, broker.count("POST", "/v1/files/raw/"))
        assertEquals(TaoComposerState("and more", staged = listOf(added)), composer)
        val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path
        TaoLocalStore(context, path).use { assertEquals("and more", it.composers().getValue(TaoComposerKey(me.accountId)).text) }
    }

    @Test fun aShortVoiceNoteGoesInlineOfflineAndALongOneIsKeptAndSentLater() = runBlocking<Unit> {
        broker.capabilities = null
        assertNull(repository.sendVoiceNote(me.accountId, null, ByteArray(40_000) { 1 }))
        assertTrue(sent.single().attachments.single().blob == null)

        val long = ByteArray(TaoInlineLimit.VOICE_FALLBACK + 1) { (it % 251).toByte() }
        assertNotNull(repository.sendVoiceNote(me.accountId, null, long))
        assertEquals(1, sent.size)
        assertNotNull(failure)
        // It outlives the process: another repository over the same store still has it.
        repository = open()
        val kept = composer.staged.single()
        assertTrue(kept.recording)
        assertArrayEquals(long, TaoAccountScope.primary(context).keptRecordings.read(kept))

        broker.capabilities = listOf("encrypted-files", "raw-file-upload")
        repository.sendComposer(me.accountId, null, "")
        assertEquals("audio", sent.last().attachments.single().kind)
        assertNotNull(sent.last().attachments.single().blob)
        assertTrue(composer.isEmpty)
        assertFalse(File(kept.uri.path!!).exists())
    }

    @Test fun aServerWithoutEncryptedFilesTakesFilesInsideTheMessageUpToTheLimit() = runBlocking<Unit> {
        broker.capabilities = emptyList()
        compose("", stage("small.jpg"))
        repository.sendComposer(me.accountId, null, "")
        assertEquals(1, sent.size)
        val large = stage("large.jpg", TaoInlineLimit.WITHOUT_ENCRYPTED_FILES + 1)
        compose("", large)
        repository.sendComposer(me.accountId, null, "")
        assertEquals(1, sent.size)
        assertEquals(listOf(large), composer.staged)
        assertEquals(context.getString(R.string.file_send_failed, context.getString(R.string.inline_too_large)), failure)
    }

    /** What an earlier version left: a queued message with megabytes inside. The account opens, and the message is still there. */
    @Test fun anOversizedQueuedMessageDoesNotKeepTheAccountFromOpening() = runBlocking<Unit> {
        val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path
        val data = TaoBlobCrypto.encode(ByteArray(3_000_000))
        TaoLocalStore(context, path).use {
            it.commit(TaoChatChanges(messages = listOf(TaoMessage("big", me.accountId, "with a file", 1000, null, true, "pending",
                attachments = listOf(TaoAttachment("file", "big.bin", "application/octet-stream", data = data))))),
                queued = listOf(TaoOutboxEntry("big", me.accountId, TaoOutboxEntry.SAVED, """{"ciphertext":"$data"}""", """{"data":"$data"}""", "with a file")))
        }
        repository = open()
        assertFalse(repository.state.value.accountUnreadable)
        assertEquals("with a file", sent.single().text)
        TaoLocalStore(context, path).use { assertEquals("big", it.outbox().single().id) }
    }

    /** A refused message an earlier version left with `bytes` inside it, opened by this one. */
    private fun openWithRefused(bytes: ByteArray) {
        val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path
        TaoLocalStore(context, path).use {
            it.commit(TaoChatChanges(messages = listOf(TaoMessage("refused", me.accountId, "with a file", 1000, null, true, "failed",
                attachments = listOf(TaoAttachment("file", "big.bin", "application/octet-stream", data = TaoBlobCrypto.encode(bytes)))))))
        }
        repository = open()
        assertEquals("failed", sent.single().status)
    }

    @Test fun tryAgainUploadsWhatNoLongerGoesInsideTheMessage() = runBlocking<Unit> {
        val bytes = ByteArray(TaoInlineLimit.VOICE_FALLBACK + 1) { (it % 251).toByte() }
        openWithRefused(bytes)
        repository.retry(sent.single())
        val message = sent.single()
        assertEquals("refused", message.messageId)
        assertEquals("pending", message.status)
        val attachment = message.attachments.single()
        assertEquals("big.bin", attachment.filename)
        assertEquals("", attachment.data)
        val blob = requireNotNull(attachment.blob)
        val upload = broker.requests.single { it.path.startsWith("/v1/files/raw/") }
        assertArrayEquals(bytes, TaoBlobCrypto.decrypt(blob, upload.body))
        // What waits in the outbox names the file and does not carry it.
        val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path
        TaoLocalStore(context, path).use {
            val entry = it.outbox().single()
            assertTrue(entry.payloadJson!!.contains(blob.fileId))
            assertTrue(entry.envelopeJson.length + entry.payloadJson!!.length < 20_000)
            assertEquals(blob, it.messages(me.accountId).single().attachments.single().blob)
        }
    }

    @Test fun tryAgainWithoutAnUploadLeavesTheMessageRefusedWithItsBytes() = runBlocking<Unit> {
        val bytes = ByteArray(TaoInlineLimit.VOICE_FALLBACK + 1) { (it % 251).toByte() }
        broker.answer = { if (it.path.startsWith("/v1/files/raw/")) TaoFakeBroker.Answer(503, "{}") else null }
        openWithRefused(bytes)
        repository.retry(sent.single())
        assertTrue(broker.count("POST", "/v1/files/raw/") > 0)
        assertEquals("failed", sent.single().status)
        val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path
        TaoLocalStore(context, path).use {
            assertTrue(it.outbox().isEmpty())
            assertArrayEquals(bytes, TaoBlobCrypto.decode(it.messages(me.accountId).single().attachments.single().data))
        }
        // The same tap works once the broker takes the file.
        broker.answer = { null }
        repository.retry(sent.single())
        assertNotNull(sent.single().attachments.single().blob)
    }

    private fun profile(name: String?, avatar: TaoAttachment?) = JSONObject().put("account_id", me.accountId).put("display_name", name ?: JSONObject.NULL)
        .put("avatar", avatar?.toJson() ?: JSONObject.NULL).toString()
    private fun picture(color: Int): TaoAttachment = TaoProfileAvatar.still(android.graphics.Bitmap.createBitmap(64, 64, android.graphics.Bitmap.Config.ARGB_8888).apply { eraseColor(color) })

    /** Enough of a broker for one pass of the poll loop. */
    private fun answerPass(profile: () -> TaoFakeBroker.Answer, put: (JSONObject) -> TaoFakeBroker.Answer = { TaoFakeBroker.Answer(200, "{}") }) {
        broker.answer = { request ->
            when {
                request.path == "/v1/server-info" -> null
                request.path == "/v1/accounts/me/profile" -> put(JSONObject(String(request.body)))
                request.path == "/v1/accounts/${me.accountId}" -> profile()
                request.path == "/v1/we" || request.path.startsWith("/v1/groups") -> TaoFakeBroker.Answer(404, "{}")
                request.path.startsWith("/v1/history") -> TaoFakeBroker.Answer(200, """{"items":[],"messages":[]}""")
                request.path.startsWith("/v1/chats/") && request.path.endsWith("/pins") -> null
                else -> TaoFakeBroker.Answer(200, "{}")
            }
        }
    }

    @Test fun aPictureChangedOnAnotherDeviceArrivesAndOneChosenOfflineGoesOutFirst() = runBlocking<Unit> {
        val theirs = picture(android.graphics.Color.RED); val ours = picture(android.graphics.Color.BLUE)
        store.saveOwnProfile(me.accountId, TaoOwnProfile("Ann", ours, null))
        answerPass({ TaoFakeBroker.Answer(200, profile("Anna", theirs)) })
        repository = open()
        repository.setForeground(true)
        try {
            withTimeout(30_000) { repository.state.first { it.ownName == "Anna" && it.ownAvatar != null && it.ownAvatar != ours } }
            assertEquals(0, broker.count("PUT", "/v1/accounts/me/profile"))

            // The broker away: what is chosen now is kept, marked, and published when it answers again.
            var published: JSONObject? = null
            answerPass({ TaoFakeBroker.Answer(503, "{}") }, { TaoFakeBroker.Answer(503, "{}") })
            assertTrue(repository.updateProfile("Annie", TaoAvatarChange.Set(ours)))
            assertTrue(store.ownProfile(me.accountId).run { nameUnpublished && avatarUnpublished && avatar == ours })
            answerPass({ published?.let { TaoFakeBroker.Answer(200, profile(it.getString("display_name"), ours)) } ?: TaoFakeBroker.Answer(200, profile("Anna", theirs)) },
                { published = it; TaoFakeBroker.Answer(200, "{}") })
            withTimeout(60_000) { while (store.ownProfile(me.accountId).isUnpublished) kotlinx.coroutines.delay(100) }
            assertEquals("Annie", published!!.getString("display_name"))
            assertEquals(ours.data, published!!.getJSONObject("avatar").getString("data"))
            assertEquals("Annie", repository.state.value.ownName)
            assertEquals(ours, repository.state.value.ownAvatar)
        } finally { repository.setForeground(false) }
    }

    @Test fun aRefusedProfileChangesNothing() = runBlocking<Unit> {
        val before = TaoOwnProfile("Ann", picture(android.graphics.Color.BLUE), null)
        store.saveOwnProfile(me.accountId, before)
        answerPass({ TaoFakeBroker.Answer(200, profile("Ann", before.avatar)) }, { TaoFakeBroker.Answer(400, """{"error":"bad_avatar"}""") })
        repository = open()
        assertFalse(repository.updateProfile("Annie", TaoAvatarChange.Remove))
        assertEquals(before, store.ownProfile(me.accountId))
        assertEquals("Ann", repository.state.value.ownName)
    }

    @Test fun pinsStayWhenTheServerIsSilentAndComeAgainWhenItAnswers() = runBlocking<Unit> {
        fun pins(vararg ids: String) = TaoFakeBroker.Answer(200, JSONObject().put("pins", JSONArray(ids.map { JSONObject().put("pin_id", it).put("pinned_at", 1)
            .put("message_ref", JSONObject().put("client_message_id", "m-$it")) })).toString())
        var answer = pins("one")
        fun serve(pass: Int) { broker.answer = { request ->
            when {
                request.path.endsWith("/pins") -> answer
                request.path == "/v1/server-info" -> null
                request.path == "/v1/we" || request.path.startsWith("/v1/groups") -> TaoFakeBroker.Answer(if (pass == 200) 404 else pass, "{}")
                request.path.startsWith("/v1/history") -> TaoFakeBroker.Answer(pass, """{"items":[],"messages":[]}""")
                else -> TaoFakeBroker.Answer(pass, "{}")
            } } }
        // Saved Messages is a contact once the roster brings it.
        val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path
        TaoLocalStore(context, path).use { it.commit(TaoChatChanges(contacts = listOf(TaoContact("peer", "Peer", me.encryptionPublicKey, me.signingPublicKey, "person")))) }
        serve(503)
        repository = open()
        repository.openChat("peer")
        withTimeout(20_000) { repository.state.first { state -> state.openPins.map { it.pinId } == listOf("one") } }
        answer = TaoFakeBroker.Answer(503, "{}")
        val asked = broker.count("GET", "/v1/chats/peer/pins")
        repository.openChat("peer")
        withTimeout(20_000) { while (broker.count("GET", "/v1/chats/peer/pins") == asked) kotlinx.coroutines.delay(50) }
        kotlinx.coroutines.delay(500)
        assertEquals(listOf("one"), repository.state.value.openPins.map { it.pinId })

        // A launch while the server is still silent shows them too, before anything answered.
        repository.closeChat()
        repository = open()
        repository.openChat("peer")
        assertEquals(listOf("one"), repository.state.value.openPins.map { it.pinId })

        // Back in front with a server that answers: the open chat's are asked again by themselves.
        answer = pins("one", "two")
        serve(200)
        repository.setForeground(true)
        try { withTimeout(40_000) { repository.state.first { state -> state.openPins.map { it.pinId }.toSet() == setOf("one", "two") } } }
        finally { repository.setForeground(false) }
    }

    /** The chat's notice shows the error's message: it is in the app's language, not the code's. */
    @Test fun aServerWithoutMiniAppsIsSaidInTheAppsWords() = runBlocking<Unit> {
        val failure = try { repository.launchMiniApp("abcdefgh12", "Todo"); null } catch (error: IllegalStateException) { error }
        assertEquals(context.getString(R.string.mini_apps_unsupported), failure?.message)
        assertEquals(0, broker.count("POST", "/v1/mini-apps/"))
    }
}
