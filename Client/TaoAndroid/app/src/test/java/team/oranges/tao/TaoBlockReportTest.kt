package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** docs/client.md "Blocking and reporting" on Android: the refusal, the sheet's messages, the report's body, where the controls show. */
class TaoBlockReportTest {
    private val peer = "PeerAccount0123456789abcdefghijklmnopqrstuvw"
    private val me = "MyAccount0123456789abcdefghijklmnopqrstuvwxy"

    @Test fun a403BlockedIsFinal() {
        val blocked = TaoServerException(403, "", "blocked")
        assertTrue(blocked.isBlocked)
        // Never retried: a refusal sending again cannot change, and not the subscription one the outbox waits out.
        assertTrue(blocked.isPermanent)
        assertFalse(blocked.isSubscriptionRequired)
        assertFalse(TaoServerException(403, "", "device_wiped").isBlocked)
        assertFalse(TaoServerException(404, "", "blocked").isBlocked)
        val refused = TaoMessage("c1", peer, "Hi", 1, null, true, TAO_STATUS_BLOCKED)
        assertTrue(refused.undelivered)
        assertTrue(refused.copy(status = "failed").undelivered)
        assertFalse(refused.copy(status = "sent").undelivered)
        // A blocked message offers no Retry.
        assertFalse(taoMessageMenuItems(refused, canThread = false, inThread = false, aiGateway = false) { false }.retry)
    }

    @Test fun theSheetOffersTheLast20TheyWroteNewestFirst() {
        val messages = (1..25).map { TaoMessage("m$it", peer, "text $it", it.toLong(), it.toLong(), false, "received") } +
            TaoMessage("mine", peer, "my answer", 30, 30, true, "sent")
        val offered = taoReportCandidates(messages, peer, we = false)
        assertEquals(20, offered.size)
        assertEquals("m25", offered.first().messageId)
        assertEquals("m6", offered.last().messageId)
        assertTrue(offered.none { it.outgoing })
        // In We, only what the reported member wrote.
        val we = listOf(TaoMessage("w1", TaoWe.CHAT_ID, "a", 1, 1, false, "received", authorId = peer),
            TaoMessage("w2", TaoWe.CHAT_ID, "b", 2, 2, false, "received", authorId = "someone-else"))
        assertEquals(listOf("w1"), taoReportCandidates(we, peer, we = true).map { it.messageId })
    }

    @Test fun onlySomeoneElsesMessageIsReported() {
        val direct = TaoMessage("m1", peer, "spam", 1, 1, false, "received")
        assertEquals(peer, taoReportedAccount(direct, me))
        assertNull(taoReportedAccount(direct.copy(outgoing = true), me))
        assertNull(taoReportedAccount(direct.copy(contactId = me), me))
        assertEquals(peer, taoReportedAccount(TaoMessage("w1", TaoWe.CHAT_ID, "x", 1, 1, false, "received", authorId = peer), me))
    }

    /** docs/protocol.md "Reports": the body, with the key when there is one and never an attachment's bytes. */
    @Test fun aReportCarriesWhatIsShownAndTheKeyWhenItHasOne() {
        val photo = TaoAttachment("image", "card.jpg", "image/jpeg", data = "bm90IHJlYWxseSBhIGpwZWc")
        val body = taoReportBody(peer, TaoReportReason.SPAM, "  buy watches  ", listOf(
            TaoReportedMessage("33333333-3333-4333-8333-333333333333", "The card is …", listOf(photo), "jjuN2VcPwR0gImmvMivCbJodkeKR9nCm3R_mOE9miJo"),
            TaoReportedMessage("gone", "x".repeat(5000), emptyList())
        ), reportId = "8a6e0f2a-0b1c-4d5e-8f90-123456789abc")
        assertEquals("8a6e0f2a-0b1c-4d5e-8f90-123456789abc", body.getString("report_id"))
        assertEquals(peer, body.getString("reported_account_id"))
        assertEquals("spam", body.getString("reason"))
        assertEquals("buy watches", body.getString("comment"))
        assertFalse(body.has("mini_app_instance_id"))
        val first = body.getJSONArray("messages").getJSONObject(0)
        assertEquals("jjuN2VcPwR0gImmvMivCbJodkeKR9nCm3R_mOE9miJo", first.getString("message_key"))
        val attachment = first.getJSONArray("attachments").getJSONObject(0)
        assertEquals(setOf("kind", "filename", "mime_type"), attachment.keys().asSequence().toSet())
        val second = body.getJSONArray("messages").getJSONObject(1)
        assertFalse(second.has("message_key"))
        assertEquals(TAO_REPORT_TEXT, second.getString("text").length)
        // A Mini App is reported by its bot and instance, with no messages and no comment when none was written.
        val app = taoReportBody(peer, TaoReportReason.OTHER, " ", miniAppInstanceId = "inst_12345678")
        assertEquals("inst_12345678", app.getString("mini_app_instance_id"))
        assertEquals(0, app.getJSONArray("messages").length())
        assertFalse(app.has("comment"))
        assertTrue(taoReportBody(peer, TaoReportReason.ABUSE, "").getString("report_id").matches(Regex("[0-9a-f-]{36}")))
    }

    @Test fun contactInfoOffersBlockAndReportOnlyWhereTheyApply() {
        val person = TaoContact(peer, "Spammer", "e", "s", "person")
        val sections = taoContactInfoSections(person, hasFingerprint = false, pins = 0, blocks = true, reports = false)
        assertEquals(TaoContactInfoSection.REMOVE, sections.last())
        assertEquals(TaoContactInfoSection.BLOCK_REPORT, sections[sections.size - 2])
        assertFalse(TaoContactInfoSection.BLOCK_REPORT in taoContactInfoSections(person, false, 0))
        assertFalse(TaoContactInfoSection.BLOCK_REPORT in taoContactInfoSections(TaoWe.contact(), false, 0, blocks = true, reports = true))
        assertFalse(TaoContactInfoSection.BLOCK_REPORT in
            taoContactInfoSections(TaoContact(me, "Saved Messages", "e", "s", "system"), false, 0, blocks = true, reports = true))
    }
}
