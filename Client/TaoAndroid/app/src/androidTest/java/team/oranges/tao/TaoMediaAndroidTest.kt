package team.oranges.tao

import android.Manifest
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.media.ExifInterface
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

@RunWith(AndroidJUnit4::class)
class TaoMediaAndroidTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    /** A real recording: what comes out is an MPEG-4 file Android reads back at the length recorded. */
    @Test
    fun voiceRecorderWritesAnM4aOfTheRecordedLength() {
        InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.RECORD_AUDIO)
        val recorder = TaoVoiceRecorder(context)
        recorder.start()
        Thread.sleep(1_600)
        val bytes = requireNotNull(recorder.finish()) { "nothing was recorded" }
        assertEquals("ftyp", String(bytes, 4, 4, Charsets.US_ASCII))
        val duration = requireNotNull(taoAudioDurationMs(bytes))
        assertTrue("duration $duration", duration in 1_200..2_200)
        assertTrue("nothing left behind", File(context.cacheDir, "voice").listFiles().isNullOrEmpty())
        // Finishing twice hands nothing out.
        assertNull(recorder.finish())
        // The player opens it from memory and plays it. Android 15 gives audio focus to the app in
        // front only, and the player does not play without it (a call keeps the sound to itself).
        // A hermetic launch: no app lock in front of the activity (docs/client.md "App lock").
        TaoAppLock.hermetic = true
        val window = androidx.test.core.app.ActivityScenario.launch(MainActivity::class.java)
        val player = arrayOfNulls<TaoVoicePlayer>(1)
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        instrumentation.runOnMainSync {
            player[0] = TaoVoicePlayer(context).also { it.toggle("note") { bytes.copyOf() } }
        }
        var progressed = false
        val deadline = System.currentTimeMillis() + 5_000
        while (System.currentTimeMillis() < deadline && !progressed) {
            Thread.sleep(100)
            instrumentation.runOnMainSync { progressed = player[0]!!.state.value?.let { it.playing && it.positionMs > 0 } == true }
        }
        assertTrue("the note never played", progressed)
        instrumentation.runOnMainSync { player[0]!!.stopIfCurrent("note"); assertNull(player[0]!!.state.value); player[0]!!.release() }
        window.close()
    }

    @Test
    fun anUnreadableNoteHasNoDuration() {
        assertNull(taoAudioDurationMs(ByteArray(0)))
        assertNull(taoAudioDurationMs("not audio at all".toByteArray()))
    }

    /** Sideways in its pixels, upright by EXIF, with a place in its metadata: upright pixels and no metadata come out. */
    @Test
    fun cameraPhotosComeOutUprightWithoutMetadata() {
        val capture = File(context.cacheDir, "camera").apply { mkdirs() }.let { File(it, "capture-test.jpg") }
        val sideways = Bitmap.createBitmap(400, 200, Bitmap.Config.ARGB_8888)
        Canvas(sideways).apply {
            drawRect(0f, 0f, 200f, 200f, Paint().apply { color = Color.RED })
            drawRect(200f, 0f, 400f, 200f, Paint().apply { color = Color.BLUE })
        }
        capture.outputStream().use { sideways.compress(Bitmap.CompressFormat.JPEG, 95, it) }
        ExifInterface(capture.path).apply {
            setAttribute(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_ROTATE_90.toString())
            setAttribute(ExifInterface.TAG_GPS_LATITUDE, "52/1,22/1,12/1")
            setAttribute(ExifInterface.TAG_GPS_LATITUDE_REF, "N")
            setAttribute(ExifInterface.TAG_GPS_LONGITUDE, "4/1,53/1,24/1")
            setAttribute(ExifInterface.TAG_GPS_LONGITUDE_REF, "E")
            setAttribute(ExifInterface.TAG_MAKE, "Test Camera")
            saveAttributes()
        }
        assertNotNull(ExifInterface(capture.path).getAttribute(ExifInterface.TAG_GPS_LATITUDE))

        val staged = TaoCameraPhotos.prepare(context, capture)
        assertFalse("the capture is deleted", capture.exists())
        assertEquals("image/jpeg", staged.mimeType)
        assertTrue(staged.filename, staged.filename.matches(Regex("camera-photo-\\d{8}-\\d{6}\\.jpg")))
        val photo = File(requireNotNull(staged.uri.path))
        // BitmapFactory ignores EXIF: these are the pixels as stored.
        val stored = BitmapFactory.decodeFile(photo.path)
        assertEquals(200, stored.width)
        assertEquals(400, stored.height)
        // Turned a quarter clockwise: the left (red) half is now on top.
        assertTrue(Color.red(stored.getPixel(100, 50)) > 200 && Color.blue(stored.getPixel(100, 50)) < 60)
        assertTrue(Color.blue(stored.getPixel(100, 350)) > 200 && Color.red(stored.getPixel(100, 350)) < 60)
        val exif = ExifInterface(photo.path)
        assertNull(exif.getAttribute(ExifInterface.TAG_GPS_LATITUDE))
        assertNull(exif.getAttribute(ExifInterface.TAG_MAKE))
        assertTrue(exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL) in
            setOf(ExifInterface.ORIENTATION_NORMAL, ExifInterface.ORIENTATION_UNDEFINED))

        // A staged camera photo that is not sent is deleted; a picked file is never touched.
        val picked = File(context.cacheDir, "picked.jpg").apply { writeText("x") }
        TaoCameraPhotos.discard(context, TaoPickedFile(android.net.Uri.fromFile(picked), "picked.jpg", "image/jpeg"))
        assertTrue(picked.exists())
        TaoCameraPhotos.discard(context, staged)
        assertFalse(photo.exists())
        picked.delete()
    }

    @Test
    fun qrCodesAreReadFromPictures() {
        val link = "taos://contact-bundle/AbCdEfGhIjKlMnOp"
        assertEquals(link, TaoQrDecoder.decodeBitmap(qr(link, 600)))
        // A large photo is scaled down before decoding.
        val transfer = "taos://transfer-account?payload=" + "Q".repeat(500)
        assertEquals(transfer, TaoQrDecoder.decodeBitmap(qr(transfer, 3_000)))
        assertNull(TaoQrDecoder.decodeBitmap(Bitmap.createBitmap(300, 300, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.WHITE) }))
    }

    /** The picture Share Baukode hands on, as it is and laid with a gap on a page with an alpha channel. */
    @Test
    fun baukodesAreReadFromPictures() {
        val mark = taoServerMark("https://chat.example.org")
        val content = TaoCodeContent.contact("taos://contact-bundle/AbCdEfGhIjKlMnOp", "https://chat.example.org")
        val png = content.png()
        val picture = BitmapFactory.decodeByteArray(png, 0, png.size)
        assertEquals(1080, picture.width)
        assertEquals(TaoScannedCode(content.text, baukode = true, mark = mark), TaoBaukodeDecoder.decodeBitmap(picture))
        val page = Bitmap.createBitmap(1400, 2000, Bitmap.Config.ARGB_8888).also { Canvas(it).drawBitmap(picture, 160f, 500f, null) }
        assertEquals(TaoScannedCode(content.text, baukode = true, mark = mark), TaoBaukodeDecoder.decodeBitmap(page))
        assertNull(TaoBaukodeDecoder.decodeBitmap(Bitmap.createBitmap(300, 300, Bitmap.Config.ARGB_8888)))
        // What does not fit is shared as a QR code.
        val v1 = "taos://transfer-account?payload=" + "Q".repeat(500)
        assertEquals(v1, TaoQrDecoder.decodeBitmap(TaoCodeContent(v1).png().let { BitmapFactory.decodeByteArray(it, 0, it.size) }))
    }

    private fun qr(text: String, size: Int): Bitmap {
        val matrix = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, size, size, mapOf(EncodeHintType.MARGIN to 4))
        val pixels = IntArray(size * size) { if (matrix[it % size, it / size]) Color.BLACK else Color.WHITE }
        return Bitmap.createBitmap(pixels, size, size, Bitmap.Config.ARGB_8888)
    }
}
