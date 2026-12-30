package team.oranges.tao

import android.content.Context
import android.net.Uri
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isEnabled
import androidx.compose.ui.test.isSelectable
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

/**
 * A video message end to end on the device (docs/protocol.md "Video attachments"): its poster tile
 * in the bubble, the media viewer that plays it from the encrypted cache, Save to Gallery.
 */
class TaoVideoUiTest {
    // A bare activity: MainActivity would start the application's own repository on the same store.
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()

    private val raw = """{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}"""
    private val server = "https://127.0.0.1:9"

    private fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }

    private fun begin() {
        if (android.os.Build.VERSION.SDK_INT >= 33) androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        compose.waitForIdle()
    }

    private fun openSaved() {
        val savedTab = hasText(context.getString(R.string.tab_saved)) and isSelectable()
        compose.waitUntil(10000) { compose.onAllNodes(savedTab).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(savedTab).performClick()
    }

    @Test fun aVideoIsAPosterThatPlaysInTheViewerAndGoesToTheGallery() {
        begin()
        val identity = TaoIdentity.importRawJson(raw)
        val me = identity.publicIdentity()
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        val source = taoTestVideo(context, 1280, 720, 2_000, "ui-video")
        val prepared = runBlocking { TaoVideos.prepare(context, TaoPickedFile(Uri.fromFile(source), "ui.mp4", "video/mp4")) { } }
        val bytes = prepared.file.readBytes()
        prepared.file.delete(); source.delete()
        val (cipher, key) = TaoBlobCrypto.encrypt(bytes)
        val video = prepared.attachment().copy(blob = TaoBlobDescriptor("d".repeat(32), key, TaoBlobCrypto.sha256(cipher), bytes.size.toLong()))
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId)
            TaoLocalStore(context, path.path).use { store ->
                store.commit(TaoChatChanges(
                    contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system")),
                    messages = listOf(TaoMessage("ui-video", me.accountId, "", 1000, 1, true, "sent", attachments = listOf(video)))
                ))
            }
            // The broker here answers nothing: the video can only come from the cache, as one just sent does.
            val cache = TaoBlobCache(File(context.filesDir, "encrypted-files"), server, me.accountId)
            cache.setSettings(TaoCacheSettings())
            cache.put(video.blob!!, cipher)
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            openSaved()
            val tile = context.getString(R.string.video_play, taoDurationText(checkNotNull(video.durationMs)))
            compose.waitUntil(10000) { compose.onAllNodes(hasContentDescription(tile)).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithContentDescription(tile).performClick()
            // Playing: the viewer's control offers Pause.
            val pause = hasContentDescription(context.getString(R.string.video_pause))
            compose.waitUntil(15000) { compose.onAllNodes(pause).fetchSemanticsNodes().isNotEmpty() }
            val save = hasContentDescription(context.getString(R.string.save_to_gallery)) and isEnabled()
            compose.waitUntil(5000) { compose.onAllNodes(save).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(save).performClick()
            compose.waitUntil(10000) { compose.onAllNodes(hasText(context.getString(R.string.event_saved_to_gallery))).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(pause).performClick()
            compose.waitUntil(5000) { compose.onAllNodes(hasContentDescription(context.getString(R.string.video_resume))).fetchSemanticsNodes().isNotEmpty() }
        } finally { identityStore.removeIdentity(); identity.close(); clean() }
    }

    /**
     * A recorded video waiting in the composer: its thumbnail and length, then Send prepares it and
     * the message carries its poster, length and size. The broker here takes files and nothing else, so
     * the message waits in the outbox — what matters is what was made of it.
     */
    @Test fun aStagedVideoIsPreparedOnSendAndGoesWithItsPoster() {
        begin()
        val broker = TaoFakeBroker()
        val server = broker.url
        val identity = TaoIdentity.importRawJson(raw)
        val me = identity.publicIdentity()
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        val staged = File(File(context.cacheDir, "camera").apply { mkdirs() }, "video-ui-test.mp4")
        try {
            clean()
            taoTestVideo(context, 1280, 720, 2_000, "staged").let { it.copyTo(staged, overwrite = true); it.delete() }
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path
            TaoLocalStore(context, path).use { store ->
                store.commit(TaoChatChanges(contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"))))
                store.saveComposers(mapOf(TaoComposerKey(me.accountId) to TaoComposerState(staged = listOf(TaoPickedFile(Uri.fromFile(staged), "clip.mov", "video/quicktime")))))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            openSaved()
            compose.waitUntil(10000) { compose.onAllNodes(hasText("0:02 · clip.mov")).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithContentDescription(context.getString(R.string.send)).performClick()
            val sent = context.getString(R.string.video_play, "0:02")
            compose.waitUntil(30000) { compose.onAllNodes(hasContentDescription(sent)).fetchSemanticsNodes().isNotEmpty() }
            val video = repository.state.value.openMessages.single().attachments.single()
            assertEquals("video", video.kind)
            assertEquals("clip.mp4", video.filename)
            assertEquals("video/mp4", video.mimeType)
            assertEquals(1280 to 720, video.width to video.height)
            assertTrue("duration ${video.durationMs}", (video.durationMs ?: 0L) in 1_500L..2_600L)
            assertNotNull(video.poster)
            // Sent: the staged recording is gone, and so is what Transformer made of it.
            compose.waitUntil(5000) { !staged.exists() }
            assertTrue(File(context.cacheDir, "video-send").listFiles().isNullOrEmpty())
            // The emptied composer reaches the store in a batch: let it land before the store goes, or it writes into a deleted file.
            compose.waitUntil(5000) { TaoLocalStore(context, path).use { it.composers().isEmpty() } }
        } finally { identityStore.removeIdentity(); identity.close(); clean(); staged.delete(); broker.close() }
    }
}
