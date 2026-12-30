package team.oranges.tao

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.util.Date

/*
 * Sharing into Tao (docs/client.md "Sharing into TaoS"): another app's Share sheet hands MainActivity
 * ACTION_SEND or ACTION_SEND_MULTIPLE. What it shares is copied out at once — the read grant lasts
 * no longer than the activity that got it — then the person picks a chat, and that chat opens with
 * the files in its tray and the text in its field. Nothing leaves the phone until Send.
 */

/**
 * A share waiting for a chat (`target` null, unless one was picked in the share sheet), then for that chat's screen to take it into its
 * composer. `refused` files did not fit one message; `failed` ones could not be read.
 */
internal data class TaoIncomingShare(
    val id: Long,
    val files: List<TaoPickedFile>,
    val text: String?,
    val refused: Int = 0,
    val failed: Int = 0,
    val target: String? = null
)

/** What a share intent carries: its streams, in order, and its text. */
internal data class TaoShareIntent(val uris: List<Uri>, val text: String?)

/** The streams and text of an ACTION_SEND / ACTION_SEND_MULTIPLE intent; null for any other intent or an empty share. */
internal fun taoShareIntent(intent: Intent): TaoShareIntent? {
    val action = intent.action
    if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return null
    val uris = buildList {
        if (action == Intent.ACTION_SEND) taoStreamExtra(intent)?.let(::add) else taoStreamsExtra(intent)?.let(::addAll)
        // Some apps put the streams only in the clip, which is where the read grant travels anyway.
        if (isEmpty()) intent.clipData?.let { clip -> for (index in 0 until clip.itemCount) clip.getItemAt(index).uri?.let(::add) }
    }.distinct()
    val text = taoShareText(intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString(), intent.getStringExtra(Intent.EXTRA_SUBJECT))
    if (uris.isEmpty() && text == null) return null
    return TaoShareIntent(uris, text)
}

@Suppress("DEPRECATION")
private fun taoStreamExtra(intent: Intent): Uri? =
    if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java) else intent.getParcelableExtra(Intent.EXTRA_STREAM)

@Suppress("DEPRECATION")
private fun taoStreamsExtra(intent: Intent): List<Uri>? =
    if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
    else intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)

/** The text a share brings: its own, else its subject (a browser shares a page's title and address that way); blank is none. */
internal fun taoShareText(text: String?, subject: String?): String? =
    text?.trim()?.takeIf(String::isNotEmpty) ?: subject?.trim()?.takeIf(String::isNotEmpty)

/**
 * Whether a shared stream may be read. Only a `content` uri of another app's provider: this app
 * reads what is shared under its own identity, so a `file` uri, or one of this app's own providers,
 * could otherwise stage its private files — its keys among them — into a message.
 */
internal fun taoShareAccepts(scheme: String?, providerPackage: String?, ownPackage: String): Boolean =
    scheme == "content" && providerPackage != ownPackage

/**
 * The name a shared file goes under: its own without any path — with `extension` in place of its
 * own when its bytes changed format — else `fallback`.
 */
internal fun taoSharedName(displayName: String?, fallback: String, extension: String? = null): String {
    val own = displayName?.substringAfterLast('/')?.substringAfterLast('\\')?.trim()?.takeUnless { it.isEmpty() || it == "." || it == ".." }
        ?: return fallback
    if (extension == null || own.substringAfterLast('.', "").equals(extension, ignoreCase = true)) return own
    val base = own.substringBeforeLast('.').ifEmpty { own }
    return "$base.$extension"
}

/** An extension fit to end the name of a file of ours: one to ten letters or digits. */
internal fun taoSafeExtension(extension: String): Boolean = extension.length in 1..10 && extension.all { it in 'a'..'z' || it in '0'..'9' }

/**
 * The staged file made of one shared stream, its bytes copied out on the spot, off the main
 * thread. A photo or a video is prepared as a pasted one is (TaoPaste); anything else goes as the
 * file it is. Throws for a stream that may not or cannot be read.
 */
internal suspend fun taoPrepareShared(context: Context, uri: Uri, index: Int, now: Date): TaoPickedFile = withContext(Dispatchers.IO) {
    val provider = uri.authority?.let { runCatching { context.packageManager.resolveContentProvider(it, 0)?.packageName }.getOrNull() }
    require(taoShareAccepts(uri.scheme, provider, context.packageName)) { "This item cannot be shared to TaoS." }
    val resolver = context.contentResolver
    val displayName = runCatching {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
    }.getOrNull()
    // Only ever letters and digits: it names our own copy of the file, so nothing of a path may come with it.
    val extensionOfName = displayName?.substringAfterLast('.', "")?.lowercase()?.takeIf(::taoSafeExtension)
    val type = (runCatching { resolver.getType(uri) }.getOrNull()?.substringBefore(';')?.trim()?.lowercase()
        ?.takeUnless { it.isEmpty() || it == "application/octet-stream" || it.endsWith("/*") }
        ?: extensionOfName?.let { MimeTypeMap.getSingleton().getMimeTypeFromExtension(it) })
        ?.let { if (it == "image/jpg") "image/jpeg" else it }
    val stamp = taoFileTimestamp(now)
    when (type?.substringBefore('/')) {
        "image" -> TaoCameraPhotos.preparePasted(context, uri, type, now, index).let { prepared ->
            val extension = prepared.filename.substringAfterLast('.')
            prepared.copy(filename = taoSharedName(displayName, taoPastedName("shared-image", stamp, index, extension), extension))
        }
        "video" -> {
            val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(type)?.takeIf(::taoSafeExtension) ?: extensionOfName ?: "mp4"
            TaoCameraPhotos.preparePastedVideo(context, uri, type, taoSharedName(displayName, taoPastedName("shared-video", stamp, index, extension)),
                extension) { ensureActive() }
        }
        else -> {
            val mimeType = type ?: "application/octet-stream"
            val extension = extensionOfName ?: MimeTypeMap.getSingleton().getExtensionFromMimeType(mimeType)?.takeIf(::taoSafeExtension) ?: "bin"
            TaoCameraPhotos.prepareSharedFile(context, uri, taoSharedName(displayName, taoPastedName("shared-file", stamp, index, extension)),
                mimeType, extension) { ensureActive() }
        }
    }
}

/** The kinds a share's files come in, for its line in the picker. */
internal enum class TaoShareKind { PHOTOS, VIDEOS, ONE_FILE, FILES }

internal fun taoShareKind(mimeTypes: List<String>): TaoShareKind? = when {
    mimeTypes.isEmpty() -> null
    mimeTypes.all { it.startsWith("image/") } -> TaoShareKind.PHOTOS
    mimeTypes.all { it.startsWith("video/") } -> TaoShareKind.VIDEOS
    mimeTypes.size == 1 -> TaoShareKind.ONE_FILE
    else -> TaoShareKind.FILES
}

/** The picker's line of what goes: "Photo", "3 photos", "report.pdf"… and the text below it. */
internal fun taoSharePreview(context: Context, share: TaoIncomingShare): String {
    val count = share.files.size
    val resources = context.resources
    val summary = when (taoShareKind(share.files.map { it.mimeType })) {
        null -> null
        TaoShareKind.PHOTOS -> if (count == 1) context.getString(R.string.preview_photo) else resources.getQuantityString(R.plurals.share_photos, count, count)
        TaoShareKind.VIDEOS -> if (count == 1) context.getString(R.string.preview_video) else resources.getQuantityString(R.plurals.share_videos, count, count)
        TaoShareKind.ONE_FILE -> share.files.single().filename
        TaoShareKind.FILES -> resources.getQuantityString(R.plurals.share_files, count, count)
    }
    return listOfNotNull(summary, share.text).joinToString("\n")
}
