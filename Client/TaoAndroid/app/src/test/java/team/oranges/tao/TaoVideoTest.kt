package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Preparing a video before it goes (docs/protocol.md "Video attachments"): its size, its bitrate, what needs re-encoding, its bubble. */
class TaoVideoTest {
    private fun source(mime: String? = "video/avc", width: Int = 1280, height: Int = 720, durationMs: Long = 30_000,
                       sizeBytes: Long? = 10L * 1024 * 1024, hdr: Boolean = false) =
        TaoVideoSource(mime, "audio/mp4a-latm", width, height, durationMs, sizeBytes, hdr)

    @Test fun theLongerSideIsAtMost1280AndBothAreEven() {
        assertEquals(1280 to 720, taoScaledVideoSize(1920, 1080))
        assertEquals(720 to 1280, taoScaledVideoSize(2160, 3840))
        assertEquals(1280 to 960, taoScaledVideoSize(4032, 3024))
        // Never enlarged; an odd side loses a pixel.
        assertEquals(640 to 360, taoScaledVideoSize(640, 360))
        assertEquals(1278 to 718, taoScaledVideoSize(1279, 719))
        assertEquals(480 to 480, taoScaledVideoSize(1080, 1080, maxSide = 480))
    }

    @Test fun theDisplayedSizeIsTurnedByTheRotation() {
        assertEquals(1080 to 1920, taoDisplaySize(1920, 1080, 90))
        assertEquals(1080 to 1920, taoDisplaySize(1920, 1080, 270))
        assertEquals(1920 to 1080, taoDisplaySize(1920, 1080, 180))
        assertEquals(1920 to 1080, taoDisplaySize(1920, 1080, 0))
    }

    @Test fun anH264ThatFits1280IsCopiedAsItIsWhateverItsSize() {
        assertEquals(TaoVideoPlan(1280, 720, resize = false, videoBitrate = null), taoVideoPlan(source()))
        // No size limit (docs/protocol.md "Big files in parts"): a long one is copied too, and nothing is squeezed.
        assertEquals(null, taoVideoPlan(source(durationMs = 600_000, sizeBytes = 200L * 1024 * 1024)).videoBitrate)
        assertEquals(null, taoVideoPlan(source(sizeBytes = null)).videoBitrate)
        // Bigger, another format or HDR: re-encoded at what 1280 px needs, however long.
        assertEquals(TaoVideoPlan(720, 1280, resize = true, videoBitrate = TAO_VIDEO_MAX_BITRATE), taoVideoPlan(source(width = 1080, height = 1920)))
        assertEquals(TAO_VIDEO_MAX_BITRATE, taoVideoPlan(source(mime = "video/hevc")).videoBitrate)
        assertEquals(TAO_VIDEO_MAX_BITRATE, taoVideoPlan(source(hdr = true)).videoBitrate)
        assertEquals(TAO_VIDEO_MAX_BITRATE, taoVideoPlan(source(mime = "video/hevc", durationMs = 3 * 3_600_000)).videoBitrate)
        assertEquals(false, taoVideoPlan(source(mime = "video/hevc", width = 640, height = 480)).resize)
    }

    @Test fun aBubbleHasTheVideosShapeElseItsPostersElse16To9() {
        assertEquals(16f / 9f, taoVideoAspect(1280, 720), 0.001f)
        assertEquals(9f / 16f, taoVideoAspect(720, 1280), 0.001f)
        assertEquals(4f / 3f, taoVideoAspect(null, null, 320, 240), 0.001f)
        assertEquals(16f / 9f, taoVideoAspect(null, 720), 0.001f)
        // No sliver of a bubble.
        assertEquals(2.5f, taoVideoAspect(4000, 100), 0.001f)
        assertEquals(0.4f, taoVideoAspect(100, 4000), 0.001f)
    }

    @Test fun aPreparedVideoGoesAsAVideoAttachment() {
        val prepared = TaoPreparedVideo(java.io.File("unused.mp4"), "clip.mp4", TaoPoster("image/jpeg", "AAAA"), 12_480, 1280, 720)
        assertEquals(TaoAttachment("video", "clip.mp4", "video/mp4", poster = TaoPoster("image/jpeg", "AAAA"), durationMs = 12_480, width = 1280, height = 720),
            prepared.attachment())
    }

    @Test fun anUploadBodyIsTheJsonOfItsBase64urlCiphertext() {
        for (size in listOf(0, 1, 2, 3, 4, 5, 1000)) {
            val ciphertext = ByteArray(size) { (it * 37 + 250).toByte() }
            val body = JSONObject(taoFileUploadBody("peer-account", ciphertext).toString(Charsets.UTF_8))
            assertEquals("peer-account", body.getString("recipient_account_id"))
            assertEquals(TaoBlobCrypto.encode(ciphertext), body.getString("ciphertext"))
            assertArrayEquals(ciphertext, TaoBlobCrypto.decode(body.getString("ciphertext")))
        }
        assertNull(JSONObject(taoFileUploadBody("x", ByteArray(0)).toString(Charsets.UTF_8)).optJSONObject("ciphertext"))
    }
}
