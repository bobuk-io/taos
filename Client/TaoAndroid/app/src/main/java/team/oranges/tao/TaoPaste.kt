package team.oranges.tao

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.util.Date

/*
 * Pasting photos and videos into a composer, and the names they go onto the clipboard under
 * (docs/client.md "Copy and paste of photos and videos"). Android's clipboard has no "first type":
 * a clip is a list of items, each with text, a uri or both, and its description lists the types of
 * them all. So each item is judged on its own: one whose uri is a photo or a video joins the tray,
 * and whatever else the clip holds stays with the text field.
 */

internal enum class TaoPastedKind { IMAGE, VIDEO }

/** One item of a clip that is a photo or a video, and its type as far as anyone says. */
internal data class TaoPastedItem(val uri: Uri, val kind: TaoPastedKind, val mimeType: String?)

/** `IMAGE/PNG; x=y` as `image/png`, and `image/jpg`, which some apps say, as what it is. */
private fun taoBareType(type: String): String =
    type.substringBefore(';').trim().lowercase().let { if (it == "image/jpg") "image/jpeg" else it }

private fun taoKindOfType(bareType: String): TaoPastedKind? = when (bareType.substringBefore('/')) {
    "image" -> TaoPastedKind.IMAGE
    "video" -> TaoPastedKind.VIDEO
    else -> null
}

/**
 * What one clip item with a uri is, or null when it stays with the text field. Its provider's word
 * decides: a clip of an image and a PDF gives the image only. A provider that says nothing, or only
 * "some bytes", leaves it to the clip's description, if that names one kind of media.
 *
 * Only a `content` uri is taken. This app reads what it pastes under its own identity, so a `file`
 * uri put on the clipboard by another app could otherwise stage this app's private files.
 */
internal fun taoPastedKind(scheme: String?, itemType: String?, clipTypes: List<String>): TaoPastedKind? {
    if (scheme != "content") return null
    val own = itemType?.let(::taoBareType)?.takeUnless { it.isEmpty() || it == "application/octet-stream" }
    if (own != null) return taoKindOfType(own)
    return clipTypes.mapNotNull { taoKindOfType(taoBareType(it)) }.distinct().singleOrNull()
}

/** The type an item of `kind` goes as: its own, else the first of that kind the clip names. A wildcard says nothing. */
internal fun taoPastedType(kind: TaoPastedKind, itemType: String?, clipTypes: List<String>): String? =
    (listOfNotNull(itemType) + clipTypes).map(::taoBareType).firstOrNull { taoKindOfType(it) == kind && !it.endsWith("/*") }

/** What a paste brings to a tray with `room` left: the first items, in order, and how many are refused. */
internal data class TaoPastePlan<T>(val taken: List<T>, val refused: Int)

internal fun <T> taoPastePlan(items: List<T>, room: Int): TaoPastePlan<T> {
    val taken = items.take(room.coerceAtLeast(0))
    return TaoPastePlan(taken, items.size - taken.size)
}

/**
 * The extension of a format every client sends as it is, which keeps its bytes (a GIF stays
 * animated). Null for any other format, which becomes PNG, and for a type nobody said.
 */
internal fun taoKeptImageExtension(mimeType: String?): String? = when (mimeType) {
    "image/png" -> "png"
    "image/jpeg" -> "jpg"
    "image/gif" -> "gif"
    "image/heic" -> "heic"
    "image/heif" -> "heif"
    "image/webp" -> "webp"
    else -> null
}

/** `pasted-image-20261024-153000.png`. The items of one paste share a stamp, so the later ones are numbered. */
internal fun taoPastedName(stem: String, stamp: String, index: Int, extension: String): String =
    if (index == 0) "$stem-$stamp.$extension" else "$stem-$stamp-${index + 1}.$extension"

/** A pasted video's name: the one its provider gives, without any path, else one of our own. */
internal fun taoPastedVideoName(displayName: String?, stamp: String, index: Int, extension: String): String =
    displayName?.substringAfterLast('/')?.substringAfterLast('\\')?.trim()?.takeUnless { it.isEmpty() || it == "." || it == ".." }
        ?: taoPastedName("pasted-video", stamp, index, extension)

/**
 * The name a file goes onto the clipboard under. FileProvider answers "what type is this?" from
 * the extension alone, so a name that hides the file's kind would paste as nothing, here and
 * elsewhere: an extension of the wrong kind or none gets the type's own after it. The extension is
 * lowered, since Android before 11 looks it up as it is written.
 */
internal fun taoClipFilename(filename: String, mimeType: String, typeOfExtension: (String) -> String?, extensionOfType: (String) -> String?): String {
    val extension = filename.substringAfterLast('.', "").lowercase()
    val kind = mimeType.substringBefore('/').lowercase()
    if (extension.isNotEmpty() && typeOfExtension(extension)?.substringBefore('/') == kind) return filename.substringBeforeLast('.') + "." + extension
    return extensionOfType(taoBareType(mimeType))?.let { "$filename.$it" } ?: filename
}

/** The photo or video a clip item with `uri` is, by the rules above. A provider that fails to answer has not said. */
internal fun taoPastedItem(context: Context, uri: Uri?, clipTypes: List<String>): TaoPastedItem? {
    if (uri == null) return null
    val itemType = if (uri.scheme == "content") runCatching { context.contentResolver.getType(uri) }.getOrNull() else null
    val kind = taoPastedKind(uri.scheme, itemType, clipTypes) ?: return null
    return TaoPastedItem(uri, kind, taoPastedType(kind, itemType, clipTypes))
}

/**
 * The staged file made of a pasted item, its bytes copied out on the spot, off the main thread: the
 * paste's read grant does not outlast it. `index` is its place among what was taken from the clip,
 * `now` the moment of the paste.
 */
internal suspend fun taoPreparePasted(context: Context, item: TaoPastedItem, index: Int, now: Date): TaoPickedFile = withContext(Dispatchers.IO) {
    when (item.kind) {
        TaoPastedKind.IMAGE -> TaoCameraPhotos.preparePasted(context, item.uri, item.mimeType, now, index)
        TaoPastedKind.VIDEO -> {
            val type = item.mimeType ?: "video/mp4"
            val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(type)?.takeIf(String::isNotEmpty) ?: "mp4"
            val displayName = runCatching {
                context.contentResolver.query(item.uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else null
                }
            }.getOrNull()
            val filename = taoPastedVideoName(displayName, taoFileTimestamp(now), index, extension)
            TaoCameraPhotos.preparePastedVideo(context, item.uri, type, filename, extension) { ensureActive() }
        }
    }
}
