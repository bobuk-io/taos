package team.oranges.tao

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.util.Base64

class TaoQrTest {
    @Test fun transferLinksAndPayloadsAreTransfers() {
        val link = "taos://transfer-account?payload=eyJ2ZXJzaW9uIjoidjEifQ"
        assertEquals(TaoQrPayload.Transfer(link), TaoQrPayload.parse("  $link\n"))
        val bare = Base64.getUrlEncoder().withoutPadding().encodeToString("""{"version":"v1","kind":"tao-account-transfer","account_id":"x"}""".toByteArray())
        assertEquals(TaoQrPayload.Transfer(bare), TaoQrPayload.parse(bare))
    }

    @Test fun oldKeyExportsAreRecognised() {
        assertEquals(TaoQrPayload.KeyExport, TaoQrPayload.parse("taos://key-export?payload=abc"))
        val bare = Base64.getUrlEncoder().withoutPadding().encodeToString("""{"version":"v1","kind":"tao-silence-key-export"}""".toByteArray())
        assertEquals(TaoQrPayload.KeyExport, TaoQrPayload.parse(bare))
    }

    @Test fun contactLinksCodesAndAccountIdsAreContacts() {
        for (value in listOf(
            "taos://contact-bundle/AbCdEfGhIjKlMnOp",
            "TAOS://bundle/AbCdEfGhIjKlMnOp",
            "https://chat.example.org/contact-bundle/AbCdEfGhIjKlMnOp",
            "https://chat.example.org/v1/contact-bundles/AbCdEfGhIjKlMnOp",
            "https://chat.example.org/add?code=AbCdEfGhIjKlMnOp",
            "AbCdEf-hIjKl_nOp",
            "4f8RQxXyZabcdefghijkLMNOPqrstuvwxyz0123456"
        )) assertEquals(value, TaoQrPayload.Contact(value), TaoQrPayload.parse(value))
    }

    @Test fun otherCodesAreNotTao() {
        for (value in listOf("", "https://example.com/menu", "WIFI:S:Home;T:WPA;P:secret;;", "hello world", "taos://unknown/1", "mailto:a@b.c"))
            assertEquals(value, TaoQrPayload.Unsupported, TaoQrPayload.parse(value))
    }

    /** A frame as the camera hands it: the Y plane, each row padded to `rowStride`. */
    private fun frame(text: String, size: Int, rowStride: Int, inverted: Boolean = false): ByteArray {
        val matrix = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, size, size, mapOf(EncodeHintType.MARGIN to 4))
        val data = ByteArray(rowStride * size) { 0x55 }
        for (y in 0 until size) for (x in 0 until size) {
            val dark = matrix[x, y] != inverted
            data[y * rowStride + x] = if (dark) 16 else 235.toByte()
        }
        return data
    }

    @Test fun framesWithPaddedRowsDecode() {
        val link = "taos://contact-bundle/AbCdEfGhIjKlMnOp"
        assertEquals(link, TaoQrDecoder.decodeLuminance(frame(link, 480, rowStride = 512), 512, 480, 480))
    }

    @Test fun denseTransferCodesDecode() {
        val link = "taos://transfer-account?payload=" + "A".repeat(600)
        assertEquals(link, TaoQrDecoder.decodeLuminance(frame(link, 720, rowStride = 768), 768, 720, 720))
    }

    @Test fun lightOnDarkCodesDecode() {
        val link = "taos://contact-bundle/AbCdEfGhIjKlMnOp"
        assertEquals(link, TaoQrDecoder.decodeLuminance(frame(link, 480, rowStride = 480, inverted = true), 480, 480, 480))
    }

    @Test fun aFrameWithoutACodeReadsNothing() {
        val noise = ByteArray(320 * 240) { (it * 31 % 256).toByte() }
        assertNull(TaoQrDecoder.decodeLuminance(noise, 320, 320, 240))
    }
}
