package team.oranges.tao

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * S-10 (docs/client-ui.md §4.9 "Inline markdown images"): an image written into a message from a remote
 * address is never fetched while the bubble is drawn. It waits behind "Show image · <host>"; what its tap
 * does is TaoLinkFetcherTest's and TaoLinkPreviewAndroidTest's. `data:` images draw.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoRemoteInlineImagesTest {
    @Test fun onlyADataImageDrawsInPlace() {
        assertEquals(TaoInlineImageShow.Inline, TaoMarkdownImage("chart", "data:image/png;base64,iVBORw==").show)
        assertEquals(TaoInlineImageShow.Placeholder("example.com", "https://example.com/a.png"),
            TaoMarkdownImage("a", "https://example.com/a.png").show)
        assertEquals(TaoInlineImageShow.Placeholder("192.168.1.1", "http://192.168.1.1/a"),
            TaoMarkdownImage("x", "http://192.168.1.1/a").show)
        assertEquals(TaoInlineImageShow.Unavailable, TaoMarkdownImage("", "file:///etc/passwd").show)
        assertEquals(TaoInlineImageShow.Unavailable, TaoMarkdownImage("", "javascript:alert(1)").show)
        assertEquals(TaoInlineImageShow.Unavailable, TaoMarkdownImage("", "https:///no-host").show)
    }

    @Test fun theLoaderNeverFetchesARemoteImage() {
        val remote = TaoMarkdownImage("x", "http://192.168.1.1/a")
        val failure = runCatching { runBlocking { TaoInlineImages.load(remote) } }.exceptionOrNull()
        assertTrue("a remote image must be refused, not fetched: $failure", failure is IllegalStateException)
        assertNull(TaoInlineImages.loaded(remote.source))
    }
}
