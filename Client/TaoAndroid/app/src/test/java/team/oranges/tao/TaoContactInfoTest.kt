package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Contact Info's pure rules (docs/client-ui.md §4.15): the fingerprint, the shared items, the buttons and sections, the Other Apps switch. */
class TaoContactInfoTest {
    private val person = TaoContact("person-account", "Mom", "k", "s", "person")
    private val bot = TaoContact("bot-account", "Weather", "k", "s", "bot")

    @Test fun theFingerprintIsTheAppleClientsOne() {
        // SHA-256 of the 32 bytes 0…31, first 16 bytes, as `TaoKeyFingerprint.format` writes it.
        assertEquals("630D CD29 66C4 3366\n9112 5448 BBB2 5B4F", taoKeyFingerprint("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"))
        assertEquals("630D CD29 66C4 3366\n9112 5448 BBB2 5B4F", taoKeyFingerprint("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="))
        // The URL alphabet and the standard one name the same bytes.
        assertEquals("34E9 744D 5219 7166\nE01E 3695 45EE 028E", taoKeyFingerprint("-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_-_"))
        assertEquals("34E9 744D 5219 7166\nE01E 3695 45EE 028E", taoKeyFingerprint("+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/+/"))
        assertNull(taoKeyFingerprint("not a key!"))
        assertNull(taoKeyFingerprint("abcde"))
    }

    @Test fun sharedItemsAreSortedIntoSegmentsNewestFirst() {
        fun message(id: String, vararg attachments: TaoAttachment, root: String? = null) =
            TaoMessage(id, person.accountId, "", 1, null, false, "received", attachments = attachments.toList(), threadRootId = root)
        val photo = TaoAttachment("image", "a.jpg", "image/jpeg")
        val pdf = TaoAttachment("file", "Tickets.pdf", "application/pdf")
        val voice = TaoAttachment("audio", "voice.m4a", "audio/mp4")
        val video = TaoAttachment("video", "clip.mp4", "video/mp4")
        // A movie sent as a file stays a file, as the bubble draws it.
        val movieFile = TaoAttachment("file", "clip.mov", "video/quicktime")
        // An "image" that is no picture is a file, as the bubble draws it.
        val odd = TaoAttachment("image", "scan.tiff", "application/octet-stream")
        val messages = listOf(
            message("m1", photo), message("m2", pdf, photo), message("m3", voice), message("m4", video, odd, movieFile),
            message("text"), message("m5", photo, root = "m1")
        )
        val shared = taoSharedItems(messages)
        // Videos are media (docs/protocol.md "Video attachments").
        assertEquals(listOf("m5#0", "m4#0", "m2#1", "m1#0"), shared[TaoSharedItemsKind.MEDIA]?.map { it.key })
        assertEquals(listOf("m4#1", "m4#2", "m2#0"), shared[TaoSharedItemsKind.FILES]?.map { it.key })
        assertEquals(listOf("m3#0"), shared[TaoSharedItemsKind.VOICE]?.map { it.key })
        assertEquals(pdf, shared.getValue(TaoSharedItemsKind.FILES).last().attachment)
        assertEquals(emptyMap<TaoSharedItemsKind, List<TaoSharedItem>>(), taoSharedItems(listOf(message("only text"))))
    }

    @Test fun theSubtitleSaysWhatTheContactIsAndClaimsNothingElse() {
        assertEquals(TaoContactInfoKind.PERSON, taoContactInfoKind(person, online = false))
        assertEquals(TaoContactInfoKind.BOT, taoContactInfoKind(bot, online = false))
        assertEquals(TaoContactInfoKind.BOT_ONLINE, taoContactInfoKind(bot, online = true))
        assertEquals(TaoContactInfoKind.CONTACT, taoContactInfoKind(person.copy(kind = "service"), online = true))
    }

    @Test fun trustIsReadFromTheRosterAndTheAccountAndAbsentIsE2e() {
        fun account(trust: Any?) = JSONObject().put("account_id", "b".repeat(40)).put("display_name", "Admin")
            .put("encryption_public_key", "enc").put("signing_public_key", "sig").put("kind", "bot")
            .apply { if (trust != null) put("trust", trust) }
        // docs/protocol.md "Account trust": the broker's own bots are "server", everyone else "e2e".
        val server = TaoServerClient.remoteContact(account("server"), rosterName = true)
        assertEquals(TaoTrust.SERVER, server.trust)
        assertTrue(server.toContact().serverReads)
        assertEquals(TaoTrust.E2E, TaoServerClient.remoteContact(account("e2e")).trust)
        // An older broker sends nothing, or something this build does not know: no badge.
        for (old in listOf(null, JSONObject.NULL, "", "operator")) {
            assertFalse(old.toString(), TaoServerClient.remoteContact(account(old)).toContact().serverReads)
        }
    }

    @Test fun aStoredContactKeepsItsTrustAndAnOlderRowIsE2e() {
        // TaoLocalStore keeps `trust` as written; a row kept before version 15 has none.
        assertEquals(TaoTrust.SERVER, TaoTrust.of(bot.copy(trust = TaoTrust.SERVER).trust))
        assertEquals(TaoTrust.E2E, TaoTrust.of(bot.trust))
        assertEquals(TaoTrust.E2E, TaoTrust.of(null))
        assertEquals(TaoTrust.E2E, bot.trust)
        assertFalse(bot.serverReads)
    }

    @Test fun aSecretForAServerTrustedBotWaitsForAYes() {
        assertTrue(taoSecretNeedsServerConsent(bot.copy(trust = TaoTrust.SERVER)))
        assertFalse(taoSecretNeedsServerConsent(bot))
        assertFalse(taoSecretNeedsServerConsent(person))
        assertFalse(taoSecretNeedsServerConsent(null))
    }

    @Test fun theButtonsAreTalkThenPinThenUnreadOrRead() {
        assertEquals(listOf(TaoContactInfoAction.TALK, TaoContactInfoAction.PIN, TaoContactInfoAction.MARK_UNREAD), taoContactInfoActions(pinned = false, unread = 0))
        assertEquals(listOf(TaoContactInfoAction.TALK, TaoContactInfoAction.UNPIN, TaoContactInfoAction.MARK_READ), taoContactInfoActions(pinned = true, unread = 2))
    }

    @Test fun sectionsFollowTheSpecsOrderAndShowOnlyWhatApplies() {
        assertEquals(listOf(TaoContactInfoSection.ACCOUNT_ID, TaoContactInfoSection.SECURITY, TaoContactInfoSection.SHARED_ITEMS, TaoContactInfoSection.SHARE_CONTACT, TaoContactInfoSection.REMOVE),
            taoContactInfoSections(person, hasFingerprint = true, pins = 0))
        assertEquals(listOf(TaoContactInfoSection.ACCOUNT_ID, TaoContactInfoSection.SECURITY, TaoContactInfoSection.ABOUT_BOTS,
            TaoContactInfoSection.OTHER_APPS, TaoContactInfoSection.PINNED, TaoContactInfoSection.SHARED_ITEMS, TaoContactInfoSection.SHARE_CONTACT, TaoContactInfoSection.REMOVE),
            taoContactInfoSections(bot, hasFingerprint = true, pins = 3))
        // A key that does not decode shows no fingerprint nobody could compare.
        assertEquals(listOf(TaoContactInfoSection.ACCOUNT_ID, TaoContactInfoSection.PINNED, TaoContactInfoSection.SHARED_ITEMS, TaoContactInfoSection.SHARE_CONTACT, TaoContactInfoSection.REMOVE),
            taoContactInfoSections(person, hasFingerprint = false, pins = 1))
    }

    @Test fun delegationsReadTheSelfSyncGrantsOnly() {
        val json = JSONObject("""{"delegations":[
            {"delegate_account_id":"weather","scope":"self-sync","created_at":1790000000000},
            {"delegate_account_id":"legacy"},
            {"delegate_account_id":"nulled","scope":null},
            {"delegate_account_id":"other","scope":"something-else"},
            {"delegate_account_id":""}
        ]}""")
        assertEquals(setOf("weather", "legacy", "nulled"), taoSelfSyncDelegates(json))
        assertEquals(emptySet<String>(), taoSelfSyncDelegates(JSONObject("{}")))
    }

    @Test fun aSwitchOnItsWayKeepsThePositionItWasFlippedTo() {
        // The server does not know about "turning-on" yet and still lists "turning-off".
        val merged = taoMergedDelegates(granted = setOf("kept", "turning-off", "elsewhere"), shown = setOf("kept", "turning-on", "gone"),
            pending = setOf("turning-on", "turning-off"))
        assertEquals(setOf("kept", "elsewhere", "turning-on"), merged)
    }
}
