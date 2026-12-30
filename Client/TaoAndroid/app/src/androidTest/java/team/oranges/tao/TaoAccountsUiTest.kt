package team.oranges.tao

import android.content.Context
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.performSemanticsAction
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

/** docs/client-ui.md "Accounts": the switcher and what shows whose chats these are. */
class TaoAccountsUiTest {
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val primary = TaoAccountScope.primary(context)
    private val second = TaoAccountScope.of(context, "abcdefgh12345678")
    private fun identity(seed: Int): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
        .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
        .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString()).withRequestKey()
    private val anna = identity(7)
    private val one = identity(1)
    private val two = identity(60)
    private val a = TaoFakeAccountServer(one, listOf("Anna" to anna))
    private val b = TaoFakeAccountServer(two, listOf("Boris" to anna))
    private lateinit var host: TaoAccountsHost
    private fun text(id: Int, vararg arguments: Any) = context.getString(id, *arguments)

    private fun clean() {
        TaoAccountRegistry.of(context).erase()
        TaoAppLock.accounts(emptySet())
        File(context.filesDir, TaoAccountScope.SPACES).list().orEmpty().filter(TaoAccountScope::isSlot).forEach { taoEraseSpace(TaoAccountScope.of(context, it)) }
        taoEraseSpace(second); taoEraseSpace(primary)
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }

    @Before fun setUp() {
        // Asked for on the first screen of an account, over everything.
        if (android.os.Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        clean()
        taoQuietApplication(context)
        b.capabilities = b.capabilities + listOf(TAO_DEVICE_SIGN_OUT, "device-keys-v2")
        for ((space, own, server) in listOf(Triple(primary, one, a), Triple(second, two, b))) TaoIdentityStore(space).run {
            saveServerUrl(server.url); saveIdentity(own); deviceId()
            TaoAccountRegistry.of(context).update { it.opened(space.slot, server.url, own.publicIdentity().accountId, deviceId()) }
        }
        TaoAccountRegistry.of(context).update { list -> list.edit("primary") { it.copy(name = "Home") }.edit(second.slot) { it.copy(name = "Work") } }
        host = TaoAccountsHost(context).also { it.ownerCheck = TaoOwnerCheck { true } }
        runBlocking { host.load(); assertTrue(host.syncInBackground()) }
        compose.setContent { TaoTheme(null) { TaoAccountsApp(host) } }
        waitFor(hasText("Home"))
    }

    @After fun tearDown() {
        host.stop()
        Thread.sleep(300); a.close(); b.close()
        listOf(primary, second).forEach { TaoNotifier(it).clearAll() }
        clean()
        listOf(anna, one, two).forEach { it.close() }
    }

    private fun waitFor(matcher: androidx.compose.ui.test.SemanticsMatcher) =
        compose.waitUntil(10_000) { compose.onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty() }
    private fun settingsTab() = compose.onAllNodesWithText(text(R.string.tab_settings)).onFirst()

    @Test fun theSwitcherShowsEveryAccountAndSwitches() {
        waitFor(hasText("Anna"))
        b.arrives(anna, "For work"); runBlocking { host.syncInBackground() }
        settingsTab().performTouchInput { longClick() }
        waitFor(hasText("Work"))
        compose.onNodeWithText(text(R.string.account_add)).assertExists()
        compose.onNodeWithText(text(R.string.accounts_footer)).assertExists()
        compose.onNodeWithText("Work").performClick()
        compose.waitUntil(10_000) { host.state.value.run { shown == second.slot && !switcher } }
        // The long press did not also choose Settings, and nothing of the other account is left on the screen.
        waitFor(hasText("Boris"))
        assertTrue(compose.onAllNodesWithText("Anna").fetchSemanticsNodes().isEmpty())
        // Without a press: the tab's own action (TalkBack).
        settingsTab().performSemanticsAction(SemanticsActions.OnLongClick)
        waitFor(hasText(text(R.string.account_add)))
    }

    @Test fun anAccountIsRenamedHereOnly() {
        settingsTab().performClick()
        waitFor(hasText(text(R.string.accounts)))
        compose.onAllNodesWithText(text(R.string.accounts)).onFirst().performScrollTo().performClick()
        waitFor(hasText(text(R.string.account_add)))
        compose.onAllNodes(hasContentDescription(text(R.string.more))).onFirst().performClick()
        waitFor(hasText(text(R.string.account_local_name)))
        compose.onNodeWithText(text(R.string.account_local_name)).performClick()
        waitFor(isDialog())
        compose.onNode(hasSetTextAction() and androidx.compose.ui.test.hasAnyAncestor(isDialog())).performTextInput("My ")
        compose.onNodeWithText(text(R.string.save)).performClick()
        compose.waitUntil(10_000) { host.nameOf("primary").contains("My") }
        assertTrue(a.broker.requests.none { it.method != "GET" && String(it.body).contains("My ") })
    }

    @Test fun addingBeginsTheFirstRunWithAWayBack() {
        runBlocking { host.add() }
        waitFor(hasText(text(R.string.cancel)))
        compose.onNodeWithText(text(R.string.cancel)).performClick()
        waitFor(hasText("Anna"))
        assertNull(host.state.value.adding)
    }

    /** Sign Out… shows only where the server can do it, and warns harder on the only device. */
    @Test fun signOutIsOfferedWhereTheServerCan() {
        settingsTab().performClick()
        waitFor(hasText(text(R.string.accounts)))
        assertTrue(compose.onAllNodesWithText(text(R.string.sign_out)).fetchSemanticsNodes().isEmpty())
        runBlocking { host.show(second.slot) }
        waitFor(hasText("Work"))
        b.instead = { if (it.path == "/v1/devices" && it.method == "GET") TaoFakeBroker.Answer(200, """{"devices":[]}""") else null }
        settingsTab().performClick()
        waitFor(hasText(text(R.string.sign_out)))
        compose.onNodeWithText(text(R.string.sign_out)).performScrollTo().performClick()
        waitFor(hasText(text(R.string.sign_out_lose)))
        compose.onNodeWithText(text(R.string.sign_out_title, "Work")).assertExists()
        compose.onNodeWithText(text(R.string.sign_out_lose)).performClick()
        waitFor(hasText("Anna"))
        assertEquals(listOf("primary"), host.state.value.accounts.map { it.slot })
        waitFor(hasText(text(R.string.space_erased, "Work")))
    }
}
