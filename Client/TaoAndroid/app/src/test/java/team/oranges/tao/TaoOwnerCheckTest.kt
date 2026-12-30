package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * docs/client.md "Confirming the device owner": the transfer code, Erase…,
 * Reissue Keys…, Delete Account and Replace ask the device owner first, and a no stops each before
 * it touches anything — with no account here they would otherwise fail at once.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoOwnerCheckTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    @Test fun eachDangerousActionAsksFirstAndANoStopsIt() = runBlocking {
        val repository = TaoRepository(TaoAccountScope.primary(context))
        val asked = mutableListOf<TaoOwnerAction>()
        repository.ownerCheck = TaoOwnerCheck { asked += it; false }

        assertNull(repository.transferQr())
        repository.eraseDevice("other-device")
        repository.reissueKeys()
        repository.deleteAccount()
        repository.confirmAccountReplacement("taos://transfer/whatever")

        assertEquals(listOf(TaoOwnerAction.TRANSFER_QR, TaoOwnerAction.ERASE_DEVICE, TaoOwnerAction.REISSUE_KEYS,
            TaoOwnerAction.DELETE_ACCOUNT, TaoOwnerAction.SIGN_OUT), asked)
        assertFalse(repository.state.value.deletingAccount)
        assertNull(repository.state.value.pendingAccountReplacement)
    }

    @Test fun withoutAnActivityNothingSaysYes() = runBlocking {
        val repository = TaoRepository(TaoAccountScope.primary(context))
        assertFalse(repository.ownerCheck.confirm(TaoOwnerAction.TRANSFER_QR))
        // A yes goes on to the action itself: with no account here, Erase… then fails where it always did.
        repository.ownerCheck = TaoOwnerCheck { true }
        assertTrue(runCatching { repository.eraseDevice("other-device") }.isFailure)
    }

    @Test fun guardedRunsTheBlockOnlyAfterAYes() = runBlocking {
        val order = mutableListOf<String>()
        val yes = TaoOwnerCheck { order += "asked"; true }
        assertEquals(7, yes.guarded(TaoOwnerAction.DELETE_ACCOUNT) { order += "ran"; 7 })
        assertEquals(listOf("asked", "ran"), order)
        assertNull(TaoOwnerCheck.DENY.guarded(TaoOwnerAction.DELETE_ACCOUNT) { order += "ran again"; 8 })
        assertEquals(listOf("asked", "ran"), order)
    }

    @Test fun aDeviceWithoutAScreenLockAsksAndSaysWhatTheButtonDoes() = runBlocking {
        assertTrue(TaoOwnerAction.TRANSFER_QR.shows)
        assertFalse(TaoOwnerAction.ERASE_DEVICE.shows)
        val answer = async { TaoOwnerQuestions.ask(TaoOwnerAction.TRANSFER_QR) }
        while (TaoOwnerQuestions.current.value == null) yield()
        val question = TaoOwnerQuestions.current.value!!
        assertEquals(TaoOwnerAction.TRANSFER_QR, question.action)
        TaoOwnerQuestions.answer(question, true)
        assertTrue(answer.await())
        assertNull(TaoOwnerQuestions.current.value)

        val cancelled = async { TaoOwnerQuestions.ask(TaoOwnerAction.DELETE_ACCOUNT) }
        while (TaoOwnerQuestions.current.value == null) yield()
        TaoOwnerQuestions.answer(TaoOwnerQuestions.current.value!!, false)
        assertFalse(cancelled.await())
    }
}
