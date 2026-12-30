package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeNotNull
import org.junit.Before
import org.junit.Test

/**
 * docs/client.md "Signing out" against a real broker, which only a run that names one has (README "Tests"):
 * `-Pandroid.testInstrumentationRunnerArguments.taoBroker=http://127.0.0.1:1033`, and `taoInvite`, the code of an
 * invitation there. It makes an account and leaves it without a device.
 */
class TaoSignOutBrokerTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val broker: String? = InstrumentationRegistry.getArguments().getString("taoBroker")
    private val invite: String? = InstrumentationRegistry.getArguments().getString("taoInvite")
    private val primary = TaoAccountScope.primary(context)
    private val second = TaoAccountScope.of(context, "abcdefgh12345678")
    private val open = mutableListOf<TaoRepository>()

    private fun clean() {
        TaoAccountRegistry.of(context).erase()
        taoEraseSpace(second); taoEraseSpace(primary)
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }

    @Before fun setUp() { assumeNotNull(broker); clean() }
    @After fun tearDown() { if (broker != null) { open.forEach { it.shut() }; Thread.sleep(300); clean() } }

    private fun repository(space: TaoAccountScope) = TaoRepository(space, TaoAccountRegistry.of(context)).also { open += it; it.ownerCheck = TaoOwnerCheck { true } }

    @Test fun aDeviceSignsOutAndTheOnlyOneOnlyWhenAgreed() = runBlocking<Unit> {
        val first = repository(primary)
        first.initialize()
        first.createAccount(broker!!, "Sign-out test", inviteCode = invite)
        assertTrue(first.syncInBackground())
        assertTrue(first.state.value.supportsSignOut)

        // A second device of the same account, in a space of its own.
        val other = repository(second)
        other.initialize()
        other.importAccount(TaoIdentityStore(primary).loadIdentity()!!.use { it.transferLink(first.state.value.deviceId!!, "First", broker, "") })
        assertTrue(other.syncInBackground())
        assertEquals(first.state.value.accountId, other.state.value.accountId)
        assertEquals(TaoSignOut.Confirm(only = false), other.signOutQuestion())
        val left = other.state.value.deviceId
        assertEquals(TaoSignOut.Done, other.signOut(only = false))
        assertFalse(TaoIdentityStore(second).hasIdentity())

        // The one that stays is told, and is the only one now: the server itself says so to a client that did not know.
        assertTrue(first.syncInBackground())
        val line = first.state.value.systemFeed!!.messages.last { it.code == "device.signed_out" }
        assertEquals(left, line.params["device_id"])
        assertEquals(TaoSignOut.Confirm(only = true), first.signOutQuestion())
        assertEquals(TaoSignOut.Confirm(only = true), first.signOut(only = false))
        assertTrue(TaoIdentityStore(primary).hasIdentity())
        assertEquals(TaoSignOut.Done, first.signOut(only = true))
        assertFalse(TaoIdentityStore(primary).hasIdentity())
        assertNull(first.state.value.accountId)
        assertNull(first.state.value.wiped)
    }
}
