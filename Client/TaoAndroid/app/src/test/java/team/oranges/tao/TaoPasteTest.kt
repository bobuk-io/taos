package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Pasting photos and videos into a composer, and the names they go onto the clipboard under. */
class TaoPasteTest {
    @Test fun anItemIsWhatItsProviderSaysItIs() {
        assertEquals(TaoPastedKind.IMAGE, taoPastedKind("content", "image/png", listOf("image/png")))
        assertEquals(TaoPastedKind.VIDEO, taoPastedKind("content", "video/mp4", listOf("video/mp4")))
        assertEquals(TaoPastedKind.IMAGE, taoPastedKind("content", "IMAGE/PNG; x=y", emptyList()))
        // A file manager's clip: the PDF stays out, whatever the clip's description also names.
        assertNull(taoPastedKind("content", "application/pdf", listOf("application/pdf", "image/png")))
        assertNull(taoPastedKind("content", "text/plain", listOf("text/plain")))
    }

    @Test fun aProviderThatSaysNothingLeavesItToTheClipIfItNamesOneKind() {
        assertEquals(TaoPastedKind.IMAGE, taoPastedKind("content", null, listOf("text/plain", "image/png")))
        assertEquals(TaoPastedKind.VIDEO, taoPastedKind("content", null, listOf("video/*")))
        assertEquals(TaoPastedKind.VIDEO, taoPastedKind("content", "application/octet-stream", listOf("video/mp4", "video/webm")))
        assertNull(taoPastedKind("content", null, listOf("image/png", "video/mp4")))
        assertNull(taoPastedKind("content", null, listOf("text/uri-list")))
        assertNull(taoPastedKind("content", null, emptyList()))
    }

    @Test fun onlyAContentUriIsPasted() {
        // The app reads a pasted uri as itself: a file uri from another app could reach its private files.
        assertNull(taoPastedKind("file", null, listOf("image/png")))
        assertNull(taoPastedKind("file", "image/png", listOf("image/png")))
        assertNull(taoPastedKind("https", "image/png", listOf("image/png")))
        assertNull(taoPastedKind(null, "image/png", listOf("image/png")))
    }

    @Test fun anItemGoesAsItsOwnTypeElseTheFirstOfItsKindTheClipNames() {
        assertEquals("video/quicktime", taoPastedType(TaoPastedKind.VIDEO, "video/quicktime", listOf("video/mp4")))
        assertEquals("image/gif", taoPastedType(TaoPastedKind.IMAGE, null, listOf("text/plain", "image/gif", "image/png")))
        assertEquals("image/gif", taoPastedType(TaoPastedKind.IMAGE, "application/octet-stream", listOf("image/gif")))
        assertEquals("image/jpeg", taoPastedType(TaoPastedKind.IMAGE, "image/jpg", emptyList()))
        // A wildcard says nothing.
        assertNull(taoPastedType(TaoPastedKind.VIDEO, null, listOf("video/*")))
        assertEquals("video/webm", taoPastedType(TaoPastedKind.VIDEO, null, listOf("video/*", "video/webm")))
    }

    @Test fun aPasteTakesWhatTheTrayHasRoomForInOrder() {
        assertEquals(TaoPastePlan(listOf("a", "b"), 0), taoPastePlan(listOf("a", "b"), 10))
        assertEquals(TaoPastePlan(listOf("a", "b"), 0), taoPastePlan(listOf("a", "b"), 2))
        assertEquals(TaoPastePlan(listOf("a"), 2), taoPastePlan(listOf("a", "b", "c"), 1))
        assertEquals(TaoPastePlan(emptyList<String>(), 2), taoPastePlan(listOf("a", "b"), 0))
        assertEquals(TaoPastePlan(emptyList<String>(), 1), taoPastePlan(listOf("a"), -3))
        assertEquals(TaoPastePlan(emptyList<String>(), 0), taoPastePlan(emptyList<String>(), 5))
    }

    @Test fun theFormatsEveryClientSendsKeepTheirBytes() {
        assertEquals("png", taoKeptImageExtension("image/png"))
        assertEquals("jpg", taoKeptImageExtension("image/jpeg"))
        assertEquals("gif", taoKeptImageExtension("image/gif"))
        assertEquals("heic", taoKeptImageExtension("image/heic"))
        assertEquals("heif", taoKeptImageExtension("image/heif"))
        assertEquals("webp", taoKeptImageExtension("image/webp"))
    }

    @Test fun anyOtherFormatBecomesPng() {
        assertNull(taoKeptImageExtension("image/bmp"))
        assertNull(taoKeptImageExtension("image/tiff"))
        assertNull(taoKeptImageExtension("image/avif"))
        assertNull(taoKeptImageExtension(null))
    }

    @Test fun theItemsOfOnePasteHaveNamesOfTheirOwn() {
        assertEquals("pasted-image-20261024-153000.png", taoPastedName("pasted-image", "20261024-153000", 0, "png"))
        assertEquals("pasted-image-20261024-153000-2.gif", taoPastedName("pasted-image", "20261024-153000", 1, "gif"))
    }

    @Test fun aPastedVideoKeepsTheNameItsProviderGives() {
        assertEquals("Trip.mov", taoPastedVideoName("Trip.mov", "20261024-153000", 0, "mov"))
        assertEquals("evil.mp4", taoPastedVideoName("../../evil.mp4", "20261024-153000", 0, "mp4"))
        assertEquals("evil.mp4", taoPastedVideoName("..\\evil.mp4", "20261024-153000", 0, "mp4"))
    }

    @Test fun aPastedVideoWithoutANameGetsOneOfOurOwn() {
        assertEquals("pasted-video-20261024-153000.webm", taoPastedVideoName(null, "20261024-153000", 0, "webm"))
        assertEquals("pasted-video-20261024-153000-3.mp4", taoPastedVideoName("  ", "20261024-153000", 2, "mp4"))
        assertEquals("pasted-video-20261024-153000.mp4", taoPastedVideoName("..", "20261024-153000", 0, "mp4"))
        assertEquals("pasted-video-20261024-153000.mp4", taoPastedVideoName("a/", "20261024-153000", 0, "mp4"))
    }

    private val extensions = mapOf("jpg" to "image/jpeg", "jpeg" to "image/jpeg", "png" to "image/png", "mp4" to "video/mp4", "mov" to "video/quicktime", "pdf" to "application/pdf")
    private val types = mapOf("image/jpeg" to "jpg", "image/png" to "png", "video/mp4" to "mp4")
    private fun clipName(filename: String, mimeType: String) = taoClipFilename(filename, mimeType, extensions::get, types::get)

    @Test fun aFileGoesOntoTheClipboardUnderANameThatSaysItsKind() {
        assertEquals("a.jpg", clipName("a.jpg", "image/jpeg"))
        assertEquals("a.jpeg", clipName("a.jpeg", "image/jpeg"))
        assertEquals("clip.mp4", clipName("clip.mp4", "video/mp4"))
        // Another type of the same kind is still that kind for whoever asks.
        assertEquals("clip.mov", clipName("clip.mov", "video/mp4"))
        assertEquals("a.jpg", clipName("a.JPG", "image/jpeg"))
        assertEquals("my.holiday.png", clipName("my.holiday.PNG", "image/png"))
    }

    @Test fun aNameThatHidesItsKindGetsTheTypesExtension() {
        assertEquals("photo.jpg", clipName("photo", "image/jpeg"))
        assertEquals("clip.final.mp4", clipName("clip.final", "video/mp4"))
        assertEquals("notes.pdf.png", clipName("notes.pdf", "image/png"))
        assertEquals("attachment.bin.mp4", clipName("attachment.bin", "video/mp4"))
        assertEquals("photo.jpg", clipName("photo", "IMAGE/JPEG; x=y"))
    }

    @Test fun aTypeNobodyKnowsLeavesTheNameAlone() {
        assertEquals("photo", clipName("photo", "image/x-unknown"))
        assertEquals("photo.bin", clipName("photo.bin", ""))
    }
}
