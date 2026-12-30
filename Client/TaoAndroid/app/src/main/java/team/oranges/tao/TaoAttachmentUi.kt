package team.oranges.tao

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.text.format.Formatter
import android.webkit.MimeTypeMap
import androidx.annotation.RequiresApi
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.OutputStream
import java.util.UUID

/** A file in a composer's tray. `recording`: a voice note that could not be sent, kept for another try ([TaoKeptRecordings]). */
internal data class TaoPickedFile(val uri: Uri, val filename: String, val mimeType: String, val recording: Boolean = false)

/**
 * A file from the document or photo picker, staged. Its read grant is made to outlast the process
 * where the picker allows it: a staged file is kept with its composer (docs/client.md "Local State
 * That Is Per Chat"), and Android may stop the app while it waits. [TaoCameraPhotos.discard] gives it back.
 */
internal fun taoPickedFile(context: Context, uri: Uri): TaoPickedFile {
    runCatching { context.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
    val filename = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    } ?: "attachment.bin"
    return TaoPickedFile(uri, filename, context.contentResolver.getType(uri) ?: "application/octet-stream")
}

/** The kind a staged file goes as when it goes as it is: an image or a sound by its type, anything else a file. */
internal fun taoPickedKind(mimeType: String): String = mimeType.substringBefore('/').takeIf { it in setOf("image", "audio") } ?: "file"

/**
 * One file of a message on its way out (TaoRepository.sendFiles): its attachment but for the
 * bytes, which `read` gives once, when its turn to upload comes; `release` runs once the message
 * is queued or failed.
 */
internal class TaoOutgoingFile(val template: TaoAttachment, val read: suspend () -> ByteArray, val release: () -> Unit = {},
                               /**
                                * The file as a stream and its length when known, for an encrypted upload that reads it a part at a
                                * time (docs/protocol.md "Big files in parts"): a file of any size goes without being held whole.
                                */
                               val stream: (suspend () -> Pair<java.io.InputStream, Long?>)? = null) {
    companion object {
        /** A staged file as it is — a video that could not be prepared too. */
        fun picked(context: Context, file: TaoPickedFile) = TaoOutgoingFile(TaoAttachment(taoPickedKind(file.mimeType), file.filename, file.mimeType),
            { taoReadPickedFile(context.applicationContext, file) }, stream = { taoOpenPickedFile(context.applicationContext, file) })

        /** A kept voice note, opened when its turn comes. */
        fun recording(kept: TaoKeptRecordings, file: TaoPickedFile) = TaoOutgoingFile(TaoAttachment("audio", file.filename, file.mimeType),
            { withContext(Dispatchers.IO) { kept.read(file) } })

        /** A prepared video (TaoVideos.prepare) with its poster, length and size; its file is read when its turn comes and deleted after. */
        fun video(video: TaoPreparedVideo) = TaoOutgoingFile(video.attachment(), { withContext(Dispatchers.IO) { video.file.readBytes() } },
            { video.file.delete() }, stream = { withContext(Dispatchers.IO) { video.file.inputStream() to video.file.length() } })
    }
}

/** A staged file opened for reading, with its length when the provider tells it. */
internal suspend fun taoOpenPickedFile(context: Context, file: TaoPickedFile): Pair<java.io.InputStream, Long?> = withContext(Dispatchers.IO) {
    val size = if (file.uri.scheme == "file") file.uri.path?.let(::File)?.length()
        else runCatching {
            context.contentResolver.query(file.uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
                if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else null
            }
        }.getOrNull()
    val input = context.contentResolver.openInputStream(file.uri) ?: error("Could not read selected file. Choose it again.")
    input to size?.takeIf { it >= 0 }
}

internal suspend fun taoReadPickedFile(context: Context, file: TaoPickedFile): ByteArray = withContext(Dispatchers.IO) {
    context.contentResolver.openInputStream(file.uri)?.use { input ->
        val output = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            require(output.size().toLong() + count <= TaoBlobCrypto.MAX_ENCRYPTED_BYTES - 28) { "File exceeds 64 MiB encrypted limit" }
            output.write(buffer, 0, count)
        }
        output.toByteArray()
    } ?: error("Could not read selected file. Choose it again.")
}

/** App-private temporary plaintext is created only by an explicit Open action. */
internal suspend fun taoOpenAttachment(context: Context, repository: TaoRepository, message: TaoMessage, attachment: TaoAttachment) {
    if (attachment.blob?.parts != null) {
        // A file in parts goes to disk part by part, never whole in memory (docs/protocol.md "Big files in parts").
        val file = repository.attachmentOpenFile(message, attachment)
        val uri = taoContentUri(context, file)
        context.startActivity(Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, attachment.mimeType.ifBlank { "application/octet-stream" })
            clipData = ClipData.newRawUri("Attachment", uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        })
        return
    }
    taoOpenFile(context, repository.attachmentBytes(message, attachment), attachment.filename, attachment.mimeType)
}

/** Opens `bytes` with the app the system picks for their type; the array is wiped once written. */
internal suspend fun taoOpenFile(context: Context, bytes: ByteArray, filename: String, mimeType: String) {
    val uri = try { taoAttachmentOpenUri(context, bytes, filename) } finally { bytes.fill(0) }
    context.startActivity(Intent(Intent.ACTION_VIEW).apply {
        setDataAndType(uri, mimeType.ifBlank { "application/octet-stream" })
        clipData = ClipData.newRawUri("Attachment", uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    })
}

/**
 * What Share…, Copy Image and Save get from a message: its bytes, a name and a type. The bytes are wiped once used.
 * A file in parts comes as `onDisk` instead — already written to the open cache part by part — and empty `bytes`.
 */
internal class TaoSharedFile(val bytes: ByteArray, val filename: String, val mimeType: String, val onDisk: File? = null)

/** The file Share… hands on (docs/client-ui.md §4.14.1 item 10): a file or a video, else a voice note, else the image. */
internal fun taoShareAttachment(message: TaoMessage): TaoAttachment? =
    message.attachments.firstOrNull { it.kind != "audio" && !taoIsImage(it) }
        ?: message.attachments.firstOrNull { it.kind == "audio" } ?: message.attachments.firstOrNull(::taoIsImage)

internal suspend fun taoAttachmentFile(repository: TaoRepository, message: TaoMessage, attachment: TaoAttachment) =
    if (attachment.blob?.parts != null) TaoSharedFile(ByteArray(0), attachment.filename.ifBlank { "attachment.bin" }, attachment.mimeType,
        onDisk = repository.attachmentOpenFile(message, attachment))
    else TaoSharedFile(repository.attachmentBytes(message, attachment), attachment.filename.ifBlank { "attachment.bin" }, attachment.mimeType)

/** The bytes of the menu's image: the attachment, or a copy of the loaded inline image. */
internal suspend fun taoMenuImageFile(repository: TaoRepository, message: TaoMessage, image: TaoMenuImage): TaoSharedFile = when (image) {
    is TaoMenuImage.Attachment -> taoAttachmentFile(repository, message, image.attachment)
    is TaoMenuImage.Inline -> TaoInlineImages.load(image.image).let { TaoSharedFile(it.bytes.copyOf(), image.image.filename(it.mimeType), it.mimeType) }
}

/** The system share sheet with `file`, and an inline image's address beside it. */
internal suspend fun taoShareFile(context: Context, file: TaoSharedFile, link: String? = null) {
    val uri = file.onDisk?.let { taoContentUri(context, it) }
        ?: try { taoAttachmentOpenUri(context, file.bytes, file.filename) } finally { file.bytes.fill(0) }
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
        type = file.mimeType.ifBlank { "application/octet-stream" }
        putExtra(Intent.EXTRA_STREAM, uri)
        link?.let { putExtra(Intent.EXTRA_TEXT, it) }
        clipData = ClipData.newRawUri("Attachment", uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }, null))
}

/** Copy Image: the picture on the clipboard, as a uri other apps may read. */
internal suspend fun taoCopyImage(context: Context, file: TaoSharedFile) = taoCopyFiles(context, "Image", listOf(file)) { it }

/**
 * Copy Video and Copy Album (docs/client.md "Copy and paste of photos and videos"): the attachments
 * on the clipboard as one clip, in their order. What is still on the broker is fetched first.
 */
internal suspend fun taoCopyAttachments(context: Context, repository: TaoRepository, message: TaoMessage, attachments: List<TaoAttachment>, label: String) =
    taoCopyFiles(context, label, attachments) { taoAttachmentFile(repository, message, it) }

/**
 * `items` on the clipboard as uris other apps may read: one at a time, so that only one file's bytes
 * are in memory and they are wiped once written. It is all or nothing: a file that cannot be read
 * leaves the clipboard as it was and takes the ones written before it along.
 */
private suspend fun <T> taoCopyFiles(context: Context, label: String, items: List<T>, read: suspend (T) -> TaoSharedFile) {
    if (items.isEmpty()) return
    val types = MimeTypeMap.getSingleton()
    val written = mutableListOf<File>()
    try {
        for (item in items) {
            val file = read(item)
            val name = taoClipFilename(file.filename, file.mimeType, types::getMimeTypeFromExtension, types::getExtensionFromMimeType)
            val onDisk = file.onDisk
            if (onDisk != null) written += File(onDisk.parentFile, name.substringAfterLast('/')).takeIf { onDisk.name == it.name || onDisk.renameTo(it) } ?: onDisk
            else try { written += taoAttachmentOpenFile(context, file.bytes, name) } finally { file.bytes.fill(0) }
        }
        val resolver = context.contentResolver
        val uris = written.map { taoContentUri(context, it) }
        // addItem with the resolver, or the clip's description would name the first file's type only.
        val clip = ClipData.newUri(resolver, label, uris.first())
        uris.drop(1).forEach { clip.addItem(resolver, ClipData.Item(it)) }
        (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(clip)
    } catch (error: Throwable) {
        written.forEach { it.parentFile?.deleteRecursively() }
        throw error
    }
}

/** Save to Gallery with the bytes in hand ([taoSaveToGallery] below); they are wiped once written. */
@RequiresApi(Build.VERSION_CODES.Q)
internal suspend fun taoSaveToGallery(context: Context, file: TaoSharedFile): Unit = try {
    val onDisk = file.onDisk
    taoSaveToGallery(context, file.filename, file.mimeType) { out -> if (onDisk != null) onDisk.inputStream().use { it.copyTo(out) } else out.write(file.bytes) }
} finally { file.bytes.fill(0); file.onDisk?.parentFile?.deleteRecursively() }

/**
 * Save to Gallery: a picture to Pictures/Tao, a video to Movies/Tao, through MediaStore, which needs
 * no permission from Android 10 on. `write` puts the file's bytes into the gallery's stream.
 */
@RequiresApi(Build.VERSION_CODES.Q)
internal suspend fun taoSaveToGallery(context: Context, filename: String, mimeType: String, write: (OutputStream) -> Unit): Unit = withContext(Dispatchers.IO) {
    val resolver = context.contentResolver
    val video = mimeType.startsWith("video/")
    val collection = if (video) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    val uri = checkNotNull(resolver.insert(collection, ContentValues().apply {
        put(MediaStore.MediaColumns.DISPLAY_NAME, filename)
        put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
        put(MediaStore.MediaColumns.RELATIVE_PATH, (if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES) + "/TaoS")
        put(MediaStore.MediaColumns.IS_PENDING, 1)
    })) { "The gallery did not take the file." }
    try {
        checkNotNull(resolver.openOutputStream(uri)) { "The gallery did not take the file." }.use(write)
        resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
    } catch (error: Exception) {
        resolver.delete(uri, null, null)
        throw error
    }
}

/** A photo decoded small enough for a bubble — or, with `maxSide`, a thumbnail: at most 1280 px on its longer side. Null when it is no image. */
internal suspend fun taoDecodePreview(bytes: ByteArray, maxSide: Int = 1280): ImageBitmap? = withContext(Dispatchers.Default) {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val sample = generateSequence(1) { it * 2 }.first { maxOf(bounds.outWidth, bounds.outHeight) / it <= maxSide }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })?.asImageBitmap()
}

/** "PDF": the file name's extension, else the one its type implies; null leaves the word "File". */
internal fun taoFileTypeLabel(filename: String, typeExtension: String?): String? =
    (filename.substringAfterLast('.', "").takeIf { it.isNotEmpty() && '/' !in it && ' ' !in it } ?: typeExtension?.takeIf(String::isNotEmpty))?.uppercase()

/** The kept video rule: the kind, else the MIME type. */
internal fun taoIsVideo(attachment: TaoAttachment): Boolean = attachment.kind == "video" || attachment.mimeType.startsWith("video/")

/**
 * A video the app plays itself (docs/protocol.md "Video attachments"): a `video` attachment, drawn
 * as its poster and played in the media viewer. A file that happens to be a movie stays a file chip.
 */
internal fun taoIsPlayableVideo(attachment: TaoAttachment): Boolean = attachment.kind == "video"

/** What the media viewer pages over and Contact Info's Media lists: photos and videos. */
internal fun taoIsMedia(attachment: TaoAttachment): Boolean = taoIsImage(attachment) || taoIsPlayableVideo(attachment)

internal suspend fun taoAttachmentOpenUri(context: Context, bytes: ByteArray, filename: String): Uri =
    taoContentUri(context, taoAttachmentOpenFile(context, bytes, filename))

/** `bytes` as a file of its own in the open cache, where FileProvider serves them; [TaoLocalCaches] sweeps it once the hand-off is over. */
internal suspend fun taoAttachmentOpenFile(context: Context, bytes: ByteArray, filename: String): File = withContext(Dispatchers.IO) {
    taoNewOpenFile(context.cacheDir, filename).apply { writeBytes(bytes) }
}

/** Where a file named `filename` goes in the open cache under `cacheDir`: a folder of its own, made now; the file is the caller's to write. */
internal fun taoNewOpenFile(cacheDir: File, filename: String): File {
    val root = File(cacheDir, TaoLocalCaches.OPEN_FILES).apply { mkdirs() }
    TaoLocalCaches.sweepOpenFiles(cacheDir)
    val directory = File(root, UUID.randomUUID().toString()).apply { mkdirs() }
    val name = filename.substringAfterLast('/').substringAfterLast('\\').take(120)
        .takeUnless { it.isBlank() || it == "." || it == ".." } ?: "attachment.bin"
    return File(directory, name)
}

internal fun taoContentUri(context: Context, file: File): Uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)

/**
 * A video's bytes as a file in the open cache, for the media viewer's player and its Share… and
 * Save; `onProgress` hears the download. The caller deletes the file's folder when it is done.
 */
internal suspend fun taoAttachmentPlayFile(repository: TaoRepository, context: Context, message: TaoMessage, attachment: TaoAttachment,
                                           onProgress: (Long, Long) -> Unit): File {
    if (attachment.blob?.parts != null) return repository.attachmentOpenFile(message, attachment, attachment.filename.ifBlank { "video.mp4" }, onProgress)
    val bytes = repository.attachmentBytes(message, attachment, onProgress)
    try { return taoAttachmentOpenFile(context, bytes, attachment.filename.ifBlank { "video.mp4" }) } finally { bytes.fill(0) }
}

/** The system share sheet with a file already on disk in the open cache. */
internal fun taoShareOpenFile(context: Context, file: File, mimeType: String) {
    val uri = taoContentUri(context, file)
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
        type = mimeType.ifBlank { "application/octet-stream" }
        putExtra(Intent.EXTRA_STREAM, uri)
        clipData = ClipData.newRawUri("Attachment", uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }, null))
}

/**
 * A file or video in a bubble (docs/client-ui.md §4.9): a 40 dp tile — film with a play badge for a
 * video — the name, and "PDF · 1.2 MB". A tap opens it with the system; the airplane keeps a
 * server file on this device. A long press is the message's menu, where Share… lives. Off a bubble
 * (Contact Info's Files) it is drawn as an incoming one: `outgoing` false.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoAttachmentRow(repository: TaoRepository, message: TaoMessage, attachment: TaoAttachment, onLongPress: (() -> Unit)? = null,
                              outgoing: Boolean = message.outgoing) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    var busy by remember(attachment) { mutableStateOf(false) }
    var pinned by remember(attachment) { mutableStateOf(false) }
    var error by remember(attachment) { mutableStateOf<String?>(null) }
    LaunchedEffect(attachment) { pinned = repository.isAttachmentPinned(attachment) }
    val video = taoIsVideo(attachment)
    val name = attachment.filename.ifBlank { stringResource(R.string.preview_file) }
    val type = taoFileTypeLabel(attachment.filename, MimeTypeMap.getSingleton().getExtensionFromMimeType(attachment.mimeType))
        ?: stringResource(R.string.preview_file)
    val subtitle = attachment.sizeBytes?.let { "$type · ${Formatter.formatShortFileSize(context, it)}" } ?: type
    val openLabel = stringResource(if (video) R.string.video_open else R.string.file_open, name)
    Column(Modifier.widthIn(max = 320.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Row(
                Modifier.weight(1f, fill = false).widthIn(min = 200.dp).heightIn(min = 56.dp).clip(RoundedCornerShape(10.dp))
                    .combinedClickable(enabled = !busy, onClickLabel = openLabel, onLongClick = onLongPress) {
                        scope.launch {
                            busy = true; error = null
                            try { taoOpenAttachment(context, repository, message, attachment) }
                            catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                            catch (e: Exception) { error = context.getString(R.string.file_open_failed, e.message ?: "") }
                            finally { busy = false; pinned = repository.isAttachmentPinned(attachment) }
                        }
                    }
                    .padding(vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Box(Modifier.size(40.dp).clip(RoundedCornerShape(10.dp))
                    .background(if (outgoing) Color.White.copy(alpha = 0.16f) else colors.accentFill.copy(alpha = 0.12f)),
                    contentAlignment = Alignment.Center) {
                    if (busy) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = if (outgoing) colors.outgoingText else colors.accentText)
                    else Icon(if (video) TaoIcons.Movie else TaoIcons.File, null, Modifier.size(20.dp), tint = if (outgoing) colors.outgoingText else colors.accentText)
                    if (video && !busy) Box(Modifier.align(Alignment.BottomEnd).padding(3.dp).size(14.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f)),
                        contentAlignment = Alignment.Center) { Icon(TaoIcons.Play, null, Modifier.size(10.dp), tint = Color.White) }
                }
                Column(Modifier.padding(start = 10.dp), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                    Text(name, fontSize = 15.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        color = if (outgoing) colors.outgoingText else colors.incomingText)
                    Text(subtitle, fontSize = 12.sp, maxLines = 1, color = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary)
                }
            }
            if (attachment.blob != null) IconButton(enabled = !busy, modifier = Modifier.size(40.dp), onClick = {
                scope.launch {
                    busy = true; error = null
                    try { repository.pinAttachment(attachment, !pinned); pinned = repository.isAttachmentPinned(attachment) }
                    catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                    catch (e: Exception) { error = context.getString(R.string.keep_offline_failed, e.message ?: "") }
                    finally { busy = false }
                }
            }) {
                Icon(TaoIcons.Airplane, contentDescription = stringResource(if (pinned) R.string.available_offline else R.string.keep_offline),
                    modifier = Modifier.size(18.dp),
                    tint = when { pinned && outgoing -> colors.outgoingText; pinned -> colors.accentText; outgoing -> colors.outgoingSecondary; else -> colors.incomingSecondary })
            }
        }
        attachment.description?.takeIf { it.isNotBlank() }?.let {
            Text(it, fontSize = 13.sp, color = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary)
        }
        error?.let { Text(it, fontSize = 12.sp, color = if (outgoing) colors.outgoingText else colors.danger) }
    }
}

@Composable
internal fun TaoCacheSettingsDialog(repository: TaoRepository, onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    val appState by repository.state.collectAsState()
    var days by remember { mutableStateOf("30") }
    var mib by remember { mutableStateOf("1024") }
    var ready by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(repository) {
        try {
            val settings = repository.cacheSettings()
            days = settings.maxAgeDays.toString(); mib = (settings.maxBytes / 1048576).toString(); ready = true
        } catch (e: Exception) { error = e.message }
    }
    val invalid = stringResource(R.string.file_cache_invalid)
    AlertDialog(onDismissRequest = onDismiss, title = { Text(stringResource(R.string.file_settings_title)) },
        text = {
            Column(Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                appState.fileVault?.let { vault ->
                    val vaultTitle = stringResource(R.string.file_vault_title)
                    Text(vaultTitle, style = MaterialTheme.typography.titleSmall)
                    Switch(modifier = Modifier.semantics { contentDescription = vaultTitle }, checked = appState.fileVaultEnabled, enabled = !appState.fileVaultBusy,
                        onCheckedChange = { enabled -> scope.launch { repository.setFileVaultEnabled(enabled) } })
                    Text(stringResource(R.string.file_vault_explanation, vault.label), style = MaterialTheme.typography.bodySmall)
                    if (appState.fileVaultEnabled) Text(stringResource(R.string.file_vault_shared, appState.fileVaultShared))
                    if (appState.fileVaultRetrying) Text(stringResource(R.string.file_vault_retry))
                    HorizontalDivider()
                }
                Text(stringResource(R.string.file_cache_this_device), style = MaterialTheme.typography.titleSmall)
                Text(stringResource(R.string.file_cache_explanation))
                OutlinedTextField(days, { days = it }, enabled = ready, label = { Text(stringResource(R.string.file_cache_max_age)) }, singleLine = true)
                OutlinedTextField(mib, { mib = it }, enabled = ready, label = { Text(stringResource(R.string.file_cache_budget)) }, singleLine = true)
                error?.let { Text(it) }
            }
        }, dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } },
        confirmButton = { TextButton(enabled = ready, onClick = {
            scope.launch {
                try {
                    val settings = TaoCacheSettings(days.toLong(), Math.multiplyExact(mib.toLong(), 1048576L))
                    repository.setCacheSettings(settings); onDismiss()
                } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                catch (_: Exception) { error = invalid }
            }
        }) { Text(stringResource(R.string.save)) } })
}
