package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoUpdaterTest {
    private val sha = "AB".repeat(32)

    @Test fun theDownloadPageDescribesARelease() {
        val json = """{"version": "0.1.0", "build": "20261029060301", "revision": "e64e882", "published_at": "2026-10-29T06:10:00Z",
            "size": 39347529, "sha256": "$sha"}"""
        assertEquals(TaoRelease("0.1.0", "20261029060301", 39_347_529, sha.lowercase()), TaoRelease.parse(json))
    }

    @Test fun anIncompleteDescriptionIsNoRelease() {
        assertNull(TaoRelease.parse("""{"build": "20261029060301", "size": 1}"""))
        assertNull(TaoRelease.parse("""{"build": "2026-10-29", "size": 1, "sha256": "$sha"}"""))
        assertNull(TaoRelease.parse("""{"build": "20261029060301", "size": 0, "sha256": "$sha"}"""))
        assertNull(TaoRelease.parse("""{"build": "20261029060301", "size": 1, "sha256": "not-a-digest"}"""))
        assertNull(TaoRelease.parse("<html>Enter the PIN</html>"))
    }

    @Test fun onlyALaterBuildIsAnUpdate() {
        assertTrue(taoUpdateDue("20261029060301", "20261027143328"))
        assertFalse(taoUpdateDue("20261029060301", "20261029060301"))
        assertFalse(taoUpdateDue("20261027143328", "20261029060301"))
        // A build without a stamp (a debug build, an old release) is never compared.
        assertFalse(taoUpdateDue("20261029060301", ""))
        assertFalse(taoUpdateDue("", "20261029060301"))
    }
}
