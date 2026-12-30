package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import team.oranges.tao.core.CoreException

/** Settings, profile and account rules (docs/client-ui.md §4.1, §4.16.1–§4.21): pure, as the Apple clients have them. */
class TaoSettingsTest {
    @Test fun aProfilePhotoIsOneOfTheBrokersTypesAndAtMostFourMegabytes() {
        val max = TaoProfileAvatar.MAX_BYTES.toLong()
        assertNull(TaoProfileAvatar.problem(1, "image/png"))
        assertNull(TaoProfileAvatar.problem(max, "image/JPEG"))
        listOf("image/gif", "image/webp", "image/heic", "image/heif").forEach { assertNull(TaoProfileAvatar.problem(10, it)) }
        assertEquals(TaoAvatarProblem.TOO_LARGE, TaoProfileAvatar.problem(max + 1, "image/jpeg"))
        assertEquals(TaoAvatarProblem.UNSUPPORTED, TaoProfileAvatar.problem(10, "image/bmp"))
        assertEquals(TaoAvatarProblem.UNSUPPORTED, TaoProfileAvatar.problem(10, null))
        assertEquals(TaoAvatarProblem.UNSUPPORTED, TaoProfileAvatar.problem(0, "image/png"))
        // A type the broker never stores is refused whatever its size.
        assertEquals(TaoAvatarProblem.UNSUPPORTED, TaoProfileAvatar.problem(max + 1, "application/pdf"))
    }

    @Test fun aPhotoIsKeptAtDisplayScaleAndNeverEnlarged() {
        assertEquals(512 to 384, TaoProfileAvatar.scaledSize(4000, 3000))
        assertEquals(384 to 512, TaoProfileAvatar.scaledSize(3000, 4000))
        assertEquals(512 to 512, TaoProfileAvatar.scaledSize(1024, 1024))
        assertEquals(300 to 200, TaoProfileAvatar.scaledSize(300, 200))
        assertEquals(512 to 512, TaoProfileAvatar.scaledSize(512, 512))
        assertEquals(512 to 1, TaoProfileAvatar.scaledSize(10_000, 10))
    }

    @Test fun theProfilePutCarriesThePhotoOnlyWhenItChanged() {
        val keep = taoProfileBody("Anna", TaoAvatarChange.Keep)
        assertEquals("Anna", keep.getString("display_name"))
        assertFalse(keep.has("avatar"))
        val remove = taoProfileBody("Anna", TaoAvatarChange.Remove)
        assertTrue(remove.has("avatar") && remove.isNull("avatar"))
        val avatar = TaoAttachment("image", "avatar.jpg", "image/jpeg", "AAAA")
        val set = taoProfileBody("Anna", TaoAvatarChange.Set(avatar)).getJSONObject("avatar")
        assertEquals("image", set.getString("kind"))
        assertEquals("avatar.jpg", set.getString("filename"))
        assertEquals("image/jpeg", set.getString("mime_type"))
        assertEquals("AAAA", set.getString("data"))
        assertEquals(setOf("kind", "filename", "mime_type", "data"), set.keys().asSequence().toSet())
    }

    @Test fun theIamCarriesTheProfilePhotoAsAnImageAttachment() {
        val avatar = TaoAttachment("image", "avatar.jpg", "image/jpeg", "AAAA")
        val iam = TaoWire.decode(TaoWire.iam("Anna", avatar).toString()) as TaoPayload.Iam
        assertEquals("Anna", iam.displayName)
        assertEquals(avatar, iam.avatar)
    }

    @Test fun serverInfoReadsWhatTheBrokerSays() {
        val info = taoServerInfo(JSONObject("""
            {"name": "TaoS", "version": "0.9.1", "protocol_version": "v1", "server_time": 1800000000,
             "stats": {"account_count": 12, "device_count": 30, "online_device_count": 4, "message_count": 1234567, "note": "x"},
             "capabilities": ["saved-messages"]}
        """.trimIndent()))
        assertEquals("TaoS", info.name)
        assertEquals("0.9.1", info.version)
        assertEquals("v1", info.protocolVersion)
        // Either clock unit (docs/protocol.md schema 15): seconds read as milliseconds.
        assertEquals(1_800_000_000_000L, info.serverTime)
        assertEquals(mapOf("account_count" to 12L, "device_count" to 30L, "online_device_count" to 4L, "message_count" to 1_234_567L), info.stats)
        assertEquals(1_800_000_000_123L, taoServerInfo(JSONObject().put("server_time", 1_800_000_000_123L)).serverTime)
        assertEquals(emptyMap<String, Long>(), taoServerInfo(JSONObject()).stats)
    }

    @Test fun theActivityLogKeepsTheLastHundredNewestFirstRepeatsToo() {
        val log = TaoActivityLog()
        log.append("Inbox failed: offline", at = 1)
        log.append("Inbox failed: offline", at = 2)
        log.append("  ", at = 3)
        log.append("Ready.", at = 4)
        assertEquals(listOf("Ready.", "Inbox failed: offline", "Inbox failed: offline"), log.entries.value.map { it.text })
        repeat(150) { log.append("line $it", at = 10L + it) }
        assertEquals(TaoActivityLog.CAPACITY, log.entries.value.size)
        assertEquals("line 149", log.entries.value.first().text)
        assertEquals("line 50", log.entries.value.last().text)
    }

    @Test fun copyAllIsOneTimedLineEachNewestFirst() {
        val entries = listOf(TaoActivityEntry(2_000, "Account ID copied."), TaoActivityEntry(1_000, "Starting…"))
        assertEquals("t2000  Account ID copied.\nt1000  Starting…", taoActivityText(entries) { "t$it" })
        assertEquals("", taoActivityText(emptyList()) { "t$it" })
    }

    @Test fun theConnectionWordsComeFromOnlineAndTheSyncPhase() {
        assertEquals(TaoConnectionState.OFFLINE, TaoConnectionState.resolve(online = false, phase = TaoSyncPhase.READY))
        assertEquals(TaoConnectionState.UPDATING, TaoConnectionState.resolve(online = true, phase = TaoSyncPhase.HISTORY))
        assertEquals(TaoConnectionState.UPDATING, TaoConnectionState.resolve(online = true, phase = TaoSyncPhase.STARTING))
        assertEquals(TaoConnectionState.CONNECTED, TaoConnectionState.resolve(online = true, phase = TaoSyncPhase.READY))
    }

    @Test fun thePushRowSaysWhyThereIsNoWakeUp() {
        assertEquals(TaoPushStatus.OFF_IN_BUILD, taoPushStatus(configured = false, advertised = true, registered = true))
        assertEquals(TaoPushStatus.NOT_OFFERED, taoPushStatus(configured = true, advertised = false, registered = true))
        assertEquals(TaoPushStatus.NOT_REGISTERED, taoPushStatus(configured = true, advertised = true, registered = false))
        assertEquals(TaoPushStatus.READY, taoPushStatus(configured = true, advertised = true, registered = true))
    }

    /**
     * docs/protocol.md "Account Transfer QR" ("Confirmation"): another account, other keys for
     * this one, another server, or a link on a phone with no account all ask; the scanner on an empty
     * phone and the same keys on the same server import at once, as on the Apple clients.
     */
    @Test fun aTransferAsksUnlessItChangesNothingOrWasScannedOnAnEmptyPhone() {
        val server = "https://chat.example.org"
        val incoming = TaoTransferIncoming("a", "key-a", server)
        assertNull(taoTransferConfirmation(null, incoming, viaLink = false))
        assertEquals(TaoTransferConfirmation.OPENED_LINK, taoTransferConfirmation(null, incoming, viaLink = true))
        assertNull(taoTransferConfirmation(TaoTransferHere("a", "key-a", server), incoming, viaLink = true))
        assertNull(taoTransferConfirmation(TaoTransferHere("a", "key-a", "HTTPS://Chat.Example.org:443/"), incoming, viaLink = false))
        assertEquals(TaoTransferConfirmation.ANOTHER_ACCOUNT, taoTransferConfirmation(TaoTransferHere("b", "key-b", server), incoming, viaLink = false))
        // The same id with someone else's signing key is never silent.
        assertEquals(TaoTransferConfirmation.OTHER_KEYS, taoTransferConfirmation(TaoTransferHere("a", "key-old", server), incoming, viaLink = false))
        assertEquals(TaoTransferConfirmation.OTHER_SERVER,
            taoTransferConfirmation(TaoTransferHere("a", "key-a", "https://other.example.org"), incoming, viaLink = false))
        val question = TaoTransferQuestion("link", TaoTransferConfirmation.OTHER_KEYS, "Anna", "a", server, server)
        assertTrue(question.isReplacement)
        assertFalse(question.copy(confirmation = TaoTransferConfirmation.OPENED_LINK).isReplacement)
    }

    @Test fun aShownTransferQrIsHiddenOnceItsTenMinutesAreUp() {
        val made = 1_800_000_000_000L
        val qr = TaoTransferQr("taos://transfer-account?payload=x", made)
        assertEquals(10 * 60 * 1000L, qr.remainingMillis(made))
        assertFalse(qr.expired(made))
        assertFalse(qr.expired(made + 10 * 60 * 1000L - 1))
        assertEquals(1L, qr.remainingMillis(made + 10 * 60 * 1000L - 1))
        assertTrue(qr.expired(made + 10 * 60 * 1000L))
        assertTrue(qr.expired(made + 60 * 60 * 1000L))
        // A clock set back a little leaves it shown, never for longer than ten minutes; set back further, it goes.
        assertEquals(10 * 60 * 1000L, qr.remainingMillis(made - 60_000))
        assertFalse(qr.expired(made - 120_000))
        assertTrue(qr.expired(made - 120_001))
    }

    @Test fun anExpiredTransferIsToldApartFromOtherFailures() {
        // tao-core's IdentityError::TransferExpired, through UniFFI.
        assertTrue(taoTransferExpired(CoreException.Operation("this transfer QR has expired: show a new one on the other device")))
        assertFalse(taoTransferExpired(CoreException.Operation("invalid transfer payload")))
        assertFalse(taoTransferExpired(IllegalStateException("this transfer QR has expired")))
    }

    @Test fun messageTextSizesAreTheApplePickersOverItsDefault() {
        assertNull(TaoMessageTextSize.scale(0))
        assertEquals(1f, TaoMessageTextSize.scale(4))
        assertEquals(14f / 17, TaoMessageTextSize.scale(1))
        assertEquals(40f / 17, TaoMessageTextSize.scale(10))
        assertNull(TaoMessageTextSize.scale(11))
        assertEquals(TaoMessageTextSize.SCALES.size + 1, TaoMessageTextSize.LABELS.size)
        assertEquals(R.string.text_size_default, TaoMessageTextSize.LABELS[4])
        assertEquals(TaoMessageTextSize.SCALES.sorted(), TaoMessageTextSize.SCALES)
    }
}
