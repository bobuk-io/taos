package team.oranges.tao

import android.graphics.Bitmap
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.common.BitMatrix
import com.google.zxing.qrcode.QRCodeWriter
import team.oranges.tao.core.BaukodeFailure
import team.oranges.tao.core.BaukodeFigure
import team.oranges.tao.core.BaukodeShape
import team.oranges.tao.core.baukodeRaster
import team.oranges.tao.core.baukodeServerMark
import team.oranges.tao.core.baukodeStyle
import team.oranges.tao.core.baukodeWrite
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/**
 * What a code to be scanned is drawn from (docs/protocol.md "Baukode"). `mark` is the [taoServerMark] of a
 * contact's server; other kinds do not keep one.
 */
internal data class TaoCodeContent(val text: String, val mark: UByte? = null) {
    /** Null for what stays a QR code: the v1 transfer link, and any text the writer refuses. */
    fun figure(): BaukodeFigure? {
        if (text.startsWith("taos://transfer-account", ignoreCase = true)) return null
        return try { baukodeWrite(text, mark = mark) } catch (_: BaukodeFailure) { null }
    }

    /** A PNG to hand on, its longer side about `pixels`; the QR code where there is no figure. */
    fun png(pixels: Int = 1080): ByteArray {
        val bitmap = if (figure() == null) taoQrBitmap(text) else baukodeRaster(text, pixels, mark = mark).let { raster ->
            Bitmap.createBitmap(raster.width, raster.height, Bitmap.Config.ARGB_8888).apply { copyPixelsFromBuffer(ByteBuffer.wrap(raster.rgba)) }
        }
        return try {
            ByteArrayOutputStream().use { out -> check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)); out.toByteArray() }
        } finally { bitmap.recycle() }
    }

    companion object {
        private val CODE = Regex("[A-Za-z0-9_-]{16}")

        /** An account's own contact code: the short link and its server's mark, whatever form the server's link has. */
        fun contact(link: String, serverUrl: String): TaoCodeContent {
            val code = taoContactBundleCode(link)
            return TaoCodeContent(if (code.matches(CODE)) "taos://contact-bundle/$code" else link, taoServerMark(serverUrl))
        }
    }
}

/** Which server a contact's Baukode is for: a hint of one byte (docs/protocol.md "Baukode", "The server mark"). */
internal fun taoServerMark(serverUrl: String): UByte = baukodeServerMark(TaoServerAddress.normalize(serverUrl, allowLocalHttp = true) ?: serverUrl)

/**
 * A code for another device's camera, up to `side` wide: the Baukode, else the QR code. Its colours and its
 * light field are its own, in both appearances and in every theme.
 */
@Composable
internal fun TaoCode(content: TaoCodeContent, side: Dp, label: String) {
    val figure = remember(content) { content.figure() }
    val shape = Modifier.widthIn(max = side).fillMaxWidth()
        .aspectRatio(if (figure == null) 1f else (figure.width + 2f) / (figure.height + 2f))
        .clip(RoundedCornerShape(12.dp))
        .semantics { contentDescription = label; role = Role.Image }
    if (figure == null) TaoQrCode(content.text, shape) else TaoBaukode(figure, shape)
}

/** A dialog with a dense code in it is as wide as the screen lets it: the platform's own width leaves a narrow phone 230 dp. */
internal val taoCodeDialogProperties = DialogProperties(usePlatformDefaultWidth = false)
internal val taoCodeDialogModifier = Modifier.padding(horizontal = 16.dp)

/** The figure as shapes (`Baukode/README.md` "Figure"), crisp at any size. */
@Composable
private fun TaoBaukode(figure: BaukodeFigure, modifier: Modifier) {
    val style = remember { baukodeStyle() }
    Spacer(modifier.drawWithCache {
        val palette = style.palette.map(::Color)
        val black = palette.first()
        val cream = palette.last()
        val margin = (style.frame + style.field).toFloat()
        val cell = size.width / (figure.width + 2 * margin)
        val radius = style.circleRadius.toFloat() * cell
        // One path a colour, then one for all the lines: an edge two cells share is drawn once, over both.
        val inks = palette.map { Path() }
        val dots = palette.map { Path() }
        val lines = Path()
        fun at(column: Float, row: Float) = Offset((margin + column) * cell, (margin + row) * cell)
        fun Path.line(from: Offset, to: Offset) { moveTo(from.x, from.y); lineTo(to.x, to.y) }
        figure.cells.forEachIndexed { index, one ->
            val column = (index % figure.width).toFloat()
            val row = (index / figure.width).toFloat()
            val ink = inks[one.color]
            val middle = at(column + 0.5f, row + 0.5f)
            when (one.shape) {
                BaukodeShape.SQUARE, BaukodeShape.REFERENCE -> {
                    ink.addRect(Rect(at(column, row), at(column + 1, row + 1)))
                    if (one.shape == BaukodeShape.REFERENCE)
                        dots[if (one.color == palette.lastIndex) 0 else palette.lastIndex].addOval(Rect(middle, style.dotRadius.toFloat() * cell))
                }
                BaukodeShape.CIRCLE -> Rect(middle, radius).let { ink.addOval(it); lines.addOval(it) }
                BaukodeShape.TRIANGLE -> {
                    // The corners clockwise from the top left: the right angle and its two neighbours.
                    val corners = listOf(at(column, row), at(column + 1, row), at(column + 1, row + 1), at(column, row + 1))
                    val before = corners[(one.corner + 3) % 4]
                    val after = corners[(one.corner + 1) % 4]
                    val angle = corners[one.corner]
                    ink.moveTo(before.x, before.y); ink.lineTo(angle.x, angle.y); ink.lineTo(after.x, after.y); ink.close()
                    lines.line(before, after)
                }
            }
        }
        for (column in 0..figure.width) lines.line(at(column.toFloat(), 0f), at(column.toFloat(), figure.height.toFloat()))
        for (row in 0..figure.height) lines.line(at(0f, row.toFloat()), at(figure.width.toFloat(), row.toFloat()))
        val frame = style.frame.toFloat()
        val frameFrom = at(-frame / 2, -frame / 2)
        val frameTo = at(figure.width + frame / 2, figure.height + frame / 2)
        onDrawBehind {
            drawRect(cream)
            inks.forEachIndexed { color, path -> drawPath(path, palette[color]) }
            dots.forEachIndexed { color, path -> drawPath(path, palette[color]) }
            drawPath(lines, black, style = Stroke(style.line.toFloat() * cell))
            drawRect(black, frameFrom, Size(frameTo.x - frameFrom.x, frameTo.y - frameFrom.y), style = Stroke(frame * cell))
        }
    })
}

// MARK: The QR code, for what does not fit into a Baukode

private fun taoQrMatrix(content: String): BitMatrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, 0, 0, mapOf(EncodeHintType.MARGIN to 2))

/** Black on white, with its quiet zone. */
@Composable
private fun TaoQrCode(content: String, modifier: Modifier) {
    val matrix = remember(content) { taoQrMatrix(content) }
    Canvas(modifier.background(Color.White)) {
        val cell = size.width / matrix.width
        for (y in 0 until matrix.height) for (x in 0 until matrix.width) {
            if (matrix[x, y]) drawRect(Color.Black, topLeft = Offset(x * cell, y * cell), size = Size(cell + 0.5f, cell + 0.5f))
        }
    }
}

private fun taoQrBitmap(content: String, modulePx: Int = 16): Bitmap {
    val matrix = taoQrMatrix(content)
    val width = matrix.width * modulePx
    val height = matrix.height * modulePx
    val pixels = IntArray(width * height) {
        if (matrix[it % width / modulePx, it / width / modulePx]) android.graphics.Color.BLACK else android.graphics.Color.WHITE
    }
    return Bitmap.createBitmap(pixels, width, height, Bitmap.Config.ARGB_8888)
}
