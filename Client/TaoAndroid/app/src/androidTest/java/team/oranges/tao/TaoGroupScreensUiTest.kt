package team.oranges.tao

import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextClearance
import androidx.compose.ui.test.performTextInput
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.GroupDocument
import team.oranges.tao.core.GroupRevisionRecord
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.util.Locale

/**
 * Groups on screen (docs/group-chats.md §6.7): the chat list with a group, the timeline with its authors,
 * the bot's badge and the line that says the bot will read the message, Group Info in the admin's mode,
 * and New Group — in English, Russian and Ukrainian, light and dark, from a store seeded here (no
 * server). With `-e groupScreenshots true` each screen is saved in the app's files as `group-*.png`.
 */
class TaoGroupScreensUiTest {
    init { TaoAppLock.hermetic = true }

    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"
    private val screenshots = InstrumentationRegistry.getArguments().getString("groupScreenshots") == "true"
    private var variant by mutableStateOf(Locale.ENGLISH to false)
    private var newGroup by mutableStateOf(false)

    @Composable
    private fun Variant(content: @Composable () -> Unit) {
        val (locale, night) = variant
        val base = LocalContext.current
        val configuration = Configuration(base.resources.configuration).apply {
            setLocale(locale)
            uiMode = (uiMode and Configuration.UI_MODE_NIGHT_MASK.inv()) or (if (night) Configuration.UI_MODE_NIGHT_YES else Configuration.UI_MODE_NIGHT_NO)
        }
        // The activity's registries, found through the context the localized one replaces.
        val results = checkNotNull(androidx.activity.compose.LocalActivityResultRegistryOwner.current)
        val back = checkNotNull(androidx.activity.compose.LocalOnBackPressedDispatcherOwner.current)
        CompositionLocalProvider(LocalContext provides base.createConfigurationContext(configuration), LocalConfiguration provides configuration,
            androidx.activity.compose.LocalActivityResultRegistryOwner provides results,
            androidx.activity.compose.LocalOnBackPressedDispatcherOwner provides back) { content() }
    }

    private fun screenshot(name: String) {
        Thread.sleep(800)
        compose.waitForIdle()
        if (!screenshots) return
        val shot = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot() ?: return
        val (locale, night) = variant
        File(context.filesDir, "group-$name-${locale.language}-${if (night) "dark" else "light"}.png").outputStream()
            .use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    @Test fun theGroupScreensInEveryLanguageAndTheme() {
        if (android.os.Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        val anna = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val me = anna.publicIdentity()
        val boris = TaoIdentity.generate().publicIdentity()
        val vera = TaoIdentity.generate().publicIdentity()
        val wika = TaoIdentity.generate().publicIdentity()
        val groupId = TaoGroupCore.Native.newGroupId()
        val first = anna.signGroupDocument(GroupDocument(groupId, 1, "", me.accountId, "Family", false,
            listOf(me.accountId, boris.accountId, vera.accountId).sorted(), wika.accountId, 1_794_000_000_000, ""))
        val record = TaoGroupRecord(first, 0, member = true, revisions = listOf(GroupRevisionRecord(first, 0)),
            names = mapOf(me.accountId to "Anna", boris.accountId to "Boris", vera.accountId to "Vera", wika.accountId to "Wika"))
        val now = System.currentTimeMillis()
        val messages = listOf(
            TaoMessage("g1", groupId, "Who is coming on Sunday? 🌞", now - 600_000, 1, false, "received", authorId = boris.accountId),
            TaoMessage("g2", groupId, "Me! I'll bring the cake.", now - 540_000, 2, false, "received", authorId = vera.accountId),
            TaoMessage("g3", groupId, "@Wika will it rain on Sunday?", now - 480_000, 3, true, "sent", addressedTo = listOf(wika.accountId)),
            TaoMessage("g4", groupId, "Light rain after 3 pm — take an umbrella.", now - 470_000, 4, false, "received", authorId = wika.accountId))
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(anna)
            identityStore.saveProfileName(me.accountId, "Anna")
            TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
                store.commit(TaoChatChanges(
                    contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"),
                        TaoGroups.contact(groupId, "Family"), TaoContact(boris.accountId, "Boris", boris.encryptionPublicKey, boris.signingPublicKey, "person")),
                    messages = messages,
                    groups = TaoGroupChanges(groups = listOf(record),
                        pins = listOf(TaoContact(vera.accountId, "Vera", vera.encryptionPublicKey, vera.signingPublicKey, "person"),
                            TaoContact(wika.accountId, "Wika", wika.encryptionPublicKey, wika.signingPublicKey, "bot")),
                        meta = TaoGroupMeta(serverAdmin = me.accountId, revision = 1, manager = true))))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            val candidates = listOf(TaoGroupCandidate(me.accountId, "Anna", false), TaoGroupCandidate(boris.accountId, "Boris", false),
                TaoGroupCandidate(vera.accountId, "Vera", false), TaoGroupCandidate(TaoIdentity.generate().publicIdentity().accountId, "Petya", true))
            compose.setContent {
                Variant {
                    TaoTheme(null) {
                        TaoApp(repository)
                        if (newGroup) {
                            val state by repository.state.collectAsState()
                            TaoGroupPeopleSheet(repository, state.copy(groupBot = TaoGroupCandidate(wika.accountId, "Wika", false)),
                                androidx.compose.ui.res.stringResource(R.string.group_new), androidx.compose.ui.res.stringResource(R.string.group_create),
                                withName = true, loadCandidates = { candidates }, onDismiss = { newGroup = false }) { _, _, _ -> }
                        }
                    }
                }
            }
            compose.waitUntil(15_000) { compose.onAllNodesWithText("Family").fetchSemanticsNodes().isNotEmpty() }
            for (language in listOf(Locale.ENGLISH, Locale("ru"), Locale("uk"))) for (night in listOf(false, true)) {
                variant = language to night
                screenshot("list")
                runBlocking { repository.openChat(groupId) }
                compose.waitUntil(10_000) { compose.onAllNodesWithText("Light rain after 3 pm — take an umbrella.").fetchSemanticsNodes().isNotEmpty() }
                compose.onAllNodes(hasSetTextAction()).onFirst().performTextClearance()
                compose.onAllNodes(hasSetTextAction()).onFirst().performTextInput("@Wika and the wind?")
                compose.waitUntil(5_000) {
                    compose.onAllNodes(hasText(context.createConfigurationContext(Configuration(context.resources.configuration).apply { setLocale(language) })
                        .getString(R.string.group_bot_reads, "Wika"))).fetchSemanticsNodes().isNotEmpty()
                }
                screenshot("chat")
                compose.onAllNodes(hasSetTextAction()).onFirst().performTextClearance()
                compose.onAllNodesWithText("Family").onFirst().performClick()
                compose.waitUntil(5_000) { compose.onAllNodesWithText("Wika").fetchSemanticsNodes().size >= 1 }
                screenshot("info")
                runBlocking { repository.closeChat() }
                newGroup = true
                compose.waitUntil(5_000) { compose.onAllNodesWithText("Petya").fetchSemanticsNodes().isNotEmpty() }
                screenshot("new")
                newGroup = false
                compose.waitForIdle()
            }
            assertTrue(repository.state.value.groups.getValue(groupId).manageable)
        } finally {
            clean()
        }
    }
}
