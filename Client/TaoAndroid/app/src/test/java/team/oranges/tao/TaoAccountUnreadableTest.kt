package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * docs/client.md "An unreadable account": account keys that are here but do not open are an error to
 * retry — the app lock still counts an account, nothing offers the first run, and nothing is erased.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoAccountUnreadableTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val preferences get() = context.getSharedPreferences("tao_identity", Context.MODE_PRIVATE)

    @Before fun seed() {
        preferences.edit().clear()
            .putString(TaoIdentityStore.IDENTITY_KEY, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
            .putString(TaoIdentityStore.SERVER_URL_KEY, "https://127.0.0.1:9")
            .commit()
    }

    @After fun clean() { preferences.edit().clear().commit() }

    @Test fun keysThatDoNotOpenAreAnErrorNotAnEmptyDevice() = runBlocking {
        val repository = TaoRepository(TaoAccountScope.primary(context))
        repository.initialize()
        val state = repository.state.value
        assertTrue(state.ready)
        assertNull(state.accountId)
        assertTrue(state.accountUnreadable)
        assertTrue(taoHasAccount(state))
        // Nothing was erased: the sealed keys are where they were.
        assertEquals("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", preferences.getString(TaoIdentityStore.IDENTITY_KEY, null))
    }

    @Test fun noKeysAtAllIsTheFirstRun() = runBlocking {
        preferences.edit().clear().commit()
        val repository = TaoRepository(TaoAccountScope.primary(context))
        repository.initialize()
        assertTrue(repository.state.value.ready)
        assertFalse(repository.state.value.accountUnreadable)
        assertFalse(taoHasAccount(repository.state.value))
    }
}
