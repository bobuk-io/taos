package team.oranges.tao

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/** Why a picked file cannot be a profile photo; `VIDEO`: a video that could not be made into a video avatar. */
internal enum class TaoAvatarProblem { UNSUPPORTED, TOO_LARGE, VIDEO }

/**
 * Edit Profile's photo (docs/client-ui.md §4.16.1, G-14): left as it is, a new one, or none. A new
 * one picked as a video is its still and the video avatar (docs/protocol.md "Video avatars"), whose
 * file waits in [TaoAccountScope.avatarVideos].
 */
internal sealed interface TaoAvatarChange {
    data object Keep : TaoAvatarChange
    data class Set(val avatar: TaoAttachment, val video: TaoAvatarVideo? = null) : TaoAvatarChange
    data object Remove : TaoAvatarChange
}

/** A photo the person picked that cannot be their avatar; the message says why. */
internal class TaoAvatarException(val problem: TaoAvatarProblem) : Exception(problem.name)

/**
 * The account's own picture (docs/client-ui.md §4.1 ③, §4.16.1). What the person picks is checked
 * as on the Apple clients — one of the raster types the broker stores (`normalize_avatar`), at most
 * 4 MB, decodable — and then kept at the display scale every client keeps avatars at (docs/client.md,
 * 512 px JPEG), upright and without the metadata the camera wrote: the server publishes it to anyone.
 */
internal object TaoProfileAvatar {
    const val MAX_BYTES = 4 * 1024 * 1024
    const val MAX_PIXEL = 512
    private const val QUALITY = 85
    /** The broker's `normalize_avatar` types, as `TaoIOSModel.supportedProfileAvatarMIMETypes`. */
    val MIME_TYPES = setOf("image/png", "image/jpeg", "image/gif", "image/webp", "image/heic", "image/heif")

    /** Why a picked file of `sizeBytes` and `mimeType` cannot be a profile photo, or null when it may be one. */
    fun problem(sizeBytes: Long, mimeType: String?): TaoAvatarProblem? = when {
        mimeType?.trim()?.lowercase() !in MIME_TYPES || sizeBytes <= 0 -> TaoAvatarProblem.UNSUPPORTED
        sizeBytes > MAX_BYTES -> TaoAvatarProblem.TOO_LARGE
        else -> null
    }

    /** The size a `width` × `height` picture is kept at: its longest side at most `maxPixel`, never enlarged. */
    fun scaledSize(width: Int, height: Int, maxPixel: Int = MAX_PIXEL): Pair<Int, Int> {
        val side = maxOf(width, height)
        if (side <= maxPixel) return width to height
        return maxOf(1, Math.round(width.toDouble() * maxPixel / side).toInt()) to maxOf(1, Math.round(height.toDouble() * maxPixel / side).toInt())
    }

    /** The photo at `uri` as this account's avatar, or [TaoAvatarException] saying why it cannot be. Blocking. */
    fun fromUri(context: Context, uri: Uri): TaoAttachment {
        val resolver = context.contentResolver
        val stream = resolver.openInputStream(uri) ?: throw TaoAvatarException(TaoAvatarProblem.UNSUPPORTED)
        // Null: more than the limit, which is all there is to know about it.
        val bytes = stream.use { try { TaoResponseBytes.read(it, MAX_BYTES) } catch (_: IllegalStateException) { null } }
        problem(bytes?.size?.toLong() ?: (MAX_BYTES + 1L), resolver.getType(uri))?.let { throw TaoAvatarException(it) }
        return attachment(encode(checkNotNull(bytes)) ?: throw TaoAvatarException(TaoAvatarProblem.UNSUPPORTED))
    }

    /** An avatar the server holds (up to 4 MiB, any stored type) at display scale; null when it does not decode. Blocking. */
    fun displayScale(avatar: TaoAttachment): TaoAttachment? =
        try { encode(TaoBlobCrypto.decode(avatar.data))?.let(::attachment) } catch (_: IllegalArgumentException) { null }

    /** A video avatar's still: `frame`, its first frame, cut to the middle square and kept at display scale. Blocking. */
    fun still(frame: Bitmap): TaoAttachment {
        val side = minOf(frame.width, frame.height)
        val target = minOf(side, MAX_PIXEL)
        val square = Bitmap.createBitmap(frame, (frame.width - side) / 2, (frame.height - side) / 2, side, side)
        val scaled = if (target == side) square else Bitmap.createScaledBitmap(square, target, target, true)
        try {
            return attachment(ByteArrayOutputStream().use { out -> check(scaled.compress(Bitmap.CompressFormat.JPEG, QUALITY, out)); out.toByteArray() })
        } finally {
            if (scaled !== frame) scaled.recycle()
            if (square !== frame && square !== scaled) square.recycle()
        }
    }

    private fun attachment(jpeg: ByteArray) = TaoAttachment("image", "avatar.jpg", "image/jpeg", TaoBlobCrypto.encode(jpeg))

    private fun encode(bytes: ByteArray): ByteArray? = try {
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val (width, height) = scaledSize(info.size.width, info.size.height)
            decoder.setTargetSize(width, height)
        }
        try {
            ByteArrayOutputStream().use { out -> check(bitmap.compress(Bitmap.CompressFormat.JPEG, QUALITY, out)); out.toByteArray() }
        } finally { bitmap.recycle() }
    } catch (_: Exception) {
        null
    }
}
