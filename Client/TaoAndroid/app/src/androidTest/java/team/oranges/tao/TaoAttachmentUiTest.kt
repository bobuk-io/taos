package team.oranges.tao

import android.content.Context
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.core.content.FileProvider
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

class TaoAttachmentUiTest {
    // A bare activity: MainActivity would start the application's own repository on the same store.
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()

    @Test fun savedMetadataSearchOfflinePinsSettingsAndRetryControls() {
        // The app asks for notifications once an account exists; the system dialog would cover the test.
        if (android.os.Build.VERSION.SDK_INT >= 33) androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        compose.waitForIdle()
        val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val me = identity.publicIdentity()
        val server = "https://127.0.0.1:9"
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        val (cipher, key) = TaoBlobCrypto.encrypt(ByteArray(0))
        val attachment = TaoAttachment("file", "filename-only.txt", "text/plain", description = "transcript-only phrase",
            blob = TaoBlobDescriptor("c".repeat(32), key, TaoBlobCrypto.sha256(cipher), 0))
        // A device that held the app before may keep its legacy `tao.db`, which this account would claim instead of the store seeded here.
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            val path = TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId)
            TaoLocalStore(context, path.path).use { store ->
                store.commit(TaoChatChanges(
                    contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system")),
                    messages = listOf(TaoMessage("ui-attachment", me.accountId, "", 1000, 1, true, "sent", attachments = listOf(attachment)))
                ))
            }
            val cache = TaoBlobCache(File(context.filesDir, "encrypted-files"), server, me.accountId)
            cache.setSettings(TaoCacheSettings())
            cache.put(attachment.blob!!, cipher)
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            // Saved Messages is a tab of its own: its chat opens with it, without a way back but the other tabs.
            val savedTab = hasText(context.getString(R.string.tab_saved)) and isSelectable()
            compose.waitUntil(10000) { compose.onAllNodes(savedTab).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(savedTab).performClick()
            compose.waitUntil(10000) { compose.onAllNodesWithText("filename-only.txt").fetchSemanticsNodes().isNotEmpty() }
            val keepOffline = context.getString(R.string.keep_offline)
            val availableOffline = context.getString(R.string.available_offline)
            compose.onNodeWithContentDescription(keepOffline).performClick()
            compose.waitUntil(5000) { compose.onAllNodesWithContentDescription(availableOffline).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(hasText(context.getString(R.string.tab_settings)) and isSelectable()).performClick()
            compose.onNodeWithText(context.getString(R.string.files_open)).performScrollTo().performClick()
            val inDialog = hasAnyAncestor(isDialog())
            compose.waitUntil(5000) { compose.onAllNodes(hasText("Save") and isEnabled() and inDialog).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText(context.getString(R.string.file_cache_max_age)).performTextReplacement("0")
            compose.onNodeWithText(context.getString(R.string.file_cache_budget)).performTextReplacement("0")
            compose.onNode(hasText("Save") and inDialog).performClick()
            compose.waitUntil(5000) { compose.onAllNodesWithText(context.getString(R.string.file_cache_max_age)).fetchSemanticsNodes().isEmpty() }
            compose.onNode(hasText(context.getString(R.string.tab_chats)) and isSelectable()).performClick()
            // The chat list's 🔍 filters rows; the history search is under ⋮.
            compose.onNodeWithContentDescription(context.getString(R.string.quick_actions)).performClick()
            compose.onNodeWithText(context.getString(R.string.history_search)).performClick()
            compose.onAllNodes(hasSetTextAction()).onFirst().performTextInput("filename-only")
            compose.waitUntil(5000) { compose.onAllNodesWithText("filename-only.txt transcript-only phrase", substring = true).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText("filename-only.txt transcript-only phrase", substring = true).performClick()
            compose.waitUntil(5000) { compose.onAllNodesWithContentDescription(availableOffline).fetchSemanticsNodes().isNotEmpty() }
            assertTrue(runBlocking { repository.isAttachmentPinned(attachment) })
            assertArrayEquals(ByteArray(0), runBlocking { repository.fetchAttachment(attachment) })
            compose.onNodeWithContentDescription(availableOffline).performClick()
            compose.waitUntil(5000) { compose.onAllNodesWithContentDescription(keepOffline).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText("filename-only.txt").performClick()
            val openFailed = context.getString(R.string.file_open_failed, "").trim()
            // The miss is a download first, retried TAO_FILE_RETRIES times after 1, 2 and 3 s before it fails (docs/client.md "File transfer").
            compose.waitUntil(20000) { compose.onAllNodesWithText(openFailed, substring = true).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText("filename-only.txt").assertIsEnabled() // Reference and retry survive an offline cache miss.
            compose.onNodeWithContentDescription(context.getString(R.string.attach)).assertIsEnabled() // The picker stays available.
            // The hit opened Saved Messages over Chats, so this time Back leads out of it.
            compose.onNodeWithContentDescription(context.getString(R.string.back)).performClick()
            compose.waitUntil(5000) { repository.state.value.openChatId == null }
            compose.onNode(hasText(context.getString(R.string.tab_chats)) and isSelectable()).assertIsSelected()
        } finally { identityStore.removeIdentity(); identity.close(); clean() }
    }

    @Test fun zeroBytePickerAndSecureTemporaryProviderNeverExposeOtherCachePaths() = runBlocking {
        val uri = taoAttachmentOpenUri(context, ByteArray(0), "../../empty.txt")
        assertEquals("content", uri.scheme)
        val picked = taoPickedFile(context, uri)
        assertEquals("empty.txt", picked.filename)
        assertArrayEquals(ByteArray(0), taoReadPickedFile(context, picked))
        val outside = File(context.cacheDir, "private-other-cache.bin").apply { writeText("private") }
        try {
            assertThrows(IllegalArgumentException::class.java) { FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", outside) }
        } finally { outside.delete() }
        val provider = context.packageManager.resolveContentProvider("${context.packageName}.fileprovider", 0)!!
        assertFalse(provider.exported)
        assertTrue(provider.grantUriPermissions)
    }
}
