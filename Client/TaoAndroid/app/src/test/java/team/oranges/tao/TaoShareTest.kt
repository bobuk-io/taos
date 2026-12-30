package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Sharing into Tao from another app's Share sheet (docs/client.md "Sharing into TaoS"). */
class TaoShareTest {
    @Test fun onlyAnotherAppsContentIsRead() {
        assertTrue(taoShareAccepts("content", "com.google.android.apps.photos", "team.oranges.tao"))
        assertTrue(taoShareAccepts("content", null, "team.oranges.tao"))
        // A file uri, or one of this app's own providers, would read this app's private files.
        assertFalse(taoShareAccepts("file", null, "team.oranges.tao"))
        assertFalse(taoShareAccepts("content", "team.oranges.tao", "team.oranges.tao"))
        assertFalse(taoShareAccepts(null, null, "team.oranges.tao"))
    }

    @Test fun theTextIsTheSharesOwnElseItsSubject() {
        assertEquals("https://example.com", taoShareText("  https://example.com \n", "Example"))
        assertEquals("Example", taoShareText("   ", "Example"))
        assertNull(taoShareText(null, " "))
    }

    @Test fun aSharedFileKeepsItsNameWithoutAPath() {
        assertEquals("IMG_0001.jpg", taoSharedName("IMG_0001.jpg", "fallback.jpg"))
        assertEquals("secret.txt", taoSharedName("../../shared_prefs/secret.txt", "fallback.bin"))
        assertEquals("evil.pdf", taoSharedName("C:\\evil.pdf", "fallback.bin"))
        assertEquals("fallback.bin", taoSharedName("..", "fallback.bin"))
        assertEquals("fallback.bin", taoSharedName(null, "fallback.bin"))
        // An image written again as PNG says so in its name.
        assertEquals("scan.png", taoSharedName("scan.tiff", "fallback.png", "png"))
        assertEquals("Photo.JPG", taoSharedName("Photo.JPG", "fallback.jpg", "jpg"))
        assertEquals("noext.png", taoSharedName("noext", "fallback.png", "png"))
    }

    @Test fun onlyLettersAndDigitsNameOurCopy() {
        assertTrue(taoSafeExtension("mp4"))
        assertTrue(taoSafeExtension("heic"))
        assertFalse(taoSafeExtension(""))
        assertFalse(taoSafeExtension("b/../../x"))
        assertFalse(taoSafeExtension("tar.gz"))
        assertFalse(taoSafeExtension("averyverylongone"))
    }

    @Test fun thePickersLineNamesWhatGoes() {
        assertNull(taoShareKind(emptyList()))
        assertEquals(TaoShareKind.PHOTOS, taoShareKind(listOf("image/jpeg", "image/png")))
        assertEquals(TaoShareKind.VIDEOS, taoShareKind(listOf("video/mp4")))
        assertEquals(TaoShareKind.ONE_FILE, taoShareKind(listOf("application/pdf")))
        assertEquals(TaoShareKind.FILES, taoShareKind(listOf("image/jpeg", "video/mp4")))
    }
}
