package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File
import java.security.KeyStoreException

/** docs/client.md "Several accounts": the registry, and where each account's data is. */
@RunWith(RobolectricTestRunner::class)
class TaoAccountRegistryTest {
    @get:Rule val folder = TemporaryFolder()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val slot = "abcdefgh12345678"

    /** The Keystore's part, which answers, does not answer now, or has lost the key. */
    private class Cipher : TaoRegistryCipher {
        var problem: Exception? = null
        private val key = TaoLocalSealer(ByteArray(32) { 5 })
        override fun seal(plain: ByteArray) = key.seal("test", plain)
        override fun open(sealed: ByteArray): ByteArray { problem?.let { throw it }; return key.open("test", sealed) }
        override fun erase() { problem = TaoRegistryKeyLost() }
    }
    private val cipher = Cipher()
    private val file get() = File(folder.root, "accounts.sealed")
    private var found = emptyList<TaoAccountEntry>()
    private fun registry() = TaoAccountRegistry(file, cipher) { found }
    private fun entry(slot: String, account: String = "", order: Int = 0) = TaoAccountEntry(slot, "https://a.example", account, "device-$slot", "tag-$slot", order)

    @Before fun clean() { found = emptyList() }

    @Test fun readingWritesNothingAndTheFirstOpenedAccountWritesTheList() {
        assertEquals(TaoAccountList(), registry().read())
        assertFalse(file.exists())
        // The keys of the primary account are on disk but did not open: still nothing.
        found = listOf(entry("primary"))
        assertEquals(TaoAccountList(), registry().read())
        assertFalse(file.exists())

        val first = registry().update { it.opened("primary", "https://a.example", "anna", "phone") }
        assertEquals(listOf("accounts.sealed"), folder.root.list()!!.toList())
        assertFalse("sealed", file.readText(Charsets.ISO_8859_1).contains("anna"))
        assertEquals("another process", first, registry().read())
        assertTrue(first["primary"]!!.pushTag.matches(Regex("[A-Za-z0-9_-]{22}")))
    }

    @Test fun openingAgainKeepsTheTagUnlessItIsAnotherAccount() {
        val registry = registry()
        val tag = registry.update { it.opened("primary", "https://a.example", "anna", "phone") }["primary"]!!.pushTag
        val moved = registry.update { it.opened("primary", "https://b.example", "anna", "phone-2") }["primary"]!!
        assertEquals(tag, moved.pushTag)
        assertEquals("https://b.example" to "phone-2", moved.serverUrl to moved.deviceId)
        assertNotEquals(tag, registry.update { it.opened("primary", "https://b.example", "bob", "phone-2") }["primary"]!!.pushTag)
    }

    /** A Keystore that does not answer now says nothing about which accounts there are. */
    @Test fun aListThatDoesNotOpenNowIsAnErrorAndStays() {
        registry().update { it.opened("primary", "https://a.example", "anna", "phone").opened(slot, "https://b.example", "bob", "phone-2") }
        val bytes = file.readBytes()
        cipher.problem = KeyStoreException("busy")
        assertThrows(KeyStoreException::class.java) { registry().read() }
        assertThrows(KeyStoreException::class.java) { registry().update { TaoAccountList() } }
        assertTrue(bytes.contentEquals(file.readBytes()))
        cipher.problem = null
        assertEquals(2, registry().read().spaces.size)
    }

    @Test fun aLostKeyBringsTheListBackFromTheSlotsOnDisk() {
        registry().update { it.opened("primary", "https://a.example", "anna", "phone").opened(slot, "https://b.example", "bob", "phone-2") }
        cipher.problem = TaoRegistryKeyLost()
        found = listOf(entry("primary"), entry(slot))
        val list = registry().read()
        assertEquals(listOf("primary" to 0, slot to 1), list.spaces.map { it.slot to it.order })
        // Whose each is, it says when it opens; its tag is a new one, and stays.
        assertEquals("tag-$slot", list.opened(slot, "https://b.example", "bob", "phone-2")[slot]!!.pushTag)
    }

    /** The process died after the keys were saved and before the list was. */
    @Test fun keysTheListLacksAreAnAccountAllTheSame() {
        registry().update { it.opened("primary", "https://a.example", "anna", "phone") }
        found = listOf(entry("primary"), entry(slot))
        assertEquals(listOf("primary", slot), registry().read().spaces.map { it.slot })
    }

    @Test fun leavingShowsTheNextInOrder() {
        val list = TaoAccountList(slot, listOf(entry("primary", "anna", 0), entry(slot, "bob", 1), entry("zzzzzzzzzzzzzzzz", "carl", 2)))
        assertEquals("primary", list.without(slot).active)
        assertEquals(slot, list.without("primary").active)
        assertEquals("primary", TaoAccountList(slot, listOf(entry(slot))).without(slot).active)
        assertEquals(list, TaoAccountList.fromJson(list.toJson()))
        assertNull(list["nothing"])
    }

    /** Today's account keeps every name it had (docs/client.md "Several accounts"); another's say nothing of whose it is. */
    @Test fun thePrimaryAccountStaysWhereItIs() {
        val primary = TaoAccountScope.primary(context)
        assertEquals(context.filesDir, primary.filesDir)
        assertEquals(context.cacheDir, primary.cacheDir)
        assertEquals("tao_identity", primary.preferencesName("tao_identity"))
        assertEquals("tao_identity_aes_gcm_v1" to "tao_local_store", primary.identityAlias to primary.storeAlias)
        assertEquals("tao-${TaoStoreScope.key("https://a.example", "anna")}.db", primary.database("https://a.example", "anna").name)

        val other = TaoAccountScope.of(context, slot)
        assertEquals(File(context.filesDir, "spaces/$slot"), other.filesDir)
        assertEquals(File(context.cacheDir, "spaces/$slot"), other.cacheDir)
        assertEquals("tao_identity.$slot", other.preferencesName("tao_identity"))
        assertEquals("tao_identity.$slot" to "tao_local_store.$slot", other.identityAlias to other.storeAlias)
        assertEquals("tao-s-$slot.db", other.database("https://a.example", "anna").name)
        assertThrows(IllegalArgumentException::class.java) { TaoAccountScope.of(context, "../primary") }
        assertTrue(TaoAccountScope.isSlot(TaoAccountScope.newSlot()))
    }

    @Test fun eachAccountHasItsOwnClockDeviceAndChains() {
        val primary = TaoAccountScope.primary(context); val other = TaoAccountScope.of(context, slot)
        val now = System.currentTimeMillis() / 1000
        primary.memory.clock.adopt(now, now); other.memory.clock.adopt(now + 600, now)
        assertEquals(0L to 600L, primary.memory.clock.offsetSeconds to other.memory.clock.offsetSeconds)
        assertNotEquals(TaoIdentityStore(primary).deviceId(), TaoIdentityStore(other).deviceId())
        primary.memory.bindings.setBound("https://a.example", "anna", "phone", true)
        assertFalse(other.memory.bindings.isBound("https://a.example", "anna", "phone"))
        // The token is the phone's, what a server has of it the account's.
        TaoPush(primary).registered = TaoPushRegistration("https://a.example", "anna", "phone", "token", "muted", "tag")
        assertNull(TaoPush(other).registered)
        assertEquals("tag", TaoPush(primary).registered!!.pushTag)
    }
}
