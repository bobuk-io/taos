package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** docs/client.md "Several accounts" and "Signing out": what is decided without a device. */
class TaoAccountsTest {
    private val anna = "ab".repeat(32)

    /** The first account's notifications keep the names of the builds before, so an update finds what it posted. */
    @Test fun aNotificationIsNamedByItsAccountAndChat() {
        assertEquals(anna, taoNotificationKey(TaoAccountScope.PRIMARY, anna))
        val second = taoNotificationKey("abcdefgh12345678", anna)
        assertFalse(second == anna)
        assertEquals("abcdefgh12345678", taoNotificationSlot(second))
        assertEquals(TaoAccountScope.PRIMARY, taoNotificationSlot(anna))
        assertFalse(taoNotificationKey("abcdefgh12345679", anna) == second)
    }

    @Test fun aContactLinkMayNameItsServer() {
        assertEquals("https://example.org", taoContactLinkServer("taos://contact-bundle/$anna?server=https%3A%2F%2Fexample.org"))
        assertNull(taoContactLinkServer("taos://contact-bundle/$anna"))
        assertNull(taoContactLinkServer("taos://contact-bundle/$anna?server="))
    }

    private fun contact(id: String) = TaoContact(id, "N", "", "", "person")

    @Test fun anAccountThatShowsNoChatsCountsNothing() {
        val state = TaoAppState(serverUrl = "https://a", accountId = "me", ready = true,
            chats = listOf(TaoChatSummary(contact("a"), null, 2, false), TaoChatSummary(contact("b"), null, 3, false)))
        assertEquals(5, taoAccountUnread(state))
        assertEquals(0, taoAccountUnread(state.copy(frozen = TaoFrozenNotice())))
        assertEquals(0, taoAccountUnread(state.copy(accountId = null)))
    }

    /** Only the server's own word for it: a wipe, a freeze and any other refusal are not a sign-out. */
    @Test fun onlyDeviceSignedOutSaysSo() {
        assertTrue(taoDeviceSignedOut(TaoServerException(403, "refused", code = "device_signed_out")))
        assertFalse(taoDeviceSignedOut(TaoServerException(403, "refused", code = "device_wiped")))
        assertFalse(taoDeviceSignedOut(TaoServerException(401, "refused", code = "device_signed_out")))
        assertFalse(taoDeviceSignedOut(java.io.IOException("device_signed_out")))
        assertFalse(taoDeviceSignedOut(null))
    }
}
