package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** docs/client.md "Live locations" and "Local store encryption": the phone's running shares are kept sealed, `live-location/<account>`. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoLiveShareStoreTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val preferences get() = context.getSharedPreferences(TaoLiveShareStore.PREFERENCES, Context.MODE_PRIVATE)
    private val sealer = TaoLocalSealer(ByteArray(32) { it.toByte() })
    private val share = TaoLiveShare("contact-1", "Wika", "target-1", until = 1_800_000_000_000L, seq = 3)

    @Before fun clean() { preferences.edit().clear().commit() }

    @Test fun sharesAreSealedAndNameNoOneInTheClear() {
        val store = TaoLiveShareStore(preferences) { sealer }
        store.write("acc-1", listOf(share))
        val kept = preferences.all
        assertEquals(setOf("sealed.acc-1"), kept.keys)
        assertFalse((kept["sealed.acc-1"] as String).contains("Wika"))
        assertEquals(listOf(share), store.read("acc-1"))
        // Sealed for this account only: another account's purpose does not open it.
        preferences.edit().putString("sealed.acc-2", kept["sealed.acc-1"] as String).commit()
        assertEquals(emptyList<TaoLiveShare>(), store.read("acc-2"))
    }

    @Test fun thePlaintextOfAnEarlierVersionIsReadOnceAndGoesWithTheFirstWrite() {
        preferences.edit().putString("shares.acc-1", JSONArray(listOf(share.toJson())).toString()).commit()
        val store = TaoLiveShareStore(preferences) { sealer }
        assertEquals(listOf(share), store.read("acc-1"))
        store.write("acc-1", store.read("acc-1"))
        assertNull(preferences.getString("shares.acc-1", null))
        assertTrue(preferences.contains("sealed.acc-1"))
        assertEquals(listOf(share), store.read("acc-1"))
    }

    @Test fun aSealThatDoesNotOpenIsNoSharesAndRemoveTakesEverything() {
        TaoLiveShareStore(preferences) { sealer }.write("acc-1", listOf(share))
        val otherKey = TaoLiveShareStore(preferences) { TaoLocalSealer(ByteArray(32) { 9 }) }
        assertEquals(emptyList<TaoLiveShare>(), otherKey.read("acc-1"))
        preferences.edit().putString("shares.acc-1", "[]").commit()
        otherKey.remove("acc-1")
        assertTrue(preferences.all.isEmpty())
    }
}
