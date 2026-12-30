package team.oranges.tao

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import androidx.core.content.pm.ShortcutManagerCompat
import kotlinx.coroutines.launch
import org.junit.Assume.assumeTrue
import team.oranges.tao.core.TaoIdentity
import java.io.File

/** docs/client.md "Several accounts" and "Signing out": whole accounts against servers of their own. */
class TaoAccountsAndroidTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val primary = TaoAccountScope.primary(context)
    private val second = TaoAccountScope.of(context, "abcdefgh12345678")
    private fun identity(seed: Int): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
        .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
        .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString()).withRequestKey()
    private val anna = identity(7)
    private val annaId = anna.publicIdentity().accountId
    private val one = identity(1)
    private val two = identity(60)
    private val a = TaoFakeAccountServer(one, listOf("Anna" to anna))
    private val b = TaoFakeAccountServer(two, listOf("Anna" to anna))
    private val hosts = mutableListOf<TaoAccountsHost>()

    private fun clean() {
        TaoNotifier(primary).clearAll()
        TaoAccountRegistry.of(context).erase()
        TaoAppLock.accounts(emptySet())
        File(context.filesDir, TaoAccountScope.SPACES).list().orEmpty().filter(TaoAccountScope::isSlot).forEach { taoEraseSpace(TaoAccountScope.of(context, it)) }
        taoEraseSpace(second)
        taoEraseSpace(primary)
        for (scope in listOf(primary, second)) { scope.preferences(TaoPush.PREFERENCES).edit().remove("registered").commit(); scope.memory.clock.forget() }
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        manager.cancelAll()
        TaoShareTargets.forget(context)
    }

    @Before fun setUp() {
        if (Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        clean()
        taoQuietApplication(context)
        await("nothing is posted") { manager.activeNotifications.isEmpty() }
    }

    @After fun tearDown() { hosts.forEach { it.stop() }; Thread.sleep(300); a.close(); b.close(); clean(); anna.close(); one.close(); two.close() }

    private fun await(what: String, seconds: Int = 15, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + seconds * 1000
        while (!condition()) { assertTrue(what, System.currentTimeMillis() < end); Thread.sleep(50) }
    }

    private fun close(host: TaoAccountsHost) = host.state.value.accounts.forEach { host.repository(it.slot).shut() }
    private fun host() = TaoAccountsHost(context).also { hosts += it; it.ownerCheck = TaoOwnerCheck { true } }
    private fun keep(space: TaoAccountScope, identity: TaoIdentity, url: String) = TaoIdentityStore(space).run { saveServerUrl(url); saveIdentity(identity); deviceId() }

    /** Two accounts, each on its server, or both on the first one's. */
    private fun two(sameServer: Boolean = false): TaoAccountsHost {
        keep(primary, one, a.url)
        keep(second, two, if (sameServer) a.url else b.url)
        if (sameServer) a.broker.answer = { if (it.headers["x-tao-account-id"] == two.publicIdentity().accountId) b.answer(it) else a.answer(it) }
        val registry = TaoAccountRegistry.of(context)
        registry.update { list ->
            list.opened("primary", a.url, one.publicIdentity().accountId, TaoIdentityStore(primary).deviceId())
                .opened(second.slot, if (sameServer) a.url else b.url, two.publicIdentity().accountId, TaoIdentityStore(second).deviceId())
        }
        return host().also { host ->
            runBlocking { assertTrue(host.load()) }
            await("both are open") { host.state.value.accounts.all { host.repository(it.slot).state.value.accountId != null } }
        }
    }

    private fun TaoAccountsHost.unread(space: TaoAccountScope) = repository(space.slot).state.value.chats.firstOrNull { it.contact.accountId == annaId }?.unread ?: 0
    private fun posted(space: TaoAccountScope) = manager.activeNotifications.firstOrNull { it.tag == taoNotificationKey(space.slot, annaId) }?.notification
    private fun texts(space: TaoAccountScope) = posted(space)?.let(NotificationCompat.MessagingStyle::extractMessagingStyleFromNotification)?.messages?.map { it.text.toString() }

    // MARK: Receiving

    /** One contact writes to both accounts: two notifications, each naming its account, in front, behind and after a new process. */
    @Test fun bothReceiveAndEachIsNotifiedByItself() = runBlocking<Unit> {
        val host = two()
        assertTrue(host.syncInBackground())
        a.arrives(anna, "To one"); b.arrives(anna, "To two")
        assertTrue(host.syncInBackground())
        await("two notifications") { texts(primary) == listOf("To one") && texts(second) == listOf("To two") }
        assertNotNull(posted(primary)!!.extras.getCharSequence(android.app.Notification.EXTRA_SUB_TEXT))
        assertEquals(host.nameOf(second.slot), posted(second)!!.extras.getCharSequence(android.app.Notification.EXTRA_SUB_TEXT).toString())
        assertEquals(listOf(1, 1), listOf(host.unread(primary), host.unread(second)))
        // Android 11 and later title a conversation by its shortcut, and show nothing else of whose it is.
        if (Build.VERSION.SDK_INT >= 30) await("the title names the account") {
            ShortcutManagerCompat.getShortcuts(context, ShortcutManagerCompat.FLAG_MATCH_CACHED).filter { it.id == posted(second)?.shortcutId }.map { it.shortLabel.toString() } ==
                listOf("Anna · ${host.nameOf(second.slot)}")
        }

        // In front the other account still asks, by itself.
        host.setForeground(true)
        b.arrives(anna, "While you look at one")
        await("the one behind receives") { host.unread(second) == 2 }
        host.setForeground(false)

        // Killed: another host has nothing but the disk.
        close(host)
        b.arrives(anna, "After the kill")
        val again = host()
        assertTrue(again.syncInBackground())
        assertEquals(3, again.unread(second))
        assertEquals(1, again.unread(primary))
    }

    @Test fun twoAccountsOnOneServerAreTwoAccounts() = runBlocking<Unit> {
        val host = two(sameServer = true)
        a.arrives(anna, "To one"); b.arrives(anna, "To two"); b.arrives(anna, "Again")
        assertTrue(host.syncInBackground())
        assertEquals(listOf(1, 2), listOf(host.unread(primary), host.unread(second)))
    }

    /** One server that hangs keeps no other account waiting. */
    @Test fun aDeadServerDelaysNoOtherAccount() = runBlocking<Unit> {
        val host = two()
        assertTrue(host.syncInBackground())
        a.instead = { Thread.sleep(20_000); TaoFakeBroker.Answer(503, "{}") }
        b.arrives(anna, "On time")
        val started = System.currentTimeMillis()
        val pass = async(Dispatchers.IO) { host.syncInBackground() }
        await("the other one's message", 5) { host.unread(second) == 1 }
        assertTrue("took ${System.currentTimeMillis() - started} ms", System.currentTimeMillis() - started < 1_000)
        assertFalse(pass.isCompleted)
        pass.cancel()
    }

    /** An account behind keeps its chats open: what one with 5,000 messages costs (docs/client.md "Several accounts", "Receiving"). */
    @Test fun anOpenAccountOfFiveThousandMessagesFitsItsShare() = runBlocking<Unit> {
        fun used(): Long { repeat(3) { Runtime.getRuntime().gc(); System.runFinalization(); Thread.sleep(150) }; return Runtime.getRuntime().run { totalMemory() - freeMemory() } }
        keep(second, two, "http://127.0.0.1:9")
        val file = second.database("http://127.0.0.1:9", two.publicIdentity().accountId).also { it.parentFile!!.mkdirs() }
        TaoLocalStore(context, file.path, second.storeKey.sealer()).use { store ->
            store.commit(TaoChatChanges(contacts = listOf(TaoContact(annaId, "Anna", anna.publicIdentity().encryptionPublicKey, anna.publicIdentity().signingPublicKey, "person")),
                messages = (1..5_000).map { TaoMessage("m$it", annaId, "Message $it: " + "words ".repeat(20), 1_790_000_000_000 + it, it.toLong(), it % 2 == 0, "sent") }))
        }
        val before = used()
        val repository = TaoRepository(second, TaoAccountRegistry.of(context))
        repository.initialize()
        assertEquals(5_000, repository.localHistorySearchMessages().size)
        // Read once, as before the person moved to another account: only then are the chat's messages in memory.
        repository.openChat(annaId)
        await("its messages") { repository.state.value.openMessages.isNotEmpty() }
        val shown = repository.state.value.openMessages.size
        repository.closeChat()
        val cost = (used() - before) / (1024 * 1024)
        android.util.Log.i("TaoAccounts", "an open account of 5,000 messages: $cost MB of ${used() / (1024 * 1024)}, ${repository.state.value.chats.size} chat, $shown on screen")
        repository.shut()
        assertTrue("$cost MB", cost < 40)
    }

    // MARK: Whose push it is

    @Test fun aPushWakesOnlyTheAccountItsTagNames() = runBlocking<Unit> {
        val host = two()
        assertTrue(host.syncInBackground())
        val tags = TaoAccountRegistry.of(context).read().spaces.associate { it.slot to it.pushTag }
        suspend fun slots(tag: String?) = host.receivers(tag).map { it.space.slot }.toSet()
        assertEquals(setOf(second.slot), slots(tags[second.slot]))
        assertEquals(setOf("primary"), slots(tags["primary"]))
        assertEquals(emptySet<String>(), slots("somebody-who-left"))
        // Neither broker was given a tag here (no token on this phone's test build): a push without one may be anybody's.
        assertEquals(setOf("primary", second.slot), slots(null))

        a.broker.requests.clear()
        b.arrives(anna, "Pushed")
        assertTrue(host.messagePush(TaoPushMessage(annaId, "m"), tags[second.slot], 10_000))
        assertEquals(1, host.unread(second))
        assertTrue(a.broker.requests.none { it.path.startsWith("/v1/inbox") })
        assertTrue("one that left is nobody's", host.messagePush(TaoPushMessage(annaId, "m"), "somebody-who-left", 10_000))
    }

    // MARK: Showing, adding, order

    @Test fun showingAnAccountIsKeptAndClosesNothing() = runBlocking<Unit> {
        val host = two()
        assertEquals("primary", host.state.value.shown)
        val first = host.shown
        assertEquals(second.slot, host.show(second.slot)!!.space.slot)
        assertNull(host.show("zzzzzzzz12345678"))
        assertTrue(first === host.repository("primary"))
        assertEquals(second.slot, TaoAccountRegistry.of(context).read().active)
        host.rename(second.slot, " Work ")
        await("the name") { host.nameOf(second.slot) == "Work" }
        host.move(second.slot, down = false)
        await("the order") { host.state.value.accounts.map { it.slot } == listOf(second.slot, "primary") }
        host.rename(second.slot, "  ")
        await("its own name") { host.nameOf(second.slot) != "Work" }
        close(host)
        val again = host().apply { load() }
        assertEquals(second.slot, again.state.value.shown)
    }

    @Test fun anAccountIsAddedCancelledAndLimited() = runBlocking<Unit> {
        val host = two()
        val notices = async(Dispatchers.IO) { host.notices.first() }
        Thread.sleep(200)
        val begun = host.add()!!
        assertEquals(begun.space.slot, host.state.value.adding)
        assertEquals(begun.space.slot, host.state.value.shown)
        assertNull(begun.state.value.accountId)
        TaoIdentityStore(begun.space).deviceId()
        host.cancelAdding()
        assertEquals("primary", host.state.value.shown)
        assertNull(host.state.value.adding)
        assertEquals(2, TaoAccountRegistry.of(context).read().spaces.size)

        // Brought by a transfer: it takes the slot that was begun, and is the one shown.
        val third = identity(90)
        TaoFakeAccountServer(third, listOf("Anna" to anna)).use { c ->
            val added = host.add()!!
            added.importAccount(third.transferLink("other-device", "Other", c.url, ""))
            await("it has arrived") { host.state.value.run { adding == null && accounts.size == 3 && shown == added.space.slot } }
            assertEquals(third.publicIdentity().accountId, host.shown.state.value.accountId)
            assertEquals(one.publicIdentity().accountId, host.repository("primary").state.value.accountId)
            // The same account again: it is shown, not made twice.
            assertTrue(host.takesTransfer(host.repository("primary"), third.publicIdentity().accountId, third.transferLink("x", "X", c.url, ""), viaLink = false))
            assertEquals(3, host.state.value.accounts.size)
        }
        TaoAccountRegistry.of(context).update { list -> listOf("limitaaaaaaaaaaa", "limitbbbbbbbbbbb").fold(list) { l, s -> l.opened(s, a.url, "ab".repeat(32), "d") } }
        await("five") { host.state.value.full }
        assertNull(host.add())
        assertEquals(context.resources.getQuantityString(R.plurals.accounts_limit, 5, 5), withTimeout(5_000) { notices.await() })
        third.close()
    }

    // MARK: One lock

    @Test fun oneServersExemptionDoesNotOpenTheLock() = runBlocking<Unit> {
        two()
        TaoAppLock.setAdminExempt("primary", true)
        assertFalse(TaoAppLock.adminExempt.value)
        assertEquals(setOf(second.slot), TaoAppLock.notExemptedBy.value)
        TaoAppLock.setAdminExempt(second.slot, true)
        assertTrue(TaoAppLock.adminExempt.value)
        TaoAppLock.setMinIntervalSeconds("primary", 1_800); TaoAppLock.setMinIntervalSeconds(second.slot, 600)
        assertEquals(600L, TaoAppLock.minIntervalSeconds.value)
    }

    // MARK: One account's trouble is its own

    @Test fun aFrozenAccountLeavesTheOtherWorking() = runBlocking<Unit> {
        val host = two()
        assertTrue(host.syncInBackground())
        a.instead = { if (it.path == "/v1/server-info") null else TaoFakeBroker.Answer(403, """{"error":"account_frozen"}""") }
        b.arrives(anna, "Still here")
        host.syncInBackground()
        await("frozen") { host.repository("primary").state.value.frozen != null }
        assertEquals(1, host.unread(second))
        assertNull(host.repository(second.slot).state.value.frozen)
        assertEquals(0, taoAccountUnread(host.repository("primary").state.value))
    }

    private fun contents(space: TaoAccountScope) = (File(context.applicationInfo.dataDir, "shared_prefs").listFiles()!!.toList() + context.filesDir.walkBottomUp() +
        context.getDatabasePath("tao.db").parentFile!!.listFiles()!!).filter { it.isFile && it.name.startsWith("tao") && !it.name.startsWith("tao_push") && !it.name.startsWith("tao_app_lock") && !it.path.contains("/datastore/") }
        .filter { it.path.contains(second.slot) == (space === second) }.associate { it.name to it.readBytes().contentHashCode() }

    private fun devices(only: Boolean) = TaoFakeBroker.Answer(200, JSONObject().put("devices", JSONArray().put(
        JSONObject().put("device_id", TaoIdentityStore(second).deviceId()).put("this_device", true)).apply {
        if (!only) put(JSONObject().put("device_id", "mac").put("label", "Mac"))
    }).toString())

    /** The server hears it first, signed by the device's own key; then this space goes, and no byte of the other one. */
    @Test fun signingOutErasesOnlyThatAccount() = runBlocking<Unit> {
        b.capabilities = b.capabilities + listOf(TAO_DEVICE_SIGN_OUT, "device-keys-v2")
        val host = two()
        assertTrue(host.syncInBackground())
        val leaving = host.repository(second.slot)
        assertTrue(leaving.state.value.supportsSignOut)
        assertFalse(host.repository("primary").state.value.supportsSignOut)
        b.instead = { if (it.path == "/v1/devices" && it.method == "GET") devices(only = false) else null }
        assertEquals(TaoSignOut.Confirm(only = false), leaving.signOutQuestion())
        host.show(second.slot)
        Thread.sleep(500)
        val before = contents(primary)
        assertTrue(before.size >= 2)

        leaving.signOut(only = false)
        await("it left") { host.state.value.accounts.map { it.slot } == listOf("primary") && host.state.value.shown == "primary" }
        assertEquals("{}", String(b.requests("POST", "/v1/devices/").last { it.path.endsWith("/sign-out") }.body))
        assertFalse(TaoIdentityStore(second).hasIdentity())
        assertEquals(before, contents(primary))
        assertEquals(listOf("primary"), TaoAccountRegistry.of(context).read().spaces.map { it.slot })
        assertNull(host.shown.state.value.wiped)
        a.arrives(anna, "Still here")
        assertTrue(host.syncInBackground())
        assertEquals(1, host.unread(primary))
    }

    /** The list was out of date: the server says it is the last device, and `last_device` goes only after that was agreed to. */
    @Test fun theLastDeviceIsAskedAboutHarder() = runBlocking<Unit> {
        b.capabilities = b.capabilities + listOf(TAO_DEVICE_SIGN_OUT, "device-keys-v2")
        val host = two()
        assertTrue(host.syncInBackground())
        val leaving = host.repository(second.slot)
        b.instead = { request ->
            when {
                request.path == "/v1/devices" && request.method == "GET" -> devices(only = true)
                request.path.endsWith("/sign-out") && !String(request.body).contains("last_device") -> TaoFakeBroker.Answer(409, """{"error":"last_device"}""")
                else -> null
            }
        }
        assertEquals(TaoSignOut.Confirm(only = true), leaving.signOutQuestion())
        assertEquals(TaoSignOut.Confirm(only = true), leaving.signOut(only = false))
        assertTrue(TaoIdentityStore(second).hasIdentity())
        host.ownerCheck = TaoOwnerCheck { false }
        assertEquals(TaoSignOut.Cancelled, leaving.signOut(only = true))
        assertEquals(1, b.requests("POST", "/v1/devices/").count { it.path.endsWith("/sign-out") })
        host.ownerCheck = TaoOwnerCheck { true }
        leaving.signOut(only = true)
        await("it left") { host.state.value.accounts.size == 1 }
        assertEquals("""{"last_device":true}""", String(b.requests("POST", "/v1/devices/").last { it.path.endsWith("/sign-out") }.body))
    }

    /** Refused or not answered: nothing goes. An answer that was lost is understood by the next refusal, a stranger's is not followed. */
    @Test fun onlyAnAnswerErasesAndALostOneIsFollowed() = runBlocking<Unit> {
        b.capabilities = b.capabilities + listOf(TAO_DEVICE_SIGN_OUT, "device-keys-v2")
        val host = two()
        assertTrue(host.syncInBackground())
        val leaving = host.repository(second.slot)
        val gone = TaoFakeBroker.Answer(403, """{"error":"device_signed_out"}""")
        // Nobody asked for it here: a broker's word alone erases nothing.
        b.instead = { if (it.path == "/v1/server-info") null else gone }
        host.syncInBackground()
        Thread.sleep(500)
        assertTrue(TaoIdentityStore(second).hasIdentity())
        b.instead = { if (it.path.endsWith("/sign-out")) TaoFakeBroker.Answer(400, """{"error":"the device of a server-trusted bot cannot sign out"}""") else null }
        assertTrue(leaving.signOut(only = false) is TaoSignOut.Refused)
        b.instead = { if (it.path == "/v1/server-info") null else gone }
        host.syncInBackground()
        Thread.sleep(500)
        assertTrue("refused is not asked", TaoIdentityStore(second).hasIdentity())

        b.instead = { if (it.path.endsWith("/sign-out")) TaoFakeBroker.Answer(502, "") else null }
        assertEquals(TaoSignOut.Offline, leaving.signOut(only = false))
        assertTrue(TaoIdentityStore(second).hasIdentity())
        b.instead = { if (it.path == "/v1/server-info") null else gone }
        host.syncInBackground()
        await("the lost answer is understood") { host.state.value.accounts.size == 1 && !TaoIdentityStore(second).hasIdentity() }
    }

    /** An account leaves while another one is being set up: that setup stays on screen, and still makes its account. */
    @Test fun aSetupOutlivesAnAccountThatLeaves() = runBlocking<Unit> {
        val host = two()
        assertTrue(host.syncInBackground())
        val begun = host.add()!!
        host.repository(second.slot).signOutHere()
        await("it left") { host.state.value.accounts.map { it.slot } == listOf("primary") }
        await("the setup is shown") { host.state.value.run { adding == begun.space.slot && shown == begun.space.slot } }
        assertTrue(begun === host.shown)
        // Even the last one: Cancel or go on, the page is the same.
        host.repository("primary").signOutHere()
        await("nobody else") { host.state.value.accounts.isEmpty() }
        await("still the setup") { host.state.value.run { adding == begun.space.slot && shown == begun.space.slot } }
        val third = identity(90)
        TaoFakeAccountServer(third, listOf("Anna" to anna)).use { c ->
            begun.importAccount(third.transferLink("other-device", "Other", c.url, ""))
            await("it has arrived") { host.state.value.run { adding == null && accounts.map { it.slot } == listOf(begun.space.slot) } }
            assertEquals(third.publicIdentity().accountId, host.shown.state.value.accountId)
            assertTrue(TaoIdentityStore(begun.space).hasIdentity())
        }
        third.close()
    }

    /** The device is wiped with a setup begun: the setup closes with it, and leaves nothing behind. */
    @Test fun aWipedDeviceClosesTheSetupToo() = runBlocking<Unit> {
        keep(primary, one, a.url)
        val host = host()
        assertTrue(host.load())
        await("open") { host.shown.state.value.accountId != null }
        val begun = host.add()!!
        TaoIdentityStore(begun.space).deviceId()
        assertFalse(host.makesAnother("primary"))
        val gone = host.repository("primary")
        // As the repository does it: the device is erased, the list with it, and then it says so.
        taoEraseSpace(primary)
        TaoAccountRegistry.of(context).erase()
        host.left(gone, TaoLeaving.WIPED_DEVICE, "")
        await("closed") { host.state.value.run { adding == null && accounts.isEmpty() } && host.shown !== gone && host.shown !== begun }
        assertNull(TaoIdentityStore(begun.space).storedDeviceId())
        val link = one.transferLink("other-device", "Other", a.url, "")
        // Closed for good: what the page would still ask of it does nothing.
        assertTrue(runCatching { begun.importAccount(link) }.isFailure)
        assertFalse(TaoIdentityStore(begun.space).hasIdentity())
    }

    /** The only account leaves while another one is on its way: the device is not erased under it. */
    @Test fun theLastAccountLeavesTheOneThatIsBeingMade() = runBlocking<Unit> {
        keep(primary, one, a.url)
        val host = host()
        assertTrue(host.load())
        await("open") { host.shown.state.value.accountId != null }
        val begun = host.add()!!
        val answers = java.util.concurrent.CountDownLatch(1)
        b.instead = { if (it.path == "/v1/accounts" && it.method == "POST") { answers.await(20, java.util.concurrent.TimeUnit.SECONDS); TaoFakeBroker.Answer(200, "{}") } else null }
        val making = launch(Dispatchers.IO) { begun.createAccount(b.url, "New") }
        try {
            await("on its way") { host.makesAnother("primary") }
            host.repository("primary").signOutHere()
            await("it left") { host.state.value.accounts.isEmpty() && !TaoIdentityStore(primary).hasIdentity() }
            assertEquals(begun.space.slot, host.state.value.shown)
        } finally { answers.countDown() }
        making.join()
        await("the other one arrives") { host.state.value.run { adding == null && accounts.map { it.slot } == listOf(begun.space.slot) } }
        assertTrue(begun === host.shown && TaoIdentityStore(begun.space).hasIdentity())
        assertNull(TaoWipeMarker.read(context))
    }

    // MARK: Sharing (docs/client.md "Sharing into TaoS", "Chats in the share sheet")

    private fun targets() = ShortcutManagerCompat.getShortcuts(context, ShortcutManagerCompat.FLAG_MATCH_DYNAMIC or ShortcutManagerCompat.FLAG_MATCH_CACHED)
        .filter { it.id.startsWith(TaoShareTargets.PREFIX) }
    private val text = TaoShareIntent(emptyList(), "Look at this")

    /** Both accounts know Anna: each has its own chat in the share sheet, and a share goes to the account whose chat was picked. */
    @Test fun aShareGoesToTheAccountOfThePickedChat() = runBlocking<Unit> {
        assumeTrue(TaoShareTargets.supported)
        val host = two()
        assertTrue(host.syncInBackground())
        a.arrives(anna, "To one"); b.arrives(anna, "To two")
        assertTrue(host.syncInBackground())
        host.setForeground(true)
        host.keepShareTargets()
        Thread.sleep(2_000)
        assertEquals("nobody was written to", 0, targets().size)
        for (space in listOf(primary, second)) host.repository(space.slot).run { openChat(annaId); sendMessage("Hello"); closeChat() }
        await("two targets") { targets().size == 2 }
        // Android learns names and random ids: no account, no key, no slot.
        val names = targets().associateBy { it.shortLabel.toString() }
        assertEquals(setOf("Anna · ${host.nameOf("primary")}", "Anna · ${host.nameOf(second.slot)}"), names.keys)
        for (target in targets()) for (secret in listOf(annaId, second.slot, one.publicIdentity().accountId)) assertFalse(target.id.contains(secret))

        assertEquals("primary", host.state.value.shown)
        val open = host.receiveShare(text, names.getValue("Anna · ${host.nameOf(second.slot)}").id)!!
        assertNull(host.repository("primary").state.value.incomingShare)
        // Until the unlock it only waits, in its own account.
        assertEquals("primary", host.state.value.shown)
        open(host)
        assertEquals(second.slot, host.state.value.shown)
        val repository = host.repository(second.slot)
        assertEquals(annaId, repository.state.value.openChatId)
        assertEquals("Look at this", repository.takeShare(annaId)?.text)
        // Nothing is sent, by either.
        assertEquals(listOf(1, 1), listOf(a.sent().size, b.sent().size))

        // The launcher's own use of one opens its chat.
        host.openTarget(names.getValue("Anna · ${host.nameOf("primary")}").id)
        assertEquals("primary" to annaId, host.state.value.shown to host.shown.state.value.openChatId)
        host.show(second.slot)

        // The one that waited gives way to a newer share, which asks for its chat.
        val stale = host.receiveShare(text, names.getValue("Anna · ${host.nameOf("primary")}").id)!!
        assertNull(host.receiveShare(TaoShareIntent(emptyList(), "Newer"), null))
        stale(host)
        assertEquals(second.slot, host.state.value.shown)
        assertNull(host.repository("primary").state.value.incomingShare)
        assertEquals("Newer" to null, repository.state.value.incomingShare!!.let { it.text to it.target })

        // A chat picked in one account is not the same person's chat in the other.
        repository.shareTo(annaId)
        host.show("primary")
        assertNull(host.repository("primary").state.value.incomingShare!!.target)
        assertNull(host.repository("primary").takeShare(annaId))
        host.repository("primary").cancelShare()
    }

    /** A blocked chat, the switch, an account that leaves and a wipe take their targets with them; an id from before opens nobody's chat. */
    @Test fun targetsGoWithWhatTheyStandFor() = runBlocking<Unit> {
        assumeTrue(TaoShareTargets.supported)
        val host = two()
        assertTrue(host.syncInBackground())
        a.arrives(anna, "To one"); b.arrives(anna, "To two")
        assertTrue(host.syncInBackground())
        host.setForeground(true)
        host.keepShareTargets()
        for (space in listOf(primary, second)) host.repository(space.slot).run { openChat(annaId); sendMessage("Hello"); closeChat() }
        await("two targets") { targets().size == 2 }
        val left = targets().first { it.shortLabel == "Anna · ${host.nameOf(second.slot)}" }.id
        val stays = targets().first { it.id != left }.id

        TaoShareTargets.want(context, false)
        await("the switch takes them") { targets().isEmpty() }
        TaoShareTargets.want(context, true)
        await("and gives them back") { targets().map { it.id }.toSet() == setOf(left, stays) }

        host.repository(second.slot).signOutHere()
        await("its target went, the other has no account's name now") { targets().map { it.id to it.shortLabel.toString() } == listOf(stays to "Anna") }
        assertNull(host.receiveShare(text, left))
        assertNull(host.repository("primary").state.value.incomingShare!!.target)
        host.repository("primary").cancelShare()

        taoEraseDevice(context, TaoWipeMarker(TaoWipeMarker.BY_ADMIN, System.currentTimeMillis()))
        assertEquals(0, targets().size)
        TaoWipeMarker.clear(context)
    }

    /** The only account of the device: the first run, not the "erased" page. */
    @Test fun signingOutOfTheOnlyAccountIsAFirstRun() = runBlocking<Unit> {
        keep(primary, one, a.url)
        val host = host()
        assertTrue(host.load())
        await("open") { host.shown.state.value.accountId != null }
        val leaving = host.shown
        leaving.signOutHere()
        await("the first run") { host.shown !== leaving && host.shown.state.value.ready && host.state.value.accounts.isEmpty() }
        assertNull(host.shown.state.value.accountId)
        assertNull(host.shown.state.value.wiped)
        assertFalse(TaoIdentityStore(primary).hasIdentity())
        assertEquals(0, a.requests("POST", "/v1/devices/").count { it.path.endsWith("/sign-out") })
    }

    // MARK: Actions and links

    /** Reply on the account that is not shown goes from it, and switches nothing. */
    @Test fun anActionIsItsAccountsAndSwitchesNothing() = runBlocking<Unit> {
        val host = two()
        b.arrives(anna, "Hi")
        assertTrue(host.syncInBackground())
        TaoNotificationActionStore(second).keep(TaoNotificationAction("11111111-2222-3333-4444-555555555555", TaoNotificationAction.Kind.REPLY,
            two.publicIdentity().accountId, annaId, "From two", lockDue = false, at = System.currentTimeMillis()))
        assertTrue(host.performNotificationActions())
        assertEquals(listOf("From two"), b.sent().map { it.getString("text") })
        assertTrue(a.sent().isEmpty())
        assertEquals("primary", host.state.value.shown)
    }

    @Test fun aContactLinkAsksWhoseItIsUnlessItSays() = runBlocking<Unit> {
        val host = two()
        host.handleLink("taos://contact-bundle/ABCD")
        assertEquals(listOf("primary", second.slot), host.state.value.choice!!.slots)
        host.dismissChoice()
        host.handleLink("taos://contact-bundle/ABCD?server=" + java.net.URLEncoder.encode(b.url, "UTF-8"))
        assertNull(host.state.value.choice)
        assertEquals(second.slot, host.state.value.shown)
        val notice = async(Dispatchers.IO) { host.notices.first() }
        Thread.sleep(200)
        host.handleLink("taos://contact-bundle/ABCD?server=https%3A%2F%2Felsewhere.example")
        assertEquals(context.getString(R.string.link_other_server, "elsewhere.example"), withTimeout(5_000) { notice.await() })
    }

    /** docs/protocol.md "Baukode", "The server mark": one account takes the code, several are asked about, none is told. */
    @Test fun aContactsBaukodeIsForTheAccountOfItsServer() = runBlocking<Unit> {
        val host = two()
        val link = "taos://contact-bundle/AbCdEfGhIjKlMnOp"
        val first = host.repository("primary")
        assumeTrue("one pair of ports in 256 has one mark", taoServerMark(a.url) != taoServerMark(b.url))
        assertEquals(true, host.takesContactCode(first, link, taoServerMark(a.url)))
        assertNull(host.state.value.choice)
        val notice = async(Dispatchers.IO) { host.notices.first() }
        Thread.sleep(200)
        assertEquals(false, host.takesContactCode(first, link, taoServerMark("https://elsewhere.example")))
        assertEquals(context.getString(R.string.baukode_other_server), withTimeout(5_000) { notice.await() })
        assertEquals("primary", host.state.value.shown)
        assertEquals(false, host.takesContactCode(first, link, taoServerMark(b.url)))
        withTimeout(5_000) { host.state.first { it.shown == second.slot } }
    }

    @Test fun aContactsBaukodeAsksWhichOfTwoAccountsOfItsServer() = runBlocking<Unit> {
        val host = two(sameServer = true)
        assertEquals(false, host.takesContactCode(host.repository("primary"), "taos://contact-bundle/AbCdEfGhIjKlMnOp", taoServerMark(a.url)))
        assertEquals(listOf("primary", second.slot), host.state.value.choice!!.slots)
    }
}
