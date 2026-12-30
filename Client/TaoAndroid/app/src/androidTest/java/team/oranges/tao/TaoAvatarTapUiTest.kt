package team.oranges.tao

import android.content.Context
import android.net.Uri
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.click
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity

/** Tap-to-play in the chat list: a video avatar plays in place, once, and never opens the chat; other avatars are the row's. */
class TaoAvatarTapUiTest {
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"

    private fun clickLabel(label: String) = SemanticsMatcher("click label $label") { it.config.getOrNull(SemanticsActions.OnClick)?.label == label }

    @Test fun aVideoAvatarPlaysOnceWhereItIsTappedAndTheRowStillOpensTheChat() {
        if (android.os.Build.VERSION.SDK_INT >= 33) androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        compose.waitForIdle()
        val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val me = identity.publicIdentity()
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        val source = taoTestVideo(context, 1280, 720, 2_000, "tap")
        val (still, video) = runBlocking { TaoVideos.avatar(context, Uri.fromFile(source), TaoAccountScope.primary(context).avatarVideos) }
        source.delete()
        // Carol's video is named but nowhere: the broker here answers nothing, so a tap cannot fetch it.
        val missing = TaoAvatarVideo("video/mp4", "9".repeat(64), 1_000)
        val bob = TaoContact("b".repeat(43), "Bob", "bob-key", "bob-sign", "person", still, avatarVideo = video)
        val carol = TaoContact("c".repeat(43), "Carol", "carol-key", "carol-sign", "person", still, avatarVideo = missing)
        val dave = TaoContact("d".repeat(43), "Dave", "dave-key", "dave-sign", "person")
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            identityStore.saveProfileName(me.accountId, "Me")
            TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
                store.commit(TaoChatChanges(contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"),
                    bob, carol, dave)))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            val play = context.getString(R.string.play_video_avatar)
            val stop = context.getString(R.string.stop_video_avatar)
            val bobAvatar = hasContentDescription("Bob") and hasClickAction()
            compose.waitUntil(10000) { compose.onAllNodes(bobAvatar and clickLabel(play)).fetchSemanticsNodes().isNotEmpty() }
            // A tap plays it, in place: the chat stays closed.
            compose.onNode(bobAvatar).performClick()
            compose.waitUntil(5000) { compose.onAllNodes(bobAvatar and clickLabel(stop)).fetchSemanticsNodes().isNotEmpty() }
            assertNull(repository.state.value.openChatId)
            // Once, then the still is back.
            compose.waitUntil(10000) { compose.onAllNodes(bobAvatar and clickLabel(play)).fetchSemanticsNodes().isNotEmpty() }
            // A second tap while it plays stops it.
            compose.onNode(bobAvatar).performClick()
            compose.waitUntil(5000) { compose.onAllNodes(bobAvatar and clickLabel(stop)).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(bobAvatar).performClick()
            compose.waitUntil(5000) { compose.onAllNodes(bobAvatar and clickLabel(play)).fetchSemanticsNodes().isNotEmpty() }
            // Starting another stops the one playing; one that cannot be fetched gives up and plays nothing.
            val carolAvatar = hasContentDescription("Carol") and hasClickAction()
            compose.onNode(bobAvatar).performClick()
            compose.waitUntil(5000) { compose.onAllNodes(bobAvatar and clickLabel(stop)).fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(carolAvatar).performClick()
            compose.waitUntil(5000) { compose.onAllNodes(bobAvatar and clickLabel(play)).fetchSemanticsNodes().isNotEmpty() }
            compose.waitUntil(10000) { compose.onAllNodes(carolAvatar and clickLabel(play)).fetchSemanticsNodes().isNotEmpty() }
            assertNull(repository.state.value.openChatId)
            // Dave has no video: his avatar is part of the row, and a tap on it opens the chat as before.
            assertEquals(0, compose.onAllNodes(hasContentDescription("Dave") and hasClickAction()).fetchSemanticsNodes().size)
            compose.onNode(hasText("Dave") and hasClickAction()).performTouchInput { click(Offset(40.dp(), centerY)) }
            compose.waitUntil(5000) { repository.state.value.openChatId == dave.accountId }
        } finally {
            identityStore.removeIdentity(); identity.close(); clean()
            TaoAccountScope.primary(context).avatarVideos.file(video.sha256).delete()
        }
    }

    private fun Int.dp(): Float = this * context.resources.displayMetrics.density
}
