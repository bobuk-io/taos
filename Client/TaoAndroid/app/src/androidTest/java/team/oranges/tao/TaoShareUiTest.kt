package team.oranges.tao

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.net.Uri
import android.provider.MediaStore
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isSelectable
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.performClick
import androidx.core.content.FileProvider
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

/**
 * Sharing into Tao (docs/client.md "Sharing into TaoS"): another app's photo and text come up in
 * Send to, and the chat picked there opens with the photo in its tray and the text in its field.
 */
class TaoShareUiTest {
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"

    private fun launch(check: (TaoRepository, TaoContact) -> Unit) {
        if (android.os.Build.VERSION.SDK_INT >= 33) androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        compose.waitForIdle()
        val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val peerIdentity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"AgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fICE","encryption_private_key":"BQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fICEiIyQ"}""")
        val me = identity.publicIdentity()
        val peer = peerIdentity.publicIdentity().let { TaoContact(it.accountId, "Wife", it.encryptionPublicKey, it.signingPublicKey, "person") }
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
                store.commit(TaoChatChanges(contacts = listOf(
                    TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"), peer)))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            compose.waitUntil(10000) { compose.onAllNodes(hasText(context.getString(R.string.tab_chats)) and isSelectable()).fetchSemanticsNodes().isNotEmpty() }
            check(repository, peer)
        } finally { identityStore.removeIdentity(); identity.close(); peerIdentity.close(); clean() }
    }

    /** A small picture in the shared photo library, as a gallery app would share it. */
    private fun libraryPhoto(): Uri {
        // The test writes the photo itself, which needs a permission before Android 10; the app never does.
        org.junit.Assume.assumeTrue(android.os.Build.VERSION.SDK_INT >= 29)
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, "Sunset-${System.nanoTime()}.png")
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
        }
        val uri = checkNotNull(context.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
        val bitmap = Bitmap.createBitmap(64, 48, Bitmap.Config.ARGB_8888).also { Canvas(it).drawColor(Color.rgb(255, 140, 0)) }
        checkNotNull(context.contentResolver.openOutputStream(uri)).use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        return uri
    }

    @Test fun aSharedPhotoAndTextLandInThePickedChatsComposer() = launch { repository, wife ->
        val photo = libraryPhoto()
        try {
            val intent = Intent(Intent.ACTION_SEND).setType("image/png")
                .putExtra(Intent.EXTRA_STREAM, photo).putExtra(Intent.EXTRA_TEXT, "Look at this sunset")
            val shared = checkNotNull(taoShareIntent(intent))
            runBlocking { repository.receiveShare(shared) }

            compose.waitUntil(10000) { compose.onAllNodes(hasText(context.getString(R.string.share_to))).fetchSemanticsNodes().isNotEmpty() }
            compose.waitForIdle()
            // The sheet's row: the chat list behind it may show the chat too.
            val rows = compose.onAllNodes(hasText("Wife"))
            println("TaoShareUiTest rows named Wife: ${rows.fetchSemanticsNodes().size}")
            rows.onLast().performClick()
            compose.waitUntil(10000) { repository.composer(wife.accountId).staged.isNotEmpty() }

            val composer = repository.composer(wife.accountId)
            assertEquals("Look at this sunset", composer.text)
            val staged = composer.staged.single()
            assertEquals("image/png", staged.mimeType)
            assertTrue(staged.filename, staged.filename.startsWith("Sunset-") && staged.filename.endsWith(".png"))
            // A copy of its own, readable after the sharing app's grant is gone.
            assertEquals("file", staged.uri.scheme)
            assertTrue(File(staged.uri.path!!).length() > 0)
            assertNull(repository.state.value.incomingShare)
            assertEquals(wife.accountId, repository.state.value.openChatId)
            // Leaving the chat writes its composer now: the two-second save would land after launch() deleted the
            // store, and the failed write would crash the process during a later test of the run.
            runBlocking { repository.closeChat() }
        } finally { context.contentResolver.delete(photo, null, null) }
    }

    @Test fun thisAppsOwnFilesAreNeverTakenFromAShare() = launch { repository, _ ->
        val private = File(context.cacheDir, "camera").apply { mkdirs() }.resolve("private.txt").apply { writeText("secret") }
        try {
            val own = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", private)
            val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_STREAM, own).putExtra(Intent.EXTRA_TEXT, "hello")
            runBlocking { repository.receiveShare(taoShareIntent(intent)!!) }
            val share = repository.state.value.incomingShare!!
            assertTrue(share.files.isEmpty())
            assertEquals(1, share.failed)
            assertEquals("hello", share.text)
            repository.cancelShare()
            assertNull(repository.state.value.incomingShare)
        } finally { private.delete() }
    }
}
