package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.Locale

/** docs/client.md "App lock": the broker's interval is kept, an hour before any; Settings says it in words. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoAppLockStorageTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    private fun TaoAppLockStorage.together() = save(taoLockOfAll(ofAccounts()))

    @Test fun theIntervalIsKeptAndAnHourBeforeAny() {
        val storage = TaoAppLockStorage(context)
        assertEquals(3_600L, storage.interval())
        for ((heard, kept) in listOf(900L to 900L, 0L to 0L, 86_400L to 3_600L)) {
            storage.saveInterval(TaoAccountScope.PRIMARY, heard)
            storage.together()
            assertEquals(kept, TaoAppLockStorage(context).interval())
        }
    }

    @Test fun theExemptionAndTheLocalOverrideAreKeptAndOffBeforeAny() {
        val storage = TaoAppLockStorage(context)
        assertEquals(false, storage.adminExempt())
        assertEquals(false, storage.lockAnyway())
        storage.saveAdminExempt(TaoAccountScope.PRIMARY, true)
        storage.together()
        storage.saveLockAnyway(true)
        assertEquals(true, TaoAppLockStorage(context).adminExempt())
        assertEquals(true, TaoAppLockStorage(context).lockAnyway())
        storage.saveAdminExempt(TaoAccountScope.PRIMARY, false)
        storage.together()
        assertEquals(false, storage.adminExempt())
    }

    /** What a build with one account left is the primary account's; a second one, not heard of yet, ends the exemption, and leaving gives it back. */
    @Test fun theOneAccountsValuesBecomeThePrimarys() {
        context.getSharedPreferences(TaoAppLockStorage.PREFERENCES, Context.MODE_PRIVATE).edit().putLong("min_interval_seconds", 900).putBoolean("admin_exempt", true).commit()
        val storage = TaoAppLockStorage(context)
        storage.split()
        assertEquals(mapOf("primary" to TaoAccountLock(900, true)), storage.ofAccounts())
        storage.keepAccounts(setOf("primary", "second"))
        storage.together()
        assertEquals(false, storage.adminExempt())
        assertEquals(900L, storage.interval())
        storage.split()
        assertEquals("only once", TaoAccountLock(null, false), storage.ofAccounts()["second"])
        storage.keepAccounts(setOf("primary"))
        storage.together()
        assertEquals(true, storage.adminExempt())
    }

    @Test fun oneLockForAllIsTheStrictest() {
        assertEquals(TaoLockOfAll(3_600, false, emptySet()), taoLockOfAll(emptyMap()))
        assertEquals(TaoLockOfAll(600, false, setOf("b")), taoLockOfAll(mapOf("a" to TaoAccountLock(1_800, true), "b" to TaoAccountLock(600, false))))
        assertEquals(TaoLockOfAll(0, true, emptySet()), taoLockOfAll(mapOf("a" to TaoAccountLock(0, true), "b" to TaoAccountLock(null, true))))
        // Nobody exempts: there is no exemption for anyone to be in the way of.
        assertEquals(TaoLockOfAll(900, false, emptySet()), taoLockOfAll(mapOf("a" to TaoAccountLock(900, false), "b" to TaoAccountLock(null, false))))
    }

    @Test fun noMarkIsNoUnlock() {
        val storage = TaoAppLockStorage(context)
        assertEquals(null, storage.mark())
        storage.clearMark()
        assertEquals(null, storage.mark())
    }

    @Test fun theIntervalInWords() {
        assertEquals("1 hour", taoLockIntervalText(3_600, Locale.ENGLISH))
        assertEquals("30 minutes", taoLockIntervalText(1_800, Locale.ENGLISH))
        assertEquals("1 hour, 30 minutes", taoLockIntervalText(5_400, Locale.ENGLISH))
        assertEquals("1 час", taoLockIntervalText(3_600, Locale.forLanguageTag("ru")))
    }
}
