package team.oranges.tao

import android.app.NotificationManager
import android.content.Context
import android.os.Build
import android.os.ParcelFileDescriptor
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

/**
 * docs/client-ui.md "Accounts", to be looked at: the switcher, Add Account, every page of Sign Out…, the mute
 * menu, the share sheet's switch and a notification that names its account. In the language, theme and text
 * size of the device; with `-e accountScreenshots NAME` each is saved as `/data/local/tmp/accounts-NAME-*.png`.
 */
class TaoAccountScreensUiTest {
    // Screens of TaoS cannot be captured otherwise; a release build ignores it.
    init { TaoAppLock.hermetic = true }

    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
    private val variant = InstrumentationRegistry.getArguments().getString("accountScreenshots")?.takeIf { it.matches(Regex("[a-z0-9-]+")) }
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
        listOf(primary, second).forEach { TaoNotifier(it).clearAll() }
        TaoAccountRegistry.of(context).erase()
        TaoAppLock.accounts(emptySet())
        File(context.filesDir, TaoAccountScope.SPACES).list().orEmpty().filter(TaoAccountScope::isSlot).forEach { taoEraseSpace(TaoAccountScope.of(context, it)) }
        taoEraseSpace(second); taoEraseSpace(primary)
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }

    @Before fun setUp() {
        if (Build.VERSION.SDK_INT >= 33) automation.grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        clean()
        taoQuietApplication(context)
        b.capabilities = b.capabilities + listOf(TAO_DEVICE_SIGN_OUT, "device-keys-v2")
        for ((space, own, server) in listOf(Triple(primary, one, a), Triple(second, two, b))) TaoIdentityStore(space).run {
            saveServerUrl(server.url); saveIdentity(own); deviceId()
            TaoAccountRegistry.of(context).update { it.opened(space.slot, server.url, own.publicIdentity().accountId, deviceId()) }
        }
        TaoAccountRegistry.of(context).update { list -> list.edit("primary") { it.copy(name = "Alexandra Konstantinopolskaya") }.edit(second.slot) { it.copy(name = "Work") } }
        host = TaoAccountsHost(context).also { it.ownerCheck = TaoOwnerCheck { true } }
        runBlocking { host.load(); assertTrue(host.syncInBackground()) }
        compose.setContent { TaoTheme(androidx.activity.compose.LocalActivity.current?.window) { TaoAccountsApp(host) } }
        waitFor(hasText("Anna"))
    }

    @After fun tearDown() {
        host.stop()
        Thread.sleep(300); a.close(); b.close()
        clean()
        listOf(anna, one, two).forEach { it.close() }
        TaoAppLock.hermetic = false
    }

    private fun waitFor(matcher: SemanticsMatcher) = compose.waitUntil(10_000) { compose.onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty() }
    private fun shell(command: String) { ParcelFileDescriptor.AutoCloseInputStream(automation.executeShellCommand(command)).use { it.readBytes() } }
    private fun look(name: String) {
        compose.waitForIdle()
        if (variant == null) return
        // Past the heads-up notification a message from another account puts over the screen.
        if (name != "notifications") context.getSystemService(NotificationManager::class.java).cancelAll()
        Thread.sleep(1_200)
        shell("screencap -p /data/local/tmp/accounts-$variant-$name.png")
    }
    private fun settings() { compose.onAllNodesWithText(text(R.string.tab_settings)).onLast().performClick(); waitFor(hasText(text(R.string.accounts))) }

    @Test fun theSwitcherAndAddAccount() {
        b.arrives(anna, "For work"); runBlocking { host.syncInBackground() }
        look("list")
        host.openSwitcher(true)
        waitFor(hasText(text(R.string.accounts_footer)))
        look("switcher")
        compose.onAllNodes(hasContentDescription(text(R.string.more))).onFirst().performClick()
        waitFor(hasText(text(R.string.account_move_down)))
        look("switcher-menu")
        compose.onAllNodesWithText(text(R.string.account_local_name)).onFirst().performClick()
        waitFor(isDialog() and androidx.compose.ui.test.hasAnyDescendant(hasText(text(R.string.save))))
        look("rename")
        host.openSwitcher(false)
        runBlocking { host.add() }
        waitFor(hasText(text(R.string.cancel)))
        look("add")
    }

    @Test fun everyPageOfSignOut() {
        runBlocking { host.show(second.slot) }
        waitFor(hasText("Boris"))
        fun ask(name: String, expected: Int, answer: (TaoFakeBroker.Request) -> TaoFakeBroker.Answer?) {
            b.instead = answer
            settings()
            compose.onAllNodesWithText(text(R.string.sign_out)).onFirst().performScrollTo()
            if (name == "sign-out") look("settings-account")
            compose.onAllNodesWithText(text(R.string.sign_out)).onFirst().performClick()
            waitFor(hasText(text(expected)))
            look(name)
            compose.onAllNodesWithText(text(R.string.cancel)).onLast().performClick()
            compose.waitForIdle()
        }
        fun devices(list: String): (TaoFakeBroker.Request) -> TaoFakeBroker.Answer? =
            { if (it.path == "/v1/devices" && it.method == "GET") TaoFakeBroker.Answer(200, """{"devices":[$list]}""") else null }
        ask("sign-out", R.string.sign_out_button, devices("""{"device_id":"${TaoIdentityStore(second).deviceId()}","this_device":true},{"device_id":"mac","label":"Mac"}"""))
        ask("sign-out-only", R.string.sign_out_lose, devices(""))
        ask("sign-out-offline", R.string.sign_out_here) { if (it.path == "/v1/devices") TaoFakeBroker.Answer(503, "") else null }
    }

    @Test fun theMuteMenu() {
        compose.onAllNodesWithText("Anna").onFirst().performClick()
        waitFor(hasContentDescription(text(R.string.attach)))
        look("chat")
        // The header opens Contact Info.
        compose.onAllNodesWithText("Anna").onFirst().performClick()
        waitFor(hasText(text(R.string.mute_footer)))
        compose.onAllNodesWithText(text(R.string.notifications)).onFirst().performScrollTo().performClick()
        waitFor(hasText(text(R.string.mute_forever)))
        look("mute")
    }

    @Test fun theShareSheetsSwitch() {
        settings()
        if (!TaoShareTargets.supported) return
        compose.onAllNodesWithText(text(R.string.share_suggestions)).onFirst().performScrollTo()
        look("privacy")
    }

    @Test fun aNotificationNamesItsAccount() {
        a.arrives(anna, "Are you coming on Sunday?"); b.arrives(anna, "The report is ready."); b.arrives(anna, "Can you look at it today?")
        runBlocking { host.syncInBackground() }
        val manager = context.getSystemService(NotificationManager::class.java)
        compose.waitUntil(10_000) { manager.activeNotifications.count { it.tag != null } >= 2 }
        shell("cmd statusbar expand-notifications")
        Thread.sleep(1_500)
        look("notifications")
        shell("cmd statusbar collapse")
        Thread.sleep(800)
    }
}
