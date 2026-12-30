package team.oranges.tao

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.net.Uri
import androidx.core.content.FileProvider
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

/**
 * Photos and videos from the system camera (docs/client-ui.md §4.10 `+` › Camera, Record Video),
 * staged like a picked file. A photo is decoded upright and written again as JPEG at 88 %, as the
 * Apple clients do: a receiver that ignores EXIF orientation still sees it the right way up, and
 * nothing the camera app wrote into its metadata — the place it was taken, above all — leaves the
 * phone. A video loses its metadata when it is prepared for Send (TaoVideos).
 */
internal object TaoCameraPhotos {
    /** Longest side kept; anything larger is halved until it fits, so one photo never needs more than ~64 MB to decode. */
    private const val MAX_SIDE = 4096
    private const val QUALITY = 88
    private const val STALE_MS = 86_400_000L
    private const val COPY_BUFFER_BYTES = 64 * 1024

    private fun directory(context: Context) = File(context.cacheDir, "camera").apply { mkdirs() }

    /** An empty file the camera app writes into, and the `content://` uri it is handed. */
    fun newCapture(context: Context): Pair<File, Uri> {
        val file = File(directory(context), "capture-${UUID.randomUUID()}.jpg")
        return file to FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
    }

    /** An empty file the camera app records a video into (`+` › Record Video), and its `content://` uri. */
    fun newVideoCapture(context: Context): Pair<File, Uri> {
        val file = File(directory(context), "video-${UUID.randomUUID()}.mp4")
        return file to FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
    }

    /**
     * The staged video the camera recorded into `capture`: kept as it was written until Send, which
     * prepares it like any picked video (TaoVideos) — the camera's metadata goes there.
     */
    fun prepareVideo(capture: File, now: Date = Date()): TaoPickedFile {
        check(capture.length() > 0) { "The camera app saved no video." }
        return TaoPickedFile(Uri.fromFile(capture), "camera-video-${taoFileTimestamp(now)}.mp4", "video/mp4")
    }

    /** The staged photo made from `capture`, which is deleted. Blocking. */
    fun prepare(context: Context, capture: File, now: Date = Date()): TaoPickedFile {
        try {
            val out = File(directory(context), "photo-${UUID.randomUUID()}.jpg")
            writeUpright(capture, out)
            return TaoPickedFile(Uri.fromFile(out), "camera-photo-${taoFileTimestamp(now)}.jpg", "image/jpeg")
        } finally { capture.delete() }
    }

    /**
     * An image pasted into the composer (docs/client.md "Copy and paste of photos and videos"),
     * staged like a photo. It is copied out of `uri` at once — a keyboard's or the clipboard's read
     * grant does not outlive the paste. A format every client sends as it is keeps its bytes, and
     * so its metadata, as a picked photo does; any other is written as PNG without metadata. What
     * no decoder can read is refused here, whatever its type says. Blocking.
     */
    fun preparePasted(context: Context, uri: Uri, mimeType: String?, now: Date = Date(), index: Int = 0): TaoPickedFile {
        val stamp = taoFileTimestamp(now)
        val extension = taoKeptImageExtension(mimeType)
        if (mimeType == null || extension == null) {
            val out = File(directory(context), "pasted-${UUID.randomUUID()}.png")
            write(ImageDecoder.createSource(context.contentResolver, uri), out, Bitmap.CompressFormat.PNG)
            return TaoPickedFile(Uri.fromFile(out), taoPastedName("pasted-image", stamp, index, "png"), "image/png")
        }
        val out = File(directory(context), "pasted-${UUID.randomUUID()}.$extension")
        copyOut(context, uri, out)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(out.path, bounds)
        if (bounds.outWidth <= 0) {
            out.delete()
            error("Unsupported image.")
        }
        return TaoPickedFile(Uri.fromFile(out), taoPastedName("pasted-image", stamp, index, extension), mimeType)
    }

    /**
     * A video pasted into the composer: its stream copied out at once, as above, and kept like a
     * recorded one until Send prepares it (TaoVideos) or its ✕, [discard] or [sweep] deletes it. The
     * file limit is Send's, as for a picked video: a long one may still fit once it is prepared.
     * `ensureActive` runs between reads and throws to stop. Blocking.
     */
    fun preparePastedVideo(context: Context, uri: Uri, mimeType: String, filename: String, extension: String, ensureActive: () -> Unit = {}): TaoPickedFile {
        val out = File(directory(context), "pasted-video-${UUID.randomUUID()}.$extension")
        copyOut(context, uri, out, ensureActive)
        return TaoPickedFile(Uri.fromFile(out), filename, mimeType)
    }

    /**
     * A file another app shared (TaoShare), neither photo nor video: its stream copied out at once,
     * as a pasted video's is, and kept until Send reads it or its ✕, [discard] or [sweep] deletes it.
     * Blocking.
     */
    fun prepareSharedFile(context: Context, uri: Uri, filename: String, mimeType: String, extension: String, ensureActive: () -> Unit = {}): TaoPickedFile {
        val out = File(directory(context), "shared-${UUID.randomUUID()}.$extension")
        copyOut(context, uri, out, ensureActive)
        return TaoPickedFile(Uri.fromFile(out), filename, mimeType)
    }

    /** `uri`'s bytes into `target`, which is gone again if anything fails. An empty stream is a failure. */
    private fun copyOut(context: Context, uri: Uri, target: File, ensureActive: () -> Unit = {}) {
        try {
            checkNotNull(context.contentResolver.openInputStream(uri)) { "The pasted file cannot be read." }.use { input ->
                target.outputStream().use { output ->
                    val buffer = ByteArray(COPY_BUFFER_BYTES)
                    while (true) {
                        ensureActive()
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                    }
                }
            }
            check(target.length() > 0) { "The pasted file is empty." }
        } catch (error: Throwable) {
            target.delete()
            throw error
        }
    }

    /**
     * Decodes `source` with its EXIF orientation applied and writes it as a metadata-free JPEG. A
     * phone that cannot hold the photo in memory gets it at half the size, then a quarter.
     */
    fun writeUpright(source: File, target: File) = write(ImageDecoder.createSource(source), target, Bitmap.CompressFormat.JPEG)

    private fun write(source: ImageDecoder.Source, target: File, format: Bitmap.CompressFormat) {
        var maxSide = MAX_SIDE
        while (true) {
            try { return write(source, target, format, maxSide) }
            catch (outOfMemory: OutOfMemoryError) { if (maxSide <= MAX_SIDE / 4) throw outOfMemory; maxSide /= 2 }
        }
    }

    private fun write(source: ImageDecoder.Source, target: File, format: Bitmap.CompressFormat, maxSide: Int) {
        val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val side = maxOf(info.size.width, info.size.height)
            var sample = 1
            while (side / sample > maxSide) sample *= 2
            decoder.setTargetSampleSize(sample)
        }
        try {
            target.outputStream().use { check(bitmap.compress(format, QUALITY, it)) { "Could not encode the photo" } }
        } catch (error: Exception) {
            target.delete()
            throw error
        } finally { bitmap.recycle() }
    }

    /**
     * A staged file that is sent or no longer wanted: a camera photo, anything pasted or a kept recording is deleted,
     * a picked file only gives back the read grant it was staged with (`taoPickedFile`).
     */
    fun discard(context: Context, file: TaoPickedFile?) {
        val uri = file?.uri ?: return
        if (uri.scheme == "content") {
            runCatching { context.contentResolver.releasePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
            return
        }
        val path = uri.takeIf { it.scheme == "file" }?.path ?: return
        val photo = File(path)
        val folder = photo.parentFile?.canonicalFile ?: return
        // A kept recording is in its account's own folder ([TaoAccountScope.keptRecordings]).
        if (folder == directory(context).canonicalFile ||
            (folder.name == TaoKeptRecordings.DIRECTORY && folder.startsWith(context.applicationContext.filesDir.canonicalFile))) photo.delete()
    }

    /** Captures a crash or a dead process left behind. */
    fun sweep(context: Context, now: Long = System.currentTimeMillis()) {
        directory(context).listFiles()?.filter { now - it.lastModified() > STALE_MS }?.forEach { it.delete() }
    }
}

/** `20261024-153000`: the stamp the Apple clients put in the names of photos and voice notes they make. */
internal fun taoFileTimestamp(now: Date = Date()): String = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(now)
