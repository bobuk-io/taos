package team.oranges.tao

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapShader
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import androidx.compose.ui.graphics.asAndroidPath
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.VectorPath
import androidx.compose.ui.graphics.vector.toPath

/**
 * A chat's or an author's face as a bitmap, for the notifications: what [TaoAvatar] draws on screen —
 * the picture, else the initials on the contact's gradient, a group's glyph, the word "we" — in the
 * same shapes: people round, bots rounded squares.
 */
internal object TaoNotificationFace {
    /** The large icon's 64 dp on a 3x screen. */
    const val SIDE = 192

    /** We's own accent, the one of the notifications themselves. */
    private const val ACCENT = 0xFF234B3A.toInt()

    fun of(context: Context, contact: TaoContact, side: Int = SIDE): Bitmap {
        val face = Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(face)
        val size = side.toFloat()
        val radius = if (contact.isBot) size * 0.28f else size / 2
        fun fill(paint: Paint) = canvas.drawRoundRect(RectF(0f, 0f, size, size), radius, radius, paint)
        val picture = contact.avatar?.let { decode(it, side) }
        when {
            contact.kind == "system" || contact.kind == TaoWe.KIND -> {
                fill(Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ACCENT })
                if (contact.kind == TaoWe.KIND) canvas.word("we", size, 0.4f) else canvas.glyph(TaoIcons.Bookmark, size, 0.5f)
            }
            picture != null -> fill(Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply {
                // The middle square of the picture, as wide as the face.
                val scale = size / minOf(picture.width, picture.height)
                shader = BitmapShader(picture, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP).apply {
                    setLocalMatrix(Matrix().apply {
                        setScale(scale, scale)
                        postTranslate((size - picture.width * scale) / 2, (size - picture.height * scale) / 2)
                    })
                }
            })
            else -> {
                val (start, end) = TaoAvatarGradients[taoAvatarGradientIndex(contact.accountId)]
                fill(Paint(Paint.ANTI_ALIAS_FLAG).apply { shader = LinearGradient(0f, 0f, size, size, start.toArgb(), end.toArgb(), Shader.TileMode.CLAMP) })
                if (contact.kind == TaoGroups.KIND) canvas.glyph(TaoIcons.Group, size, 0.55f)
                else canvas.word(taoInitials(contact.displayName, contact.accountId), size, 0.38f)
            }
        }
        return face
    }

    /** Decoded no larger than needed: at least `side` px on the shorter edge, so the crop stays sharp. */
    private fun decode(avatar: TaoAttachment, side: Int): Bitmap? = try {
        val bytes = TaoBlobCrypto.decode(avatar.data)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        val sample = generateSequence(1) { it * 2 }.takeWhile { minOf(bounds.outWidth, bounds.outHeight) / it >= side }.lastOrNull() ?: 1
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
    } catch (_: Exception) {
        null
    }

    private fun Canvas.word(text: String, size: Float, share: Float) {
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = android.graphics.Color.WHITE
            textSize = size * share
            textAlign = Paint.Align.CENTER
            typeface = Typeface.DEFAULT_BOLD
        }
        drawText(text, size / 2, size / 2 - (paint.ascent() + paint.descent()) / 2, paint)
    }

    private fun Canvas.glyph(icon: ImageVector, size: Float, share: Float) {
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE }
        save()
        translate(size * (1 - share) / 2, size * (1 - share) / 2)
        scale(size * share / icon.viewportWidth, size * share / icon.viewportHeight)
        for (node in icon.root) if (node is VectorPath) drawPath(node.pathData.toPath().asAndroidPath(), paint)
        restore()
    }
}
