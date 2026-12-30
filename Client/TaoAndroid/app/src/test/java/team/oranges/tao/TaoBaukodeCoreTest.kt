package team.oranges.tao

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import team.oranges.tao.core.BaukodeKind
import team.oranges.tao.core.BaukodePlane
import team.oranges.tao.core.BaukodeRaster
import team.oranges.tao.core.baukodeRaster
import java.io.File

/** Baukodes with tao-core itself: what the app draws is what it reads (docs/protocol.md "Baukode"). */
class TaoBaukodeCoreTest {
    private val server = "https://chat.example.org"
    private val contact = "taos://contact-bundle/AbCdEfGhIjKlMnOp"
    private val transfer = "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=bA0hE2qB-Q5JPyI1NwLQhQ" +
        "&s=eZtNQplGtXGglmYdTo8B7iDofdBRYEWm2GljkUzDX2k&k=Vnmhi86ChYRbeJubWXQTHQlnT28-T54Oc9Cti5dRzoY"
    private val safety = TaoKeyPinning.link("7" + "a".repeat(42), "5" + "Z".repeat(42), "0123456789".repeat(6))

    // MARK: What is drawn

    @Test fun aContactCodeIsTheShortLinkWithItsServersMark() {
        for (link in listOf(contact, "$contact?server=https%3A%2F%2Fchat.example.org", "$server/v1/contact-bundles/AbCdEfGhIjKlMnOp"))
            assertEquals(link, TaoCodeContent(contact, taoServerMark(server)), TaoCodeContent.contact(link, "$server/"))
        val figure = TaoCodeContent.contact(contact, server).figure()!!
        assertEquals(listOf(9, 9, 81), listOf(figure.width, figure.height, figure.cells.size))
        assertEquals(BaukodeKind.CONTACT, figure.kind)
        // A code of another shape is carried as it came.
        assertEquals("taos://contact-bundle/short", TaoCodeContent.contact("taos://contact-bundle/short", server).text)
    }

    @Test fun aTransferAndASafetyCodeHaveTheirSizes() {
        TaoCodeContent(transfer).figure()!!.let { assertEquals(listOf(BaukodeKind.TRANSFER, 20, 20), listOf(it.kind, it.width, it.height)) }
        TaoCodeContent(safety).figure()!!.let { assertEquals(listOf(BaukodeKind.SAFETY, 19, 19), listOf(it.kind, it.width, it.height)) }
    }

    @Test fun whatDoesNotFitStaysAQrCode() {
        assertNull(TaoCodeContent("taos://transfer-account?payload=" + "A".repeat(600)).figure())
        assertNull("the v1 link, whatever its length", TaoCodeContent("taos://transfer-account?payload=AAAA").figure())
        assertNull(TaoCodeContent("Ж".repeat(200)).figure())
        assertNull(TaoCodeContent("a\u0000b").figure())
    }

    // MARK: What is read

    @Test fun aDrawnCodeIsReadBack() {
        val raster = baukodeRaster(contact, 330, mark = taoServerMark(server))
        assertEquals(TaoScannedCode(contact, baukode = true, mark = taoServerMark(server)),
            TaoBaukodeDecoder.decodePixels(raster.rgba, raster.width, raster.height, raster.width * 4))
        for (link in listOf(transfer, safety)) baukodeRaster(link, 500).let {
            assertEquals(TaoScannedCode(link, baukode = true), TaoBaukodeDecoder.decodePixels(it.rgba, it.width, it.height, it.width * 4))
        }
    }

    /** As a camera gives it: padded rows, U and V interleaved, the last row of each plane cut short. */
    @Test fun aCameraFrameReadsBothKindsOfCode() {
        val frames = TaoFrameReader()
        val (y, u, v) = yuv(baukodeRaster(transfer, 600), 1280, 720)
        // Without a budget's worth of time a busy build machine may miss a frame; a camera sends another.
        val read = (1..5).firstNotNullOfOrNull { frames.read(1280, 720, y, u, v) }
        assertEquals(TaoScannedCode(transfer, baukode = true), read)

        val matrix = QRCodeWriter().encode(contact, BarcodeFormat.QR_CODE, 600, 600, mapOf(EncodeHintType.MARGIN to 4))
        val qr = BaukodeRaster(600, 600, ByteArray(600 * 600 * 4) { if (it % 4 == 3 || !matrix[it / 4 % 600, it / 4 / 600]) -1 else 0 })
        val (qrY, qrU, qrV) = yuv(qr, 1280, 720)
        assertEquals(TaoScannedCode(contact), frames.read(1280, 720, qrY, qrU, qrV))

        val grey = BaukodeRaster(16, 16, ByteArray(16 * 16 * 4) { 127 })
        val (noY, noU, noV) = yuv(grey, 1280, 720)
        assertNull(frames.read(1280, 720, noY, noU, noV))
    }

    /** BT.601, full range, in the middle of a light grey frame. */
    private fun yuv(code: BaukodeRaster, width: Int, height: Int): Triple<BaukodePlane, BaukodePlane, BaukodePlane> {
        val stride = width + 32
        val left = (width - code.width) / 2
        val top = (height - code.height) / 2
        fun rgb(x: Int, y: Int): IntArray {
            if (x - left !in 0 until code.width || y - top !in 0 until code.height) return intArrayOf(200, 200, 200)
            val at = ((y - top) * code.width + x - left) * 4
            return IntArray(3) { code.rgba[at + it].toInt() and 0xff }
        }
        fun byte(value: Double) = value.toInt().coerceIn(0, 255).toByte()
        val luma = ByteArray(stride * (height - 1) + width)
        for (y in 0 until height) for (x in 0 until width) rgb(x, y).let { (r, g, b) -> luma[y * stride + x] = byte(0.299 * r + 0.587 * g + 0.114 * b) }
        fun chroma(r: Double, g: Double, b: Double) = ByteArray(stride * (height / 2 - 1) + width - 1).also { plane ->
            for (y in 0 until height / 2) for (x in 0 until width / 2) rgb(x * 2, y * 2).let { plane[y * stride + x * 2] = byte(128 + r * it[0] + g * it[1] + b * it[2]) }
        }
        return Triple(BaukodePlane(luma, stride, 1), BaukodePlane(chroma(-0.169, -0.331, 0.5), stride, 2), BaukodePlane(chroma(0.5, -0.419, -0.081), stride, 2))
    }

    @Test fun whatWasReadIsTakenAsAnyLink() {
        assertEquals(TaoQrPayload.Contact(contact), TaoScannedCode(contact, baukode = true, mark = 1u).payload())
        assertEquals(TaoQrPayload.Transfer(transfer), TaoScannedCode(transfer, baukode = true).payload())
        val invite = "taos://invite?server=https%3A%2F%2Fchat.example.org&code=I0n92P0oT5eM5D5Gon9V"
        assertEquals(TaoQrPayload.Invite(invite), TaoScannedCode(invite, baukode = true).payload())
        assertEquals(TaoQrPayload.Unsupported, TaoScannedCode("https://example.com/menu", baukode = true).payload())
        assertEquals(TaoQrPayload.Unsupported, TaoScannedCode(safety, baukode = true).payload())
        // A bare code is a contact in an old QR code only.
        assertEquals(TaoQrPayload.Unsupported, TaoScannedCode("AbCdEfGhIjKlMnOp", baukode = true).payload())
        assertEquals(TaoQrPayload.Contact("AbCdEfGhIjKlMnOp"), TaoScannedCode("AbCdEfGhIjKlMnOp").payload())
    }

    // MARK: The server mark

    @Test fun theMarkNamesTheAccountsOfItsServer() {
        val accounts = listOf(entry("primary", server), entry("other", "https://elsewhere.example"), entry("again", "$server/"))
        assertEquals(listOf("primary", "again"), taoSlotsWithMark(accounts, taoServerMark("HTTPS://Chat.Example.org")))
        assertEquals(listOf("other"), taoSlotsWithMark(accounts, taoServerMark("https://elsewhere.example")))
        assertEquals(emptyList<String>(), taoSlotsWithMark(accounts, taoServerMark("https://third.example")))
        val vectors = JSONObject(File("../../../Baukode/shared/baukode_vectors.json").readText()).getJSONArray("marks")
        for (index in 0 until vectors.length()) vectors.getJSONObject(index).let {
            assertEquals(it.getString("origin"), it.getInt("mark"), taoServerMark(it.getString("origin")).toInt())
        }
    }

    private fun entry(slot: String, serverUrl: String) = TaoAccountEntry(slot, serverUrl, "account-$slot", "device-$slot", "tag-$slot", 0)

    // MARK: The shared pictures

    /** The unit tests run on a Java with ImageIO, which the Android classes they compile against do not have. */
    private fun picture(file: File): BaukodeRaster {
        val image = Class.forName("javax.imageio.ImageIO").getMethod("read", File::class.java).invoke(null, file)!!
        val type = image.javaClass
        val width = type.getMethod("getWidth").invoke(image) as Int
        val height = type.getMethod("getHeight").invoke(image) as Int
        val int = Int::class.javaPrimitiveType
        val argb = type.getMethod("getRGB", int, int, int, int, IntArray::class.java, int, int).invoke(image, 0, 0, width, height, null, 0, width) as IntArray
        return BaukodeRaster(width, height, ByteArray(width * height * 4) { (argb[it / 4] shr intArrayOf(16, 8, 0, 24)[it % 4]).toByte() })
    }

    @Test fun theSharedPicturesRead() {
        val folder = File("../../../Baukode/shared/baukode_pictures")
        val expected = JSONArray(File(folder, "expected.json").readText()).let { all -> (0 until all.length()).map(all::getJSONObject) }
        for (prefix in listOf("01", "03", "05", "07", "12", "17", "20", "23", "31")) {
            val case = expected.first { it.getString("file").startsWith(prefix) }
            val image = picture(File(folder, case.getString("file")))
            val read = TaoBaukodeDecoder.decodePixels(image.rgba, image.width, image.height, image.width * 4)
            if (case.isNull("text")) { assertNull(case.getString("file"), read); continue }
            assertNotNull(case.getString("file"), read)
            assertEquals(case.getString("text"), read!!.text)
            assertEquals(if (case.isNull("mark")) null else case.getInt("mark"), read.mark?.toInt())
        }
    }
}
