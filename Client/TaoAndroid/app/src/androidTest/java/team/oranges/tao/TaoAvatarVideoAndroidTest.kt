package team.oranges.tao

import android.content.Context
import android.net.Uri
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isSelectable
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL

/** Video avatars on the device (docs/protocol.md "Video avatars"): the public download, checked by digest, and the large avatars that play one. */
class TaoAvatarVideoAndroidTest {
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val raw = """{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}"""

    private class Connection(private val status: Int, private val body: ByteArray, private val type: String) : HttpURLConnection(URL("https://broker.invalid")) {
        override fun connect() { }
        override fun disconnect() { }
        override fun usingProxy() = false
        override fun getResponseCode() = status
        override fun getContentType() = type
        override fun getInputStream(): InputStream = ByteArrayInputStream(body)
        override fun getErrorStream(): InputStream = ByteArrayInputStream(body)
        override fun getOutputStream() = ByteArrayOutputStream()
    }

    @Test fun theVideoComesUnsignedAndOnlyAsTheDigestNamesIt() = runBlocking {
        val identity = TaoIdentity.importRawJson(raw)
        val bytes = "....ftypisom video".toByteArray()
        val video = TaoAvatarVideo.of(bytes)
        try {
            var asked: Connection? = null
            var path: String? = null
            val client = TaoServerClient("https://broker.invalid", identity, "avatar-test", openConnection = { uri ->
                path = uri.path; Connection(200, bytes, "video/mp4").also { asked = it }
            })
            assertArrayEquals(bytes, client.avatarVideo("alice", video))
            assertEquals("/v1/accounts/alice/avatar-video", path)
            assertNull(asked?.getRequestProperty("x-tao-signature"))
            for ((connection, problem) in listOf(
                Connection(200, bytes, "video/mp4") to video.copy(sha256 = "0".repeat(64)),
                Connection(200, bytes, "application/octet-stream") to video,
                Connection(200, bytes + byteArrayOf(1), "video/mp4") to video
            )) {
                try { TaoServerClient("https://broker.invalid", identity, "avatar-test", openConnection = { connection }).avatarVideo("alice", problem); fail("accepted $problem") }
                catch (_: IllegalStateException) { }
            }
            try { TaoServerClient("https://broker.invalid", identity, "avatar-test", openConnection = { Connection(404, ByteArray(0), "application/json") }).avatarVideo("alice", video); fail() }
            catch (error: TaoServerException) { assertEquals(404, error.status) }
        } finally { identity.close() }
    }

    @Test fun ownVideoAvatarPlaysInSettingsAndTheProfileEditor() {
        if (android.os.Build.VERSION.SDK_INT >= 33) androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        compose.waitForIdle()
        val identity = TaoIdentity.importRawJson(raw)
        val me = identity.publicIdentity()
        val server = "https://127.0.0.1:9"
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        val source = taoTestVideo(context, 1280, 720, 3_000, "own-avatar")
        val (still, video) = runBlocking { TaoVideos.avatar(context, Uri.fromFile(source), TaoAccountScope.primary(context).avatarVideos) }
        source.delete()
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            identityStore.saveProfileName(me.accountId, "Video Me")
            identityStore.saveProfileAvatar(me.accountId, still)
            identityStore.saveProfileAvatarVideo(me.accountId, video)
            TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
                store.commit(TaoChatChanges(contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"))))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            compose.waitUntil(10000) { repository.state.value.ownAvatarVideo == video }
            val settings = hasText(context.getString(R.string.tab_settings)) and isSelectable()
            compose.waitUntil(10000) { compose.onAllNodes(settings).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(settings).performClick()
            val row = context.getString(R.string.edit_profile_row_description, "Video Me")
            compose.waitUntil(10000) { compose.onAllNodes(hasContentDescription(row)).fetchSemanticsNodes().isNotEmpty() }
            // The row's avatar plays while it is on screen: give its player time to start and loop.
            Thread.sleep(3_500)
            compose.onNodeWithContentDescription(row).performClick()
            compose.waitUntil(10000) { compose.onAllNodes(hasText(context.getString(R.string.choose_photo_or_video))).fetchSemanticsNodes().isNotEmpty() }
            Thread.sleep(2_000)
            assertTrue(TaoAccountScope.primary(context).avatarVideos.has(video))
        } finally {
            identityStore.saveProfileAvatarVideo(me.accountId, null); identityStore.saveProfileAvatar(me.accountId, null)
            identityStore.removeIdentity(); identity.close(); clean()
            TaoAccountScope.primary(context).avatarVideos.file(video.sha256).delete()
        }
    }
}
