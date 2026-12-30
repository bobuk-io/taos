package team.oranges.tao

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import team.oranges.tao.core.NoHandle
import team.oranges.tao.core.TaoIdentity
import java.net.HttpURLConnection
import java.net.URI

/**
 * What the Android client trusts of the wire (the December 2026 audit): account ids before they go into a
 * request path, a sender the broker no longer knows, and whose buttons may open a Mini App.
 */
class TaoWireTrustTest {
    private val account = "Abc0123456789abcdefghijklmnopqrstuvwxyzABCD"

    // MARK: Account ids

    @Test fun anAccountIdIsBase62OfAtMost200() {
        assertTrue(taoIsAccountId(account))
        assertTrue(taoIsAccountId("a"))
        assertTrue(taoIsAccountId("a".repeat(200)))
        assertFalse(taoIsAccountId("a".repeat(201)))
        assertFalse(taoIsAccountId(""))
        assertFalse(taoIsAccountId(null))
        for (bad in listOf("../blocks", "me/devices", "a b", "a%2Fb", "abc?x=1", "ab#c", "abc-def", "abc_def", "ąbc", "abc\n")) {
            assertFalse(bad, taoIsAccountId(bad))
        }
    }

    @Test fun anInvalidAccountIdMakesNoRequest() = runBlocking {
        val opened = mutableListOf<URI>()
        val client = TaoServerClient("https://broker.invalid", TaoIdentity(NoHandle), "device", openConnection = { uri ->
            opened += uri
            throw AssertionError("no request for an invalid id: $uri")
        })
        for (bad in listOf("../../v1/blocks", "x".repeat(300), "a/b", "")) {
            try {
                client.account(bad)
                fail("account($bad) went through")
            } catch (_: TaoInvalidAccountId) {
            }
            try {
                client.profile(bad)
                fail("profile($bad) went through")
            } catch (_: TaoInvalidAccountId) {
            }
            assertNull(client.publicAvatar(bad))
        }
        assertEquals(emptyList<URI>(), opened)
    }

    // MARK: S-29

    @Test fun aSenderTheBrokerDoesNotKnowIsGoneAndAnythingElseIsRetried() {
        // Its envelopes are acknowledged and dropped (with an activity line), not looked up again every poll.
        assertTrue(taoSenderIsGone(TaoServerException(404, "", "account not found")))
        assertTrue(taoSenderIsGone(TaoInvalidAccountId("../x")))
        // Offline, a broker error, a 404 that is not about the account, this account's own 410: retried.
        assertFalse(taoSenderIsGone(TaoServerException(503, "", null)))
        assertFalse(taoSenderIsGone(TaoServerException(500, "", "internal")))
        assertFalse(taoSenderIsGone(TaoServerException(404, "", "device not found")))
        assertFalse(taoSenderIsGone(TaoServerException(410, "", "account deleted")))
        assertFalse(taoSenderIsGone(java.io.IOException("offline")))
    }

    // MARK: S-22

    @Test fun aPersonsMiniAppButtonIsNotOffered() {
        val parsed = TaoParsedMessage.parse("Open my app\n:::[Pay|Paying=>tao-mini-app:abcdefgh12345678]\n:::[Yes|yes=>yes]")
        assertEquals(2, parsed.buttons.size)
        // From a person: only the ordinary button stays.
        assertEquals(listOf("Yes"), taoOfferedButtons(parsed.buttons, authorIsBot = false).map { it.title })
        assertEquals(listOf("Pay", "Yes"), taoOfferedButtons(parsed.buttons, authorIsBot = true).map { it.title })
        val person = TaoContact("PersonAccount", "Mallory", "k", "s", "person")
        val bot = TaoContact("BotAccount", "Shop", "k", "s", "bot")
        val incoming = TaoMessage("m1", person.accountId, "x", 1, 1, false, "received")
        assertFalse(taoAuthorIsBot(incoming, person, null))
        assertTrue(taoAuthorIsBot(incoming.copy(contactId = bot.accountId), bot, null))
        assertFalse(taoAuthorIsBot(incoming.copy(outgoing = true), bot, null))
        // In a group, only the group's bot.
        val group = TaoContact("grp_0123456789abcdefghijkl", "Team", "", "", TaoGroups.KIND)
        val fromMember = incoming.copy(contactId = group.accountId, authorId = "PersonAccount")
        assertFalse(taoAuthorIsBot(fromMember, group, "BotAccount"))
        assertTrue(taoAuthorIsBot(fromMember.copy(authorId = "BotAccount"), group, "BotAccount"))
        assertFalse(taoAuthorIsBot(fromMember, group, null))
    }

    @Test fun theMiniAppHeaderIsTheAppsOwn() {
        assertEquals("Shop · Shop Bot · not end-to-end encrypted", taoMiniAppHeader("Shop", "Shop Bot", "not end-to-end encrypted"))
        assertEquals("Shop Bot · not end-to-end encrypted", taoMiniAppSubtitle("Shop Bot", "not end-to-end encrypted"))
        assertEquals("not end-to-end encrypted", taoMiniAppSubtitle(null, "not end-to-end encrypted"))
        assertEquals("Shop · not end-to-end encrypted", taoMiniAppHeader("Shop", " ", "not end-to-end encrypted"))
    }
}
