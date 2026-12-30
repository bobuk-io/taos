package team.oranges.tao

import android.content.Context
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isSelectable
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity

/** The Apps tab: a destination of its own in the bottom bar wherever the server runs Mini Apps, there from launch, empty or not. */
class TaoMiniAppTabUiTest {
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"

    private fun launch(advertised: Boolean, check: (TaoRepository) -> Unit) {
        if (android.os.Build.VERSION.SDK_INT >= 33) androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        compose.waitForIdle()
        val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val me = identity.publicIdentity()
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(identity)
            identityStore.saveMiniAppsAdvertised(me.accountId, advertised)
            TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
                store.commit(TaoChatChanges(contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"))))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            compose.waitUntil(10000) { compose.onAllNodes(hasText(context.getString(R.string.tab_chats)) and isSelectable()).fetchSemanticsNodes().isNotEmpty() }
            check(repository)
        } finally { identityStore.saveMiniAppsAdvertised(me.accountId, false); identityStore.removeIdentity(); identity.close(); clean() }
    }

    @Test fun theAppsTabIsThereFromLaunchAndOpensTheLaunchpadEvenWithoutApps() = launch(advertised = true) {
        // The broker here answers nothing: what the server said last time is enough for the tab.
        val apps = hasText(context.getString(R.string.mini_apps)) and isSelectable()
        compose.onNode(apps).performClick()
        compose.waitUntil(10000) { compose.onAllNodes(hasText(context.getString(R.string.mini_apps_empty))).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun aServerWithoutMiniAppsHasNoAppsTab() = launch(advertised = false) {
        assertEquals(0, compose.onAllNodes(hasText(context.getString(R.string.mini_apps)) and isSelectable()).fetchSemanticsNodes().size)
    }
}
