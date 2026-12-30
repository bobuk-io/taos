package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "Registration by invitation", "The inviter is already a contact" (docs/protocol.md "The
 * invitation's creator", schema 47): an account made here by an invitation keeps its onboarding although
 * its first roster holds the inviter; `account.joined` pulls the roster at once on the inviter's side; and
 * a stand-in name written as an override by an older Apple client gives way to the contact's own name.
 */
class TaoInviteeContactTest {
    private val id = "3fA9xQabcdefghijklmnopqrstuvwxyz0123457LmP2z"

    @Test fun aNewAccountsInviterDoesNotEndOnboarding() {
        // Made here by an invitation: the roster holds the inviter, Add Your People is still ahead.
        assertFalse(taoRosterFinishesOnboarding(arrivedByTransfer = false, contacts = 1, stage = TaoOnboardingStage.PEOPLE))
        assertFalse(taoRosterFinishesOnboarding(arrivedByTransfer = false, contacts = 1, stage = TaoOnboardingStage.PROFILE))
        // Arrived by a transfer with its people: nothing is left to do.
        assertTrue(taoRosterFinishesOnboarding(arrivedByTransfer = true, contacts = 1, stage = TaoOnboardingStage.PEOPLE))
        // A transfer that brought nobody, or an onboarding already over, changes nothing.
        assertFalse(taoRosterFinishesOnboarding(arrivedByTransfer = true, contacts = 0, stage = TaoOnboardingStage.PEOPLE))
        assertFalse(taoRosterFinishesOnboarding(arrivedByTransfer = true, contacts = 3, stage = null))
    }

    @Test fun theInviterCountsAsAContactButSavedMessagesDoesNot() {
        val own = "own-account"
        val inviter = TaoContact("inviter", "Admin", "e", "s", "person")
        val self = TaoContact(own, "Saved Messages", "e", "s", "person")
        assertEquals(1, taoContactCount(listOf(self, inviter), own))
        assertEquals(0, taoContactCount(listOf(self), own))
    }

    @Test fun onlyAccountJoinedAsksForARosterPull() {
        fun line(code: String, params: Map<String, String> = emptyMap()) = TaoSystemMessage(7, code, TaoSystemMessages.INFO, params, "", 1L)
        assertTrue(TaoSystemMessages.asksForRosterPull(listOf(line("device.added"), line("account.joined", mapOf("contact_added" to "true")))))
        // Without the flag (another admin's invitation) a pull costs nothing and finds nothing new.
        assertTrue(TaoSystemMessages.asksForRosterPull(listOf(line("account.joined"))))
        assertFalse(TaoSystemMessages.asksForRosterPull(listOf(line("device.added"), line("announcement"))))
        assertFalse(TaoSystemMessages.asksForRosterPull(emptyList()))
    }

    @Test fun standInsAreRecognised() {
        assertTrue(taoIsPlaceholderName("Contact 3fA9xQ...7LmP2z", id))
        assertTrue(taoIsPlaceholderName(" Bot 3fA9xQ...7LmP2z ", id))
        assertTrue(taoIsPlaceholderName("Contact 3fA9xQab", id))
        assertTrue(taoIsPlaceholderName("", id))
        assertTrue(taoIsPlaceholderName(null, id))
        assertFalse(taoIsPlaceholderName("Grandpa", id))
        assertFalse(taoIsPlaceholderName("Contact 3fA9xQ...7LmP2z", "another-account-id-0000000000"))
    }

    @Test fun aRealNameWinsOverAStandInOverride() {
        fun row(extra: Map<String, String>) = JSONObject().apply {
            put("account_id", id).put("encryption_public_key", "e").put("signing_public_key", "s").put("kind", "person")
            extra.forEach { (key, value) -> put(key, value) }
        }
        val stand = "Contact 3fA9xQ...7LmP2z"
        val stale = TaoServerClient.remoteContact(row(mapOf("display_name" to stand, "roster_display_name" to stand,
            "profile_display_name" to "Robert")), rosterName = true)
        assertEquals("Robert", stale.displayName)
        val typed = TaoServerClient.remoteContact(row(mapOf("display_name" to "Grandpa", "roster_display_name" to "Grandpa",
            "profile_display_name" to "Robert")), rosterName = true)
        assertEquals("Grandpa", typed.displayName)
        // A nameless newcomer shows this client's own stand-in.
        assertEquals("Contact 3fA9xQab", TaoServerClient.remoteContact(row(emptyMap()), rosterName = true).displayName)
        // An older broker sends only display_name.
        assertEquals("Anna", TaoServerClient.remoteContact(row(mapOf("display_name" to "Anna")), rosterName = true).displayName)
        assertEquals("Robert", taoRosterName(id, stand, stand, "Robert"))
        assertEquals(null, taoRosterName(id, stand, stand, null))
    }
}
