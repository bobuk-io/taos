package team.oranges.tao

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.Presentation
import androidx.media3.transformer.AudioEncoderSettings
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.InAppMp4Muxer
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID

/** The longest side a video goes out at (docs/protocol.md "Video attachments"). */
internal const val TAO_VIDEO_MAX_SIDE = 1280
/** What a re-encode gives 1280 px. A video has no size limit: a big one goes in parts (docs/protocol.md "Big files in parts"). */
internal const val TAO_VIDEO_MAX_BITRATE = 2_500_000
internal const val TAO_AUDIO_BITRATE = 128_000
private const val TAO_H264 = "video/avc"

/** A picked video as far as preparing it goes: its tracks' formats, its size as displayed, its length and its bytes, whether it is HDR. */
internal data class TaoVideoSource(
    val videoMimeType: String?,
    val audioMimeType: String?,
    val width: Int,
    val height: Int,
    val durationMs: Long,
    val sizeBytes: Long?,
    val hdr: Boolean = false
)

/**
 * How a video goes out: at `width` × `height` (`resize`: scaled down to it), its video re-encoded at
 * `videoBitrate` — or, null, its H.264 track copied as it is into a fresh MP4.
 */
internal data class TaoVideoPlan(val width: Int, val height: Int, val resize: Boolean, val videoBitrate: Int?)

/** `width` × `height` with the longer side at most `maxSide`, never enlarged, both even as encoders want them. */
internal fun taoScaledVideoSize(width: Int, height: Int, maxSide: Int = TAO_VIDEO_MAX_SIDE): Pair<Int, Int> {
    val side = maxOf(width, height)
    val scale = if (side > maxSide) maxSide.toDouble() / side else 1.0
    fun even(value: Double) = maxOf(2, value.toInt() / 2 * 2)
    return even(width * scale) to even(height * scale)
}

/** The size a video is shown at: its coded size turned by its rotation. */
internal fun taoDisplaySize(width: Int, height: Int, rotationDegrees: Int): Pair<Int, Int> =
    if (rotationDegrees % 180 != 0) height to width else width to height

/**
 * What `source` needs (docs/protocol.md "Video attachments"): an SDR H.264 video no larger than
 * 1280 px only moves into a fresh MP4, whatever its size; anything bigger, in another format or HDR
 * is re-encoded at the bitrate 1280 px needs. Nothing is squeezed to fit a size: a video bigger than
 * one encrypted file goes in parts (docs/protocol.md "Big files in parts").
 */
internal fun taoVideoPlan(source: TaoVideoSource): TaoVideoPlan {
    val (width, height) = taoScaledVideoSize(source.width, source.height)
    val resize = maxOf(source.width, source.height) > TAO_VIDEO_MAX_SIDE
    val copy = source.videoMimeType == TAO_H264 && !resize && !source.hdr
    return TaoVideoPlan(width, height, resize, if (copy) null else TAO_VIDEO_MAX_BITRATE)
}

/** A video ready to go: an MP4 in the cache and what the bubble shows of it. The file is the sender's to delete. */
internal class TaoPreparedVideo(
    val file: File,
    val filename: String,
    val poster: TaoPoster?,
    val durationMs: Long?,
    val width: Int?,
    val height: Int?
) {
    /** The attachment it becomes, before its bytes are uploaded. */
    fun attachment() = TaoAttachment("video", filename, TaoAvatarVideo.MIME_TYPE, poster = poster, durationMs = durationMs, width = width, height = height)
}

/**
 * The MP4s this phone makes with Media3 Transformer: a video for a message (docs/protocol.md "Video
 * attachments") and a video avatar ("Video avatars"). Neither keeps any of the camera's metadata —
 * the place it was shot above all — as photos keep none (TaoCameraPhotos).
 */
@OptIn(UnstableApi::class)
internal object TaoVideos {
    private const val STALE_MS = 86_400_000L
    private const val POSTER_SIDE = 320
    private const val POSTER_QUALITY = 78
    private const val AVATAR_SIDE = 480
    private const val AVATAR_MAX_MS = 10_000L
    private const val AVATAR_FRAME_RATE = 30f
    /** A few hundred kbit/s, so that ten seconds stay well under the broker's 4 MiB; lower ones if not. */
    private val AVATAR_BITRATES = listOf(800_000, 450_000, 250_000)

    private fun directory(context: Context) = File(context.cacheDir, "video-send").apply { mkdirs() }

    /**
     * `file`, a picked or recorded video, as it goes out: an MP4 of H.264 and AAC at most 1280 px on
     * its longer side, with a poster of its first frame, its length and its displayed size.
     * `onProgress` hears 0–100 while it is made. A failure is Transformer's, or a file with no video in it.
     */
    suspend fun prepare(appContext: Context, file: TaoPickedFile, onProgress: (Int) -> Unit): TaoPreparedVideo {
        val context = appContext.applicationContext
        val source = withContext(Dispatchers.IO) { probe(context, file.uri) }
        val plan = taoVideoPlan(source)
        val output = File(directory(context), "video-${UUID.randomUUID()}.mp4")
        try {
            val item = EditedMediaItem.Builder(MediaItem.fromUri(file.uri))
                .setEffects(Effects(emptyList(),
                    if (plan.resize) listOf(Presentation.createForWidthAndHeight(plan.width, plan.height, Presentation.LAYOUT_SCALE_TO_FIT)) else emptyList()))
                .build()
            val sequence = if (source.audioMimeType != null) EditedMediaItemSequence.withAudioAndVideoFrom(listOf(item))
                else EditedMediaItemSequence.withVideoFrom(listOf(item))
            val encoders = DefaultEncoderFactory.Builder(context)
                .setRequestedAudioEncoderSettings(AudioEncoderSettings.Builder().setBitrate(TAO_AUDIO_BITRATE).build())
                .apply { plan.videoBitrate?.let { setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(it).build()) } }
                .build()
            export(transformer(context).setAudioMimeType(MimeTypes.AUDIO_AAC).setEncoderFactory(encoders), composition(sequence, source.hdr), output, onProgress)
            return withContext(Dispatchers.IO) { describe(output, file.filename) }
        } catch (error: Throwable) {
            output.delete()
            throw error
        }
    }

    /**
     * A video picked as the avatar: its first frame as the usual still (TaoProfileAvatar), and its
     * first ten seconds as a square 480 px H.264 MP4 without sound, at most 4 MiB. The video is kept
     * in `files`, held there for the editor until the profile is saved.
     */
    suspend fun avatar(appContext: Context, uri: Uri, files: TaoAvatarVideoFiles): Pair<TaoAttachment, TaoAvatarVideo> {
        val context = appContext.applicationContext
        val (still, hdr) = withContext(Dispatchers.IO) {
            val frame = frame(context, uri, 1024) ?: throw TaoAvatarException(TaoAvatarProblem.VIDEO)
            val picture = try { TaoProfileAvatar.still(frame) } finally { frame.recycle() }
            picture to tracks(context, uri).hdr
        }
        val clip = MediaItem.Builder().setUri(uri)
            .setClippingConfiguration(MediaItem.ClippingConfiguration.Builder().setEndPositionMs(AVATAR_MAX_MS).build()).build()
        val item = EditedMediaItem.Builder(clip).setRemoveAudio(true)
            .setEffects(Effects(emptyList(), listOf(
                FrameDropEffect.createDefaultFrameDropEffect(AVATAR_FRAME_RATE),
                Presentation.createForWidthAndHeight(AVATAR_SIDE, AVATAR_SIDE, Presentation.LAYOUT_SCALE_TO_FIT_WITH_CROP)
            )))
            .build()
        val output = File(directory(context), "avatar-${UUID.randomUUID()}.mp4")
        try {
            for (bitrate in AVATAR_BITRATES) {
                val encoders = DefaultEncoderFactory.Builder(context)
                    .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(bitrate).build()).build()
                export(transformer(context).setEncoderFactory(encoders), composition(EditedMediaItemSequence.withVideoFrom(listOf(item)), hdr), output) { }
                if (output.length() in 1..TaoAvatarVideo.MAX_BYTES) return withContext(Dispatchers.IO) {
                    val bytes = output.readBytes()
                    val video = TaoAvatarVideo.of(bytes)
                    files.store(video, bytes, hold = true)
                    still to video
                }
            }
            throw TaoAvatarException(TaoAvatarProblem.VIDEO)
        } finally {
            output.delete()
        }
    }

    /** A staged video's first frame, at most `maxSide` on its longer side, and its length: the composer's thumbnail. Blocking. */
    fun preview(context: Context, uri: Uri, maxSide: Int): Pair<Bitmap?, Long?> = retrieve { retriever ->
        retriever.setDataSource(context, uri)
        retriever.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, maxSide, maxSide) to
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
    }

    /** Outputs a crash or a dead process left behind. */
    fun sweep(context: Context, now: Long = System.currentTimeMillis()) {
        directory(context).listFiles()?.filter { now - it.lastModified() > STALE_MS }?.forEach { it.delete() }
    }

    /** H.264 into an MP4 that keeps none of the input's metadata: the muxer writes the orientation itself. */
    private fun transformer(context: Context) = Transformer.Builder(context)
        .setVideoMimeType(MimeTypes.VIDEO_H264)
        .setMuxerFactory(InAppMp4Muxer.Factory(InAppMp4Muxer.MetadataProvider { entries -> entries.clear() }))

    /** An HDR video comes out SDR, which every client plays. Asking that of an SDR one would re-encode it for nothing. */
    private fun composition(sequence: EditedMediaItemSequence, hdr: Boolean) = Composition.Builder(sequence)
        .apply { if (hdr) setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL) }.build()

    /** Runs one export on the main thread, which Transformer wants; cancelling the caller cancels it. */
    private suspend fun export(builder: Transformer.Builder, composition: Composition, output: File, onProgress: (Int) -> Unit) =
        withContext(Dispatchers.Main) {
            val finished = CompletableDeferred<Unit>()
            val transformer = builder.addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) { finished.complete(Unit) }
                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    finished.completeExceptionally(exportException)
                }
            }).build()
            transformer.start(composition, output.path)
            val progress = launch {
                val holder = ProgressHolder()
                while (true) {
                    if (transformer.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) onProgress(holder.progress)
                    delay(250)
                }
            }
            try {
                finished.await()
            } catch (cancelled: CancellationException) {
                transformer.cancel()
                throw cancelled
            } finally {
                progress.cancel()
            }
        }

    /** The first video and audio tracks' formats, and whether the video is HDR (PQ or HLG). */
    private class TaoTracks(val video: String?, val audio: String?, val hdr: Boolean)

    private fun tracks(context: Context, uri: Uri): TaoTracks {
        var video: String? = null
        var audio: String? = null
        var hdr = false
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(context, uri, null)
            for (track in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(track)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/") && video == null) {
                    video = mime
                    val transfer = if (format.containsKey(MediaFormat.KEY_COLOR_TRANSFER)) format.getInteger(MediaFormat.KEY_COLOR_TRANSFER) else 0
                    hdr = transfer == MediaFormat.COLOR_TRANSFER_ST2084 || transfer == MediaFormat.COLOR_TRANSFER_HLG
                }
                if (mime.startsWith("audio/") && audio == null) audio = mime
            }
        } finally { extractor.release() }
        return TaoTracks(video, audio, hdr)
    }

    private fun probe(context: Context, uri: Uri): TaoVideoSource {
        val tracks = tracks(context, uri)
        val sizeBytes = context.contentResolver.openAssetFileDescriptor(uri, "r")?.use { it.length.takeIf { length -> length >= 0 } }
        return retrieve { retriever ->
            retriever.setDataSource(context, uri)
            val (width, height) = displaySize(retriever)
            require(tracks.video != null && width > 0 && height > 0) { "There is no video in this file." }
            TaoVideoSource(tracks.video, tracks.audio, width, height,
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L, sizeBytes, tracks.hdr)
        }
    }

    /** What the bubble shows of a prepared `output`: its poster, length and displayed size. */
    private fun describe(output: File, sourceName: String): TaoPreparedVideo = retrieve { retriever ->
        retriever.setDataSource(output.path)
        val (width, height) = displaySize(retriever)
        val poster = retriever.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, POSTER_SIDE, POSTER_SIDE)?.let(::poster)
        val name = sourceName.substringBeforeLast('.', sourceName).substringAfterLast('/').ifBlank { "video" } + ".mp4"
        TaoPreparedVideo(output, name, poster, retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull(),
            width.takeIf { it > 0 }, height.takeIf { it > 0 })
    }

    /** The first frame as a JPEG of at most 320 px on its longer side: a few tens of KB inside the message. */
    private fun poster(frame: Bitmap): TaoPoster? {
        val (width, height) = TaoProfileAvatar.scaledSize(frame.width, frame.height, POSTER_SIDE)
        val scaled = if (width == frame.width && height == frame.height) frame else Bitmap.createScaledBitmap(frame, width, height, true)
        try {
            val jpeg = ByteArrayOutputStream().use { out -> if (!scaled.compress(Bitmap.CompressFormat.JPEG, POSTER_QUALITY, out)) return null; out.toByteArray() }
            return TaoPoster("image/jpeg", TaoBlobCrypto.encode(jpeg)).takeIf { jpeg.size <= TaoPoster.MAX_BYTES }
        } finally {
            if (scaled !== frame) scaled.recycle()
            frame.recycle()
        }
    }

    private fun frame(context: Context, uri: Uri, maxSide: Int): Bitmap? = retrieve { retriever ->
        retriever.setDataSource(context, uri)
        retriever.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, maxSide, maxSide)
    }

    private fun displaySize(retriever: MediaMetadataRetriever): Pair<Int, Int> {
        fun number(key: Int) = retriever.extractMetadata(key)?.toIntOrNull() ?: 0
        return taoDisplaySize(number(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH), number(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT),
            number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION))
    }

    private fun <T> retrieve(block: (MediaMetadataRetriever) -> T): T {
        val retriever = MediaMetadataRetriever()
        try { return block(retriever) } finally { retriever.release() }
    }
}
