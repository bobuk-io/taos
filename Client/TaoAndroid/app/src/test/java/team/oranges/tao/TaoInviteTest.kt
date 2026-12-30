package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** docs/client.md "Registration by invitation" (docs/protocol.md "Invites"), as Android reads it. */
class TaoInviteTest {
    private val code = "7Gx2kQ9mPz4LwT1vRb8N"

    @Test fun theAppLinkNamesItsServer() {
        assertEquals(TaoInviteLink("https://chat.example.org", code),
            TaoInviteLink.parse("taos://invite?server=https%3A%2F%2Fchat.example.org&code=$code"))
        // Unencoded, with a trailing slash and capitals, as a hand-typed link would be.
        assertEquals("https://example.org", TaoInviteLink.parse("taos://invite?code=$code&server=https://Example.org/")?.serverUrl)
        // Without a server it is a code for the server already set.
        assertEquals(TaoInviteLink(null, code), TaoInviteLink.parse("taos://invite?code=$code"))
    }

    @Test fun theLandingPageLinkIsItsServer() {
        assertEquals(TaoInviteLink("https://chat.example.org", code), TaoInviteLink.parse("https://chat.example.org/invite/$code"))
        assertEquals(TaoInviteLink("https://host.example:8443", code), TaoInviteLink.parse("  https://host.example:8443/invite/$code\n"))
        // The emulator's way to the development stack may be plain http in a debug build; nothing else may.
        assertEquals("http://10.0.2.2:8080", TaoInviteLink.parse("http://10.0.2.2:8080/invite/$code")?.serverUrl)
    }

    /** docs/client.md "The server's address": a link to a server in the clear, or not at a host's root, says invite_https_only. */
    @Test fun aServerThatIsNoOriginIsRefusedAndSaidSo() {
        for (link in listOf("http://evil.example/invite/$code", "taos://invite?server=http%3A%2F%2Fevil.example&code=$code",
            "https://host.example/tao/invite/$code", "taos://invite?server=https%3A%2F%2Fhost.example%2Ftao&code=$code")) {
            val invite = TaoInviteLink.parse(link)
            assertEquals(link, TaoInviteLink(null, code, serverRefused = true), invite)
            assertEquals(link, TaoInviteInput.HttpsOnly, TaoInviteInput.of(link, null))
        }
    }

    /** docs/client-ui.md §4.22.1: Continue waits for a link; a bare code needs the server a link set here. */
    @Test fun theInvitationFieldWantsALink() {
        assertEquals(TaoInviteInput.Ready("https://chat.example.org", code), TaoInviteInput.of("https://chat.example.org/invite/$code", null))
        assertEquals(TaoInviteInput.NeedLink, TaoInviteInput.of(code, null))
        assertEquals(TaoInviteInput.Ready("https://chat.example.org", code), TaoInviteInput.of(code, "https://chat.example.org"))
        assertEquals(TaoInviteInput.None, TaoInviteInput.of("", null))
        assertEquals(TaoInviteInput.None, TaoInviteInput.of("hello there", null))
        // A link's own server wins over the one set before.
        assertEquals(TaoInviteInput.Ready("https://other.example", code), TaoInviteInput.of("https://other.example/invite/$code", "https://chat.example.org"))
    }

    @Test fun aBareCodeIsBase62() {
        assertEquals(TaoInviteLink(null, code), TaoInviteLink.parse(" $code "))
        assertNull(TaoInviteLink.parse(""))
        assertNull(TaoInviteLink.parse("not a code"))
        assertNull(TaoInviteLink.parse("short"))
        assertNull(TaoInviteLink.parse("abc-def_ghi-jkl"))
    }

    @Test fun otherLinksAreNoInvitations() {
        assertNull(TaoInviteLink.parseLink("taos://contact-bundle/AbCdEfGh12345678"))
        assertNull(TaoInviteLink.parseLink("https://chat.example.org/contact-bundle/AbCdEfGh12345678"))
        assertNull(TaoInviteLink.parseLink("taos://invite?server=https%3A%2F%2Fchat.example.org"))
        assertNull(TaoInviteLink.parseLink(code))
        // The QR reader knows an invitation, and never takes one for a contact.
        val link = "taos://invite?server=https%3A%2F%2Fchat.example.org&code=$code"
        assertEquals(TaoQrPayload.Invite(link), TaoQrPayload.parse(link))
        assertEquals(TaoQrPayload.Invite("https://chat.example.org/invite/$code"), TaoQrPayload.parse("https://chat.example.org/invite/$code"))
    }

    @Test fun serversCompareNormalized() {
        assertTrue(TaoInviteLink.sameServer("https://Chat.Example.org/", "https://chat.example.org"))
        assertFalse(TaoInviteLink.sameServer("https://chat.example.org", "https://other.example"))
        assertEquals("chat.example.org:8443", TaoInviteLink.displayHost("https://chat.example.org:8443"))
    }

    @Test fun sealedInviteTokenDecryptsServerAndCode() {
        // Cross-platform vector produced by Rust server (nonce 1..=12, server https://demo.taos.example, code 7Gx2kQ9mPz4LwT1vRb8N).
        val token = "taos1:AQIDBAUGBwgJCgsM2EDHALUTDNleBXeIQIjnbtkrYdfyTaN30BO4GJZI0PaBllITaWB5OnCrYYqEMrCaf9sF_NuhGbdsm_Ml8UhPBTdOlRk0LSZM44d9Ng"
        assertEquals(TaoInviteLink("https://demo.taos.example", code), TaoInviteLink.parse(token))
        assertEquals(TaoInviteLink("https://demo.taos.example", code), TaoInviteLink.parseLink(token))
        assertEquals(TaoInviteLink("https://demo.taos.example", code), TaoInviteLink.parse("taos://invite?token=$token"))
        assertEquals(TaoInviteInput.Ready("https://demo.taos.example", code), TaoInviteInput.of(token, null))
        assertEquals(TaoQrPayload.Invite(token), TaoQrPayload.parse(token))
        // A sealed token pointing to plain http:// is refused as HttpsOnly.
        val httpToken = "taos1:AQIDBAUGBwgJCgsM2EDXALUTU-pSRyb2VoDBfYFJc_uiVoF5jX-2FtcZyO6UuV5VckJ6eA-1MKucSPWNQsoT14G98CV0XdfVtLHvYOhq-qpL7g"
        assertEquals(TaoInviteLink(null, code, serverRefused = true), TaoInviteLink.parseLink(httpToken))
        assertEquals(TaoInviteInput.HttpsOnly, TaoInviteInput.of(httpToken, null))
        assertEquals(TaoInviteInput.HttpsOnly, TaoInviteInput.of("taos://invite?token=$httpToken", null))
        // Tampered ciphertext is rejected.
        assertNull(TaoInviteLink.parseLink(token.dropLast(1) + "A"))
    }

    @Test fun theCodeGoesBesideTheSignedRegistration() {
        val signed = """{"display_name":"Anna","signing_public_key":"s","encryption_public_key":"e","key_bundle_signature":"sig"}"""
        assertEquals(signed, taoRegistrationWithInvite(signed, null))
        assertEquals(signed, taoRegistrationWithInvite(signed, "  "))
        val sent = JSONObject(taoRegistrationWithInvite(signed, " $code "))
        assertEquals(code, sent.getString("invite_code"))
        assertEquals("sig", sent.getString("key_bundle_signature"))
        assertEquals("Anna", sent.getString("display_name"))
    }

    @Test fun refusalsAreTheTwoFixed403s() {
        assertEquals(TaoInviteRefusal.REQUIRED, TaoInviteRefusal.of(TaoServerException(403, "", "invite_required")))
        assertEquals(TaoInviteRefusal.INVALID, TaoInviteRefusal.of(TaoServerException(403, "", "invite_invalid")))
        assertNull(TaoInviteRefusal.of(TaoServerException(403, "", "forbidden")))
        assertNull(TaoInviteRefusal.of(TaoServerException(409, "", "invite_invalid")))
    }

    @Test fun aLookupIsValidOnlyWhenItSaysSo() {
        assertEquals(TaoInviteLookup(true, "chat.example.org"),
            TaoInviteLookup.from(JSONObject("""{"valid":true,"server_name":"chat.example.org","server":"https://chat.example.org","expires_at":1}""")))
        assertEquals(TaoInviteLookup(false, null), TaoInviteLookup.from(JSONObject("""{"valid":false,"server_name":null,"expires_at":null}""")))
        assertFalse(TaoInviteLookup.from(JSONObject("{}")).valid)
    }
}
