package team.oranges.tao

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.LuminanceSource
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import org.json.JSONObject
import team.oranges.tao.core.BaukodePixels
import team.oranges.tao.core.BaukodePlane
import team.oranges.tao.core.BaukodeReading
import team.oranges.tao.core.baukodeRead
import team.oranges.tao.core.baukodeReadYuv
import java.net.URI
import java.nio.ByteBuffer
import java.util.Base64

/**
 * What a scanned Tao code says, Baukode or QR (`TaoQRCodePayload` of the Apple clients): an account on its way to
 * this device, a contact to add, or the passphrase key export older clients made.
 */
internal sealed interface TaoQrPayload {
    data class Transfer(val link: String) : TaoQrPayload
    data class Contact(val link: String) : TaoQrPayload
    /** An invitation to make an account (docs/client.md "Registration by invitation"): never a contact to add. */
    data class Invite(val link: String) : TaoQrPayload
    data object KeyExport : TaoQrPayload
    /** Some other code: a web page, a Wi-Fi network… */
    data object Unsupported : TaoQrPayload

    companion object {
        private val CODE = Regex("[A-Za-z0-9_-]{6,256}")

        fun parse(value: String): TaoQrPayload {
            val trimmed = value.trim()
            if (trimmed.isEmpty()) return Unsupported
            val uri = try { URI(trimmed) } catch (_: Exception) { null }
            if (TaoInviteLink.parseLink(trimmed) != null) return Invite(trimmed)
            if (uri?.scheme != null) {
                if (uri.scheme.equals("taos", ignoreCase = true)) return when (uri.host) {
                    "transfer-account", "link-device" -> Transfer(trimmed)
                    "key-export" -> KeyExport
                    "contact-bundle", "bundle" -> Contact(trimmed)
                    else -> Unsupported
                }
                // The https form of a contact link names the bundle in its path or its `code`.
                val path = uri.path.orEmpty().split('/').filter(String::isNotEmpty)
                val named = path.firstOrNull() == "contact-bundle" || "contact-bundles" in path ||
                    uri.rawQuery?.split('&')?.any { it.startsWith("code=") && it.length > 5 } == true
                return if ((uri.scheme == "https" || uri.scheme == "http") && named) Contact(trimmed) else Unsupported
            }
            // A bare transfer or key-export payload, as the oldest Mac QR codes held them.
            wrapperKind(trimmed)?.let { kind ->
                when (kind) {
                    "tao-account-transfer" -> return Transfer(trimmed)
                    "tao-silence-key-export" -> return KeyExport
                }
            }
            // A bare bundle code or account id.
            return if (trimmed.matches(CODE)) Contact(trimmed) else Unsupported
        }

        private fun wrapperKind(value: String): String? = try {
            val json = JSONObject(String(Base64.getUrlDecoder().decode(value), Charsets.UTF_8))
            json.optString("kind").takeIf { json.optString("version") == "v1" }
        } catch (_: Exception) {
            null
        }
    }
}

/**
 * What a camera frame or a picture said: untrusted text (docs/protocol.md "Baukode"). `mark` comes with a contact's
 * Baukode only and names its server.
 */
internal data class TaoScannedCode(val text: String, val baukode: Boolean = false, val mark: UByte? = null) {
    /** A bare contact code is what old QR codes held; a Baukode with text that is no link is nothing of ours. */
    fun payload(): TaoQrPayload = if (baukode && "://" !in text) TaoQrPayload.Unsupported else TaoQrPayload.parse(text)
}

/** Our own codes out of camera frames and pictures, with tao-core (docs/protocol.md "Baukode"). */
internal object TaoBaukodeDecoder {
    /** A frame without a figure takes all of it. */
    private const val FRAME_BUDGET_MS = 80u
    private const val PICTURE_BUDGET_MS = 4_000u

    fun decodeFrame(width: Int, height: Int, y: BaukodePlane, u: BaukodePlane, v: BaukodePlane): TaoScannedCode? =
        baukodeReadYuv(width, height, y, u, v, FRAME_BUDGET_MS)?.let(::code)

    /** `rgba`: four bytes a pixel, `rowStride` bytes a row. */
    fun decodePixels(rgba: ByteArray, width: Int, height: Int, rowStride: Int): TaoScannedCode? =
        baukodeRead(rgba, width, height, rowStride, BaukodePixels.RGBA, PICTURE_BUDGET_MS)?.let(::code)

    fun decodeBitmap(bitmap: Bitmap): TaoScannedCode? {
        // Any other format, and what is transparent, on white in 8 bits a channel.
        val plain = if (bitmap.config == Bitmap.Config.ARGB_8888 && !bitmap.hasAlpha()) bitmap
            else Bitmap.createBitmap(bitmap.width, bitmap.height, Bitmap.Config.ARGB_8888).also {
                it.eraseColor(Color.WHITE)
                Canvas(it).drawBitmap(bitmap, 0f, 0f, null)
            }
        try {
            val pixels = ByteBuffer.allocate(plain.rowBytes * plain.height)
            plain.copyPixelsToBuffer(pixels)
            return decodePixels(pixels.array(), plain.width, plain.height, plain.rowBytes)
        } finally { if (plain !== bitmap) plain.recycle() }
    }

    private fun code(reading: BaukodeReading) = TaoScannedCode(reading.text, baukode = true, mark = reading.mark)
}

/** Old QR codes, read for good, out of camera frames and pictures, with ZXing: nothing leaves the device to read them. */
internal object TaoQrDecoder {
    private val fastHints = mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE))
    private val thoroughHints = fastHints + (DecodeHintType.TRY_HARDER to true)
    /** A photo is scaled down to this before decoding; a QR code needs a few pixels a module, not a megapixel. */
    private const val PICTURE_SIDE = 1600

    /**
     * One camera frame's luminance — the Y plane of a YUV_420_888 image, `rowStride` bytes a row.
     * Light-on-dark codes are read too.
     */
    fun decodeLuminance(data: ByteArray, rowStride: Int, width: Int, height: Int): String? {
        val source = PlanarYUVLuminanceSource(data, rowStride, height, 0, 0, width, height, false)
        return decode(source, thorough = false)
    }

    fun decodeBitmap(bitmap: Bitmap): String? {
        val side = maxOf(bitmap.width, bitmap.height)
        val scaled = if (side > PICTURE_SIDE) Bitmap.createScaledBitmap(bitmap, bitmap.width * PICTURE_SIDE / side,
            bitmap.height * PICTURE_SIDE / side, true) else bitmap
        try {
            val pixels = IntArray(scaled.width * scaled.height)
            scaled.getPixels(pixels, 0, scaled.width, 0, 0, scaled.width, scaled.height)
            return decode(RGBLuminanceSource(scaled.width, scaled.height, pixels), thorough = true)
        } finally { if (scaled !== bitmap) scaled.recycle() }
    }

    internal fun decode(source: LuminanceSource, thorough: Boolean): String? {
        val reader = QRCodeReader()
        val hints = if (thorough) thoroughHints else fastHints
        for (candidate in listOf(source, source.invert())) {
            val binarizers = if (thorough) listOf(HybridBinarizer(candidate), GlobalHistogramBinarizer(candidate)) else listOf(HybridBinarizer(candidate))
            for (binarizer in binarizers) {
                try {
                    return reader.decode(BinaryBitmap(binarizer), hints).text.takeIf(String::isNotEmpty)
                } catch (_: ReaderException) {
                } finally { reader.reset() }
            }
        }
        return null
    }
}
