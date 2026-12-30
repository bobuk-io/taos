package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Contact cards (docs/protocol.md "Contact Cards", docs/client.md "Contact Cards"). */
class TaoContactCardTest {
    private val me = "me-account"
    private val wika = TaoContactCard("wika-account", "Wika", "bot", "c2lnbmluZy1rZXk", "ZW5jcnlwdGlvbi1rZXk")

    @Test fun aCardTravelsInAMessageWithItsComment() {
        val payload = TaoWire.messagePayload("She helps with groceries", "c1", contact = wika)
        val card = payload.getJSONObject("contact")
        assertEquals("wika-account", card.getString("account_id"))
        assertEquals("Wika", card.getString("display_name"))
        assertEquals("bot", card.getString("kind"))
        assertEquals("c2lnbmluZy1rZXk", card.getString("signing_public_key"))
        assertEquals("ZW5jcnlwdGlvbi1rZXk", card.getString("encryption_public_key"))
        val decoded = TaoWire.decode(payload.toString()) as TaoPayload.Message
        assertEquals(wika, decoded.contact)
        assertEquals("She helps with groceries", decoded.text)
        // A card whose sender does not know the kind says nothing about it.
        val unknown = TaoWire.messagePayload("", "c2", contact = wika.copy(kind = null))
        assertFalse(unknown.getJSONObject("contact").has("kind"))
        assertNull((TaoWire.decode(unknown.toString()) as TaoPayload.Message).contact?.kind)
    }

    @Test fun aCardWithoutItsAccountOrEitherKeyIsNoCard() {
        fun decode(card: JSONObject) = TaoWire.decode(JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "see")
            .put("client_message_id", "c").put("contact", card).toString()) as TaoPayload.Message
        val full = JSONObject().put("account_id", "a").put("signing_public_key", "s").put("encryption_public_key", "e")
        assertEquals(TaoContactCard("a", "", null, "s", "e"), decode(full).contact)
        for (key in listOf("account_id", "signing_public_key", "encryption_public_key")) {
            val broken = decode(JSONObject(full.toString()).apply { remove(key) })
            assertNull(broken.contact)
            assertEquals("see", broken.text)
        }
        // Only person and bot are kinds.
        assertNull(decode(JSONObject(full.toString()).put("kind", "alien")).contact?.kind)
    }

    @Test fun aCardIsShownAndNotifiedByItsName() {
        assertEquals("Contact: Wika", taoNotificationText(TaoMessage("n1", "peer", "", 1, 1, false, "received", contactCard = wika), TaoNotificationTextTest.words))
        assertEquals("A friend", taoNotificationText(TaoMessage("n2", "peer", "A friend", 1, 1, false, "received", contactCard = wika), TaoNotificationTextTest.words))
        val words = TaoPreviewWords(photo = "Photo", video = "Video", voice = "Voice", file = { it }, typing = "typing…", message = "Message",
            sayHello = "Hi", botStart = "Bot", contact = { "Contact: $it" })
        val message = TaoMessage("c1", "peer", "", 1, 1, false, "received", contactCard = wika)
        assertEquals("Contact: Wika", taoPreviewText(message, words))
        assertEquals("Contact: Wika · for groceries", taoPreviewText(message.copy(text = "for groceries"), words))
    }

    @Test fun aReceivedCardStaysWithItsMessage() {
        val engine = TaoChatEngine(me).apply { load(listOf(TaoContact("peer", "Peer", "k", "s", "person")), emptyList()) }
        engine.ingest(RemoteEnvelope("t1", "peer", "d", me, 1, "n", "c", "s", 1, null),
            TaoWire.decode(TaoWire.messagePayload("", "c1", contact = wika).toString()), live = true)
        assertEquals(wika, engine.messages("peer").single().contactCard)
        // A card alone is something to forward.
        assertTrue(taoCanForward(engine.messages("peer").single()))
    }

    @Test fun theButtonIsMessageAddOrNothing() {
        val contacts = listOf(TaoContact("wika-account", "Wika", "e", "s", "bot"), TaoContact(me, "Saved Messages", "e", "s", "system"), TaoWe.contact())
        assertEquals(TaoContactCardAction.MESSAGE, taoContactCardAction(wika, me, contacts))
        assertEquals(TaoContactCardAction.ADD, taoContactCardAction(wika.copy(accountId = "stranger"), me, contacts))
        assertEquals(TaoContactCardAction.SELF, taoContactCardAction(wika.copy(accountId = me), me, contacts))
        assertEquals(TaoContactInfoKind.BOT, taoContactCardKind(wika))
        assertEquals(TaoContactInfoKind.PERSON, taoContactCardKind(wika.copy(kind = "person")))
        assertEquals(TaoContactInfoKind.CONTACT, taoContactCardKind(wika.copy(kind = null)))
    }

    @Test fun aContactsCardCarriesWhatTheRosterKnows() {
        val card = TaoContactCard.of(TaoContact("anna", "Anna", "enc", "sig", "person"))
        assertEquals(TaoContactCard("anna", "Anna", "person", "sig", "enc"), card)
        assertNull(TaoContactCard.of(TaoContact("x", "X", "enc", "sig", "unknown")).kind)
    }

    @Test fun keysAreComparedAsKeysNotAsSpellings() {
        assertTrue(taoSameKey("ZW5jcnlwdGlvbi1rZXk", "ZW5jcnlwdGlvbi1rZXk="))
        assertTrue(taoSameKey("_-8", "/+8="))
        assertFalse(taoSameKey("ZW5jcnlwdGlvbi1rZXk", "c2lnbmluZy1rZXk"))
        assertFalse(taoSameKey("not base64 !", "not base64 ?"))
        assertTrue(taoSameKey("not base64 !", "not base64 !"))
    }
}
