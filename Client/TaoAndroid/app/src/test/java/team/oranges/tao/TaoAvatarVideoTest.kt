package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.file.Files

/** Video avatars (docs/protocol.md "Video avatars"): how account JSON names one, and the files this device keeps by digest. */
class TaoAvatarVideoTest {
    private val digest = "e".repeat(64)

    private fun account(avatarVideo: JSONObject?) = JSONObject().put("account_id", "a".repeat(40)).put("display_name", "Alice")
        .put("encryption_public_key", "enc").put("signing_public_key", "sig").put("kind", "person")
        .put("avatar", JSONObject().put("kind", "image").put("filename", "avatar.jpg").put("mime_type", "image/jpeg").put("data", "AAAA"))
        .apply { avatarVideo?.let { put("avatar_video", it) } }

    @Test fun anAccountNamesItsVideoAvatarNextToItsStill() {
        val json = JSONObject().put("mime_type", "video/mp4").put("sha256", digest).put("size_bytes", 812_345)
        val contact = TaoServerClient.remoteContact(account(json), rosterName = true)
        assertEquals(TaoAvatarVideo("video/mp4", digest, 812_345), contact.avatarVideo)
        assertEquals("AAAA", contact.avatar?.data)
        assertEquals(contact.avatarVideo, contact.toContact().avatarVideo)
        // None at all: the field is absent.
        assertNull(TaoServerClient.remoteContact(account(null)).avatarVideo)
    }

    @Test fun aVideoAvatarTheBrokerWouldNotKeepIsNone() {
        val good = JSONObject().put("mime_type", "video/mp4").put("sha256", digest).put("size_bytes", 1)
        for (bad in listOf(
            JSONObject(good.toString()).put("mime_type", "video/quicktime"),
            JSONObject(good.toString()).put("sha256", "not-a-digest"),
            JSONObject(good.toString()).put("size_bytes", 4 * 1024 * 1024 + 1),
            JSONObject(good.toString()).put("size_bytes", "12"),
            JSONObject(good.toString()).apply { remove("sha256") }
        )) {
            assertNull(bad.toString(), TaoServerClient.remoteContact(account(bad)).avatarVideo)
            // The account and its still are kept all the same.
            assertEquals("AAAA", TaoServerClient.remoteContact(account(bad)).avatar?.data)
        }
        assertEquals(TaoAvatarVideo("video/mp4", digest, 1), TaoAvatarVideo.fromJson(good))
    }

    @Test fun filesAreKeptByDigestAndGoWhenNobodyNamesThem() {
        val directory = Files.createTempDirectory("avatar-videos").toFile()
        try {
            val files = TaoAvatarVideoFiles(directory)
            val first = "first video".toByteArray()
            val second = "second video".toByteArray()
            val drafted = "picked in the editor".toByteArray()
            val one = TaoAvatarVideo.of(first)
            val two = TaoAvatarVideo.of(second)
            val draft = TaoAvatarVideo.of(drafted)
            assertEquals(TaoBlobCrypto.sha256(first), one.sha256)
            assertEquals("video/mp4", one.mimeType)
            files.store(one, first)
            files.store(two, second)
            files.store(draft, drafted, hold = true)
            assertTrue(files.has(one) && files.has(two))
            assertArrayEquals(first, files.read(one))
            assertEquals(setOf(one.sha256, two.sha256, draft.sha256), files.available.value)
            // Bytes that are not the video named are never kept under its name.
            assertThrows(IllegalArgumentException::class.java) { files.store(two, first) }
            files.retain(setOf(two.sha256))
            assertFalse(files.has(one))
            assertNull(files.read(one))
            assertTrue(files.has(two))
            // What the editor made waits for its Save.
            assertTrue(files.has(draft))
            // A file whose bytes were changed is no longer that video.
            files.file(two.sha256).writeText("tampered")
            assertNull(files.read(two))
            // Another process finds what is on disk.
            assertEquals(setOf(two.sha256, draft.sha256), TaoAvatarVideoFiles(directory).available.value)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test fun oneSmallAvatarPlaysAtATimeAndASecondTapStopsIt() {
        val taps = TaoAvatarTaps()
        val alice = Any()
        val bob = Any()
        assertNull(taps.playing.value)
        assertTrue(taps.tap(alice))
        assertTrue(taps.playing.value === alice)
        // Another avatar takes over: the one before stops.
        assertTrue(taps.tap(bob))
        assertTrue(taps.playing.value === bob)
        // A second tap on the one playing stops it.
        assertFalse(taps.tap(bob))
        assertNull(taps.playing.value)
        // Its end, or its row leaving the screen, stops only the one playing.
        taps.tap(alice)
        taps.stop(bob)
        assertTrue(taps.playing.value === alice)
        taps.stop(alice)
        assertNull(taps.playing.value)
        // The same contact in two lists is two avatars: the one tapped plays.
        val aliceInDirectory = Any()
        taps.tap(alice)
        taps.tap(aliceInDirectory)
        assertTrue(taps.playing.value === aliceInDirectory)
    }

    @Test fun aTapFetchesAVideoThisDeviceLacks() = kotlinx.coroutines.runBlocking {
        val asked = mutableListOf<Pair<String, String>>()
        val taps = TaoAvatarTaps { accountId, video -> asked += accountId to video.sha256; accountId == "alice" }
        val video = TaoAvatarVideo("video/mp4", digest, 10)
        assertTrue(taps.fetch("alice", video))
        assertFalse(taps.fetch("bob", video))
        assertEquals(listOf("alice" to digest, "bob" to digest), asked)
        assertFalse(TaoAvatarTaps().fetch("alice", video))
    }
}
