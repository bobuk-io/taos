package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Messages that carry several files: the composer's tray, and the album a bubble draws of their photos and videos. */
class TaoAlbumTest {
    @Test fun anAlbumSplitsIntoRowsOfTwoThenRowsOfThree() {
        assertEquals(emptyList<Int>(), taoAlbumRows(0))
        assertEquals(listOf(1), taoAlbumRows(1))
        assertEquals(listOf(2), taoAlbumRows(2))
        assertEquals(listOf(3), taoAlbumRows(3))
        assertEquals(listOf(2, 2), taoAlbumRows(4))
        assertEquals(listOf(2, 3), taoAlbumRows(5))
        assertEquals(listOf(3, 3), taoAlbumRows(6))
        assertEquals(listOf(2, 2, 3), taoAlbumRows(7))
        assertEquals(listOf(2, 3, 3), taoAlbumRows(8))
        assertEquals(listOf(3, 3, 3), taoAlbumRows(9))
        assertEquals(listOf(2, 2, 3, 3), taoAlbumRows(10))
    }

    @Test fun noRowOfAnAlbumHoldsOneHoweverManyItCarries() {
        // Another client may send more than ten: the rule still holds.
        for (count in 2..40) {
            val rows = taoAlbumRows(count)
            assertEquals("$count", count, rows.sum())
            assertEquals("$count", (count + 2) / 3, rows.size)
            assertTrue("$count: $rows", rows.all { it == 2 || it == 3 })
            assertEquals("$count: twos come first", rows.sorted(), rows)
        }
    }

    private val photo = TaoAttachment("image", "a.jpg", "image/jpeg")
    private val video = TaoAttachment("video", "clip.mp4", "video/mp4")
    private val movieFile = TaoAttachment("file", "clip.mov", "video/quicktime")
    private val pdf = TaoAttachment("file", "Tickets.pdf", "application/pdf")
    private val voice = TaoAttachment("audio", "voice.m4a", "audio/mp4")

    @Test fun theAlbumIsThePhotosAndPlayableVideosInWireOrder() {
        assertEquals(listOf(0, 2, 4), taoAlbumIndices(listOf(photo, pdf, video, voice, photo, movieFile)))
        assertEquals(listOf(0, 1), taoAlbumIndices(listOf(video, video)))
    }

    @Test fun aLonePhotoOrVideoIsNoAlbum() {
        assertEquals(emptyList<Int>(), taoAlbumIndices(listOf(photo)))
        assertEquals(emptyList<Int>(), taoAlbumIndices(listOf(photo, pdf, voice)))
        assertEquals(emptyList<Int>(), taoAlbumIndices(listOf(video, movieFile)))
        assertEquals(emptyList<Int>(), taoAlbumIndices(emptyList()))
    }

    @Test fun aTrayAddsAfterWhatIsStagedInOrder() {
        val first = taoStaging(listOf("a"), listOf("b", "c"), key = { it })
        assertEquals(listOf("a", "b", "c"), first.staged)
        assertEquals(emptyList<String>(), first.refused)
        // A file staged already, or twice in one pick, is there once.
        val again = taoStaging(first.staged, listOf("b", "d", "d"), key = { it })
        assertEquals(listOf("a", "b", "c", "d"), again.staged)
        assertEquals(emptyList<String>(), again.refused)
    }

    @Test fun aTrayHoldsTenAndRefusesTheRest() {
        val nine = (1..9).map { "f$it" }
        val filled = taoStaging(nine, listOf("f10", "f11", "f12"), key = { it })
        assertEquals(TAO_MAX_ATTACHMENTS, filled.staged.size)
        assertEquals("f10", filled.staged.last())
        assertEquals(listOf("f11", "f12"), filled.refused)
        val full = taoStaging(filled.staged, listOf("f13"), key = { it })
        assertEquals(filled.staged, full.staged)
        assertEquals(listOf("f13"), full.refused)
        // A file already staged is not refused: nothing is lost by picking it again.
        assertEquals(emptyList<String>(), taoStaging(filled.staged, listOf("f1"), key = { it }).refused)
    }

    @Test fun aRemovedFileLeavesTheRestInOrder() {
        val staged = listOf("a", "b", "c", "d")
        assertEquals(listOf("a", "c", "d"), taoUnstaging(staged, listOf("b"), key = { it }))
        // Sent files go; one staged while they were on their way stays.
        assertEquals(listOf("e"), taoUnstaging(staged + "e", staged, key = { it }))
        assertEquals(staged, taoUnstaging(staged, listOf("x"), key = { it }))
    }

    @Test fun anEmptyComposerHasRoomForTen() {
        assertEquals(TAO_MAX_ATTACHMENTS, TaoComposerState().room)
        assertTrue(TaoComposerState().unstage(emptyList()).isEmpty)
    }

    @Test fun aStagedFileGoesAsAnImageASoundOrAFile() {
        assertEquals("image", taoPickedKind("image/heic"))
        assertEquals("audio", taoPickedKind("audio/mp4"))
        assertEquals("file", taoPickedKind("video/quicktime"))
        assertEquals("file", taoPickedKind("application/pdf"))
    }
}
