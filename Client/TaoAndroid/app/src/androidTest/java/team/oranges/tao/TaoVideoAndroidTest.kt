package team.oranges.tao

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.Mp4LocationData
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.InAppMp4Muxer
import androidx.media3.transformer.Transformer
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/**
 * What TaoVideos makes on a real Android (docs/protocol.md "Video attachments", "Video avatars"):
 * the MP4 a message carries, without the place it was shot, and a video avatar. The sources are
 * made here by Transformer from a picture, with silent AAC sound and a location in their metadata.
 */
@androidx.annotation.OptIn(UnstableApi::class)
@RunWith(AndroidJUnit4::class)
class TaoVideoAndroidTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    private fun source(width: Int, height: Int, durationMs: Long, name: String): File = taoTestVideo(context, width, height, durationMs, name)

    private fun <T> retrieve(file: File, block: (MediaMetadataRetriever) -> T): T {
        val retriever = MediaMetadataRetriever()
        try { retriever.setDataSource(file.path); return block(retriever) } finally { retriever.release() }
    }

    private fun trackMimes(file: File): List<String> {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.path)
            return (0 until extractor.trackCount).mapNotNull { extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME) }
        } finally { extractor.release() }
    }

    private fun poster(prepared: TaoPreparedVideo): Bitmap {
        val bytes = TaoBlobCrypto.decode(checkNotNull(prepared.poster).data)
        return checkNotNull(BitmapFactory.decodeByteArray(bytes, 0, bytes.size))
    }

    @Test fun aVideoThatFitsIsCopiedIntoAFreshMp4WithoutItsPlace() = runBlocking {
        val source = source(1280, 720, 2_000, "fits")
        assertNotNull("the source has a place to lose", retrieve(source) { it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION) })
        val prepared = TaoVideos.prepare(context, TaoPickedFile(Uri.fromFile(source), "holiday.mov", "video/quicktime")) { }
        try {
            assertEquals("holiday.mp4", prepared.filename)
            assertEquals(1280, prepared.width)
            assertEquals(720, prepared.height)
            assertTrue("duration ${prepared.durationMs}", (prepared.durationMs ?: 0L) in 1_500L..2_600L)
            assertTrue(prepared.file.length() > 0)
            assertNull(retrieve(prepared.file) { it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION) })
            assertEquals(setOf("video/avc", "audio/mp4a-latm"), trackMimes(prepared.file).toSet())
            val poster = poster(prepared)
            assertEquals(320, maxOf(poster.width, poster.height))
            assertTrue(poster.width > poster.height)
            assertEquals("video/mp4", prepared.attachment().mimeType)
        } finally { prepared.file.delete(); source.delete() }
    }

    @Test fun aLargerOrPortraitVideoComesOutAt1280UprightAndItsPosterToo() = runBlocking {
        val landscape = source(1920, 1080, 1_000, "large")
        val wide = TaoVideos.prepare(context, TaoPickedFile(Uri.fromFile(landscape), "large.mp4", "video/mp4")) { }
        try {
            assertEquals(1280 to 720, wide.width to wide.height)
            assertEquals(1280 to 720, retrieve(wide.file) { taoDisplaySize(it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)!!.toInt(),
                it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)!!.toInt(), it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)!!.toInt()) })
        } finally { wide.file.delete(); landscape.delete() }
        val portrait = source(1080, 1920, 1_000, "portrait")
        val tall = TaoVideos.prepare(context, TaoPickedFile(Uri.fromFile(portrait), "portrait.mp4", "video/mp4")) { }
        try {
            assertEquals(720 to 1280, tall.width to tall.height)
            val poster = poster(tall)
            assertTrue("poster ${poster.width}×${poster.height}", poster.height > poster.width)
        } finally { tall.file.delete(); portrait.delete() }
    }

    @Test fun aVideoAvatarIsASquareSilentMp4OfTenSecondsAndAStill() = runBlocking {
        val source = source(1280, 720, 12_000, "avatar")
        val (still, video) = TaoVideos.avatar(context, Uri.fromFile(source), TaoAccountScope.primary(context).avatarVideos)
        val files = TaoAccountScope.primary(context).avatarVideos
        try {
            val stillBytes = TaoBlobCrypto.decode(still.data)
            val picture = checkNotNull(BitmapFactory.decodeByteArray(stillBytes, 0, stillBytes.size))
            assertEquals("image/jpeg", still.mimeType)
            assertEquals(512 to 512, picture.width to picture.height)
            assertTrue(files.has(video))
            assertTrue(video.sizeBytes in 1..TaoAvatarVideo.MAX_BYTES.toLong())
            val file = files.file(video.sha256)
            assertEquals(listOf("video/avc"), trackMimes(file))
            assertEquals(480 to 480, retrieve(file) { it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)!!.toInt() to
                it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)!!.toInt() })
            val duration = retrieve(file) { it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)!!.toLong() }
            assertTrue("duration $duration", duration in 9_000L..10_100L)
            assertEquals("ftyp", String(checkNotNull(files.read(video)), 4, 4, Charsets.US_ASCII))
            assertNull(retrieve(file) { it.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION) })
        } finally {
            files.file(video.sha256).delete()
            source.delete()
        }
    }

    @Test fun exoPlayerPlaysWhatWasPrepared() {
        val source = source(1280, 720, 1_500, "play")
        val prepared = runBlocking { TaoVideos.prepare(context, TaoPickedFile(Uri.fromFile(source), "play.mp4", "video/mp4")) { } }
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val player = arrayOfNulls<ExoPlayer>(1)
        try {
            instrumentation.runOnMainSync {
                player[0] = ExoPlayer.Builder(context).build().apply { volume = 0f; setMediaItem(MediaItem.fromUri(Uri.fromFile(prepared.file))); prepare() }
            }
            var ready = false
            var duration = 0L
            val deadline = System.currentTimeMillis() + 10_000
            while (System.currentTimeMillis() < deadline && !ready) {
                Thread.sleep(100)
                instrumentation.runOnMainSync { ready = player[0]!!.playbackState == Player.STATE_READY; duration = player[0]!!.duration }
            }
            assertTrue("never ready", ready)
            assertTrue("duration $duration", duration in 1_000L..2_100L)
        } finally {
            instrumentation.runOnMainSync { player[0]?.release() }
            prepared.file.delete()
            source.delete()
        }
    }
}

/**
 * A `width` × `height` H.264 video of `durationMs` with silent AAC sound, made by Transformer from a
 * picture, with a place in its metadata: what a phone's camera hands the app, near enough.
 */
@androidx.annotation.OptIn(UnstableApi::class)
internal fun taoTestVideo(context: Context, width: Int, height: Int, durationMs: Long, name: String): File = runBlocking {
    val picture = File(context.cacheDir, "$name.png")
    val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
    Canvas(bitmap).apply {
        drawColor(Color.rgb(30, 120, 200))
        drawCircle(width / 3f, height / 2f, minOf(width, height) / 4f, Paint().apply { color = Color.YELLOW })
    }
    picture.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    bitmap.recycle()
    val output = File(context.cacheDir, "$name.mp4").apply { delete() }
    withContext(Dispatchers.Main) {
        val finished = CompletableDeferred<Unit>()
        val item = EditedMediaItem.Builder(MediaItem.Builder().setUri(Uri.fromFile(picture)).setMimeType(MimeTypes.IMAGE_PNG)
            .setImageDurationMs(durationMs).build()).setFrameRate(30).build()
        Transformer.Builder(context).setVideoMimeType(MimeTypes.VIDEO_H264)
            .setMuxerFactory(InAppMp4Muxer.Factory(InAppMp4Muxer.MetadataProvider { it.add(Mp4LocationData(51.5f, -0.12f)) }))
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) { finished.complete(Unit) }
                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    finished.completeExceptionally(exportException)
                }
            }).build()
            .start(Composition.Builder(EditedMediaItemSequence.withAudioAndVideoFrom(listOf(item))).build(), output.path)
        try { finished.await() } catch (error: ExportException) {
            // Android 9's emulator has no encoder that works; there is nothing to test with.
            if (android.os.Build.VERSION.SDK_INT >= 29) throw error
            throw org.junit.AssumptionViolatedException("no video can be made here", error)
        }
    }
    picture.delete()
    output
}
