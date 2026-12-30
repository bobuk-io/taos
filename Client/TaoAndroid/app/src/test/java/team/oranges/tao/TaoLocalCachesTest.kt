package team.oranges.tao

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** docs/client.md "Decrypted temporary files": the caches of decrypted bytes empty at every start, the open files as soon as the hand-off allows. */
class TaoLocalCachesTest {
    @get:Rule val folder = TemporaryFolder()

    private fun file(path: String, modified: Long) = File(folder.root, path).apply {
        parentFile?.mkdirs(); writeText("plain"); setLastModified(modified)
    }

    @Test fun aStartEmptiesWhatEarlierProcessesLeft() {
        val start = 1_800_000_000_000L
        val old = listOf("attachment-open/a/photo.jpg", "camera/photo-1.jpg", "video-send/video-1.mp4", "voice/note.m4a").map { file(it, start - 5_000) }
        File(folder.root, "attachment-open/a").setLastModified(start - 5_000)
        // Written by this process already, and what is not a cache of decrypted bytes.
        val fresh = file("camera/photo-2.jpg", start + 10)
        val updates = file("updates/tao.apk", start - 5_000)
        TaoLocalCaches.sweepAtStart(folder.root, start)
        old.forEach { assertFalse(it.path, it.exists()) }
        assertTrue(fresh.exists())
        assertTrue(updates.exists())
    }

    @Test fun anOpenFileGoesAfterTenMinutesAwayAndAMinuteOnReturn() {
        val now = 1_800_000_000_000L
        val stale = file("attachment-open/old/doc.pdf", now - 600_001).parentFile!!.apply { setLastModified(now - 600_001) }
        val recent = file("attachment-open/new/doc.pdf", now - 120_000).parentFile!!.apply { setLastModified(now - 120_000) }
        val handedJustNow = file("attachment-open/now/doc.pdf", now - 5_000).parentFile!!.apply { setLastModified(now - 5_000) }
        // A folder made long ago whose file is still being written is not stale.
        val writing = file("attachment-open/writing/video.mp4", now - 1_000).parentFile!!.apply { setLastModified(now - 900_000) }
        TaoLocalCaches.sweepOpenFiles(folder.root, now)
        assertFalse(stale.exists())
        assertTrue(recent.exists())
        assertTrue(writing.exists())
        // Back in front: the hand-off is over.
        TaoLocalCaches.sweepOpenFiles(folder.root, now, maxAge = TaoLocalCaches.RETURN_GRACE_MS)
        assertFalse(recent.exists())
        assertTrue(handedJustNow.exists())
    }

    @Test fun aViewersFileStaysUntilItCloses() {
        val now = 1_800_000_000_000L
        val playing = file("attachment-open/play/video.mp4", now - 900_000).apply { parentFile!!.setLastModified(now - 900_000) }
        TaoLocalCaches.hold(playing)
        TaoLocalCaches.sweepOpenFiles(folder.root, now, maxAge = 0)
        assertTrue(playing.exists())
        TaoLocalCaches.release(playing)
        assertFalse(playing.parentFile!!.exists())
    }

    @Test fun theAccountTakesEveryOpenFile() {
        val held = file("attachment-open/a/video.mp4", 0).also(TaoLocalCaches::hold)
        val other = file("attachment-open/b/doc.pdf", System.currentTimeMillis())
        TaoLocalCaches.clearOpenFiles(folder.root)
        assertFalse(held.exists())
        assertFalse(other.exists())
    }
}
