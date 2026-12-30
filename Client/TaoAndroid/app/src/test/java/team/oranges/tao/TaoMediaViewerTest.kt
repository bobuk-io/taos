package team.oranges.tao

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.unit.IntSize
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The media viewer's pure rules (docs/client-ui.md §4.20, G-24): its pages, their window, the Info line and the zoom. */
class TaoMediaViewerTest {
    private val photo = TaoAttachment("image", "a.jpg", "image/jpeg")
    private val pdf = TaoAttachment("file", "Tickets.pdf", "application/pdf")

    private fun message(id: String, vararg attachments: TaoAttachment, root: String? = null) =
        TaoMessage(id, "peer", "", 1, null, false, "received", attachments = attachments.toList(), threadRootId = root)

    @Test fun pagesAreTheChatsPhotosInCausalOrderOnePerImage() {
        val messages = listOf(message("m1", photo), message("m2", pdf), message("m3", photo, pdf, photo), message("m4", photo, root = "m1"))
        assertEquals(listOf("m1#0", "m3#0", "m3#2", "m4#0"), taoMediaPages(messages).map { it.key })
    }

    @Test fun videosArePagesBetweenThePhotos() {
        val video = TaoAttachment("video", "clip.mp4", "video/mp4")
        val movieFile = TaoAttachment("file", "clip.mov", "video/quicktime")
        val messages = listOf(message("m1", photo), message("m2", video, movieFile), message("m3", photo))
        assertEquals(listOf("m1#0", "m2#0", "m3#0"), taoMediaPages(messages).map { it.key })
    }

    @Test fun theWindowIsTenEarlierAndNineLater() {
        val pages = taoMediaPages((0 until 30).map { message("m$it", photo) })
        val (middle, middleIndex) = taoMediaWindow(pages, pages[15])!!
        assertEquals((5 until 25).map { "m$it#0" }, middle.map { it.key })
        assertEquals("m15#0", middle[middleIndex].key)
        val (start, startIndex) = taoMediaWindow(pages, pages[3])!!
        assertEquals((0 until 13).map { "m$it#0" }, start.map { it.key })
        assertEquals(3, startIndex)
        val (end, endIndex) = taoMediaWindow(pages, pages[28])!!
        assertEquals((18 until 30).map { "m$it#0" }, end.map { it.key })
        assertEquals(10, endIndex)
        // The tapped photo goes by its message and place, whatever version of the message the tap had.
        assertEquals(10, taoMediaWindow(pages, TaoSharedItem(message("m20", photo).copy(text = "edited"), 0))?.second)
        assertNull(taoMediaWindow(pages, TaoSharedItem(message("elsewhere", photo), 0)))
    }

    @Test fun theInfoTypeIsTheTypesExtensionElseTheFileNames() {
        assertEquals("JPG", taoMediaTypeLabel("jpg", "photo.jpeg"))
        assertEquals("PNG", taoMediaTypeLabel(null, "chart.png"))
        assertNull(taoMediaTypeLabel("", "markdown-image"))
    }

    @Test fun aZoomedPhotoStaysWithinThePage() {
        val size = IntSize(1000, 2000)
        assertEquals(Offset(500f, -1000f), taoClampOffset(size, 2f, Offset(900f, -1500f)))
        assertEquals(Offset.Zero, taoClampOffset(size, 1f, Offset(40f, 40f)))
    }

    @Test fun aDoubleTapZoomsToTheTappedPointAndBack() {
        val size = IntSize(1000, 2000)
        // 2.5× with the tapped point moved to the middle: centre + (tap − centre) × 2.5 + offset = centre.
        assertEquals(2.5f to Offset(250f, -500f), taoDoubleTapZoom(size, 1f, Offset(400f, 1200f)))
        // Near an edge the photo stops at the page's edge instead.
        assertEquals(2.5f to Offset(750f, 0f), taoDoubleTapZoom(size, 1f, Offset(0f, 1000f)))
        assertEquals(1f to Offset.Zero, taoDoubleTapZoom(size, 2.5f, Offset(10f, 10f)))
    }

    @Test fun aPinchKeepsThePointUnderTheFingers() {
        val size = IntSize(1000, 2000)
        val center = Offset(500f, 1000f)
        val fingers = Offset(600f, 900f)
        // Unzoomed, the content point under the fingers is the fingers' own point.
        val offset = taoPinchOffset(size, 1f, Offset.Zero, fingers, fingers, 2f)
        assertEquals(fingers, center + (fingers - center) * 2f + offset)
        // Moving the fingers moves the photo with them.
        val moved = taoPinchOffset(size, 2f, offset, fingers, fingers + Offset(30f, 0f), 2f)
        assertEquals(offset + Offset(30f, 0f), moved)
    }
}
