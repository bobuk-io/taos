package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** docs/client.md "Notifications", "Hide message text": who wrote, not what. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoNotificationPrivacyTest {
    private val words = TaoNotificationTextTest.words
    private val message = TaoMessage("c1", "peer", "Meet me at the station at 9", 1, 1, false, "received")

    @Test fun theLineSaysWhoWroteButNotWhatWhenHidden() {
        assertEquals("Meet me at the station at 9", taoNotificationLine(message, words, hideText = false, author = null))
        assertEquals("Anna: Meet me at the station at 9", taoNotificationLine(message, words, hideText = false, author = "Anna"))
        assertEquals("New message", taoNotificationLine(message, words, hideText = true, author = null))
        assertEquals("Anna: New message", taoNotificationLine(message, words, hideText = true, author = "Anna"))
    }

    @Test fun offByDefaultAndKeptOnThisDevice() {
        val context: Context = ApplicationProvider.getApplicationContext()
        TaoNotificationPrivacy.preferences(context).edit().clear().commit()
        assertFalse(TaoNotificationPrivacy.hidesText(context))
        TaoNotificationPrivacy.set(context, true)
        assertTrue(TaoNotificationPrivacy.hidesText(context))
        TaoNotificationPrivacy.set(context, false)
        assertFalse(TaoNotificationPrivacy.hidesText(context))
    }
}
