package team.oranges.tao

import android.content.Context
import android.net.Uri
import kotlinx.coroutines.CancellationException
import java.io.File
import java.util.UUID

/** The staged video being prepared for Send: which one, and how far, 0–100. */
internal data class TaoVideoProgress(val uri: Uri, val percent: Int)

/**
 * What a composer's Send is doing (docs/client.md "Attachments"). It belongs to the repository, not to
 * the screen that started it, so a chat left or a phone turned finds it again: the tray on its way
 * (`sending`), the video being prepared, and why the last one failed until the person has read it.
 */
internal data class TaoComposerSend(val sending: Boolean = false, val preparing: TaoVideoProgress? = null, val failure: String? = null) {
    val isIdle: Boolean get() = !sending && failure == null
}

/** The broker did not say what it offers, so nobody knows how a file may go: not the same as a broker without `encrypted-files`. */
internal class TaoServerUnreachable(message: String, cause: Throwable) : Exception(message, cause)

/** Bytes that may not go inside a message; the limit is in [TaoInlineLimit]. */
internal class TaoInlineTooLarge(message: String) : Exception(message)

/** How a file for a chat goes out ([taoFileRoute]). */
internal sealed interface TaoFileRoute {
    /** As an encrypted file of its own. */
    data class Upload(val mode: TaoFileUploadMode) : TaoFileRoute
    /** Inside its message: the broker answered, and has no encrypted files. */
    data object Inline : TaoFileRoute
    /** The broker did not answer. */
    data class Unknown(val cause: Exception) : TaoFileRoute
}

/**
 * How a file for `contactId` goes out, by what `capabilities` (`GET /v1/server-info`) lists. Only an
 * answer says that a broker lacks encrypted files — a list without them, or a 404 from one too old to
 * have the list; no network, a timeout or a failing server is [TaoFileRoute.Unknown].
 */
internal suspend fun taoFileRoute(contactId: String, capabilities: suspend () -> Set<String>): TaoFileRoute = try {
    taoFileUploadMode(capabilities(), contactId)?.let(TaoFileRoute::Upload) ?: TaoFileRoute.Inline
} catch (cancelled: CancellationException) {
    throw cancelled
} catch (error: Exception) {
    if ((error as? TaoServerException)?.status == 404) TaoFileRoute.Inline else TaoFileRoute.Unknown(error)
}

/**
 * How many bytes of files may go inside one message. They are stored three times until it is sent — in
 * the message, in its envelope and in the payload its copy is made from — and grow by a third in each
 * base64 on the way, by two in the envelope.
 */
internal object TaoInlineLimit {
    /** A broker without encrypted files: the only way there, within the 32 MiB its message route takes (docs/protocol.md). */
    const val WITHOUT_ENCRYPTED_FILES = 8 * 1024 * 1024
    /** A voice note that could not be uploaded, about a minute of it: it waits in the outbox like text. A longer one is kept in the composer. */
    const val VOICE_FALLBACK = 512 * 1024
}

/** One message Send makes of a tray: its files, and the text that goes with them. */
internal data class TaoStagedMessage(val files: List<TaoPickedFile>, val text: String)

/**
 * The messages Send makes of `staged` and `text`, in order: each kept recording ([TaoPickedFile.recording])
 * alone, as it would have gone when it was recorded — a message has one voice note at most — then
 * everything else as one message with the text its caption, or the text by itself.
 */
internal fun taoStagedMessages(staged: List<TaoPickedFile>, text: String): List<TaoStagedMessage> {
    val (recordings, files) = staged.partition { it.recording }
    return recordings.map { TaoStagedMessage(listOf(it), "") } +
        listOfNotNull(TaoStagedMessage(files, text).takeIf { files.isNotEmpty() || text.isNotBlank() })
}

/**
 * The composer after the message made of `files` and `text` went out: they leave it, and so does the
 * reply it quoted. What was added, typed or chosen while it was on its way stays: text typed after the
 * sent one is all that is left of the field, and another text is not touched.
 */
internal fun TaoComposerState.afterSending(files: List<TaoPickedFile>, text: String, replyToId: String?): TaoComposerState {
    fun rest(field: String) = if (text.isNotEmpty() && field.startsWith(text)) field.removePrefix(text).trimStart() else field
    val left = unstage(files).let { if (replyToId != null && it.replyToId == replyToId) it.endReply() else it }
    // An edit begun meanwhile borrowed the field: the sent text is the draft it put aside.
    return if (isEditing) left.copy(preEditText = preEditText?.let(::rest)) else left.copy(text = rest(this.text))
}

/**
 * Recordings that could not be sent, kept for another try (docs/client.md "Attachments"): each a file
 * of its own under `filesDir`, sealed with the store key like the composer that names it, until it is
 * sent or its ✕ deletes it.
 */
internal class TaoKeptRecordings(val directory: File, private val sealer: () -> TaoLocalSealer) {
    /** Blocking. */
    fun keep(audio: ByteArray, filename: String, mimeType: String): TaoPickedFile {
        directory.mkdirs()
        val file = File(directory, "${UUID.randomUUID()}.${TaoLocalSealer.FILE_EXTENSION}")
        try { file.writeBytes(sealer().seal(PURPOSE, audio)) } catch (error: Exception) { file.delete(); throw error }
        return TaoPickedFile(Uri.fromFile(file), filename, mimeType, recording = true)
    }

    /** Blocking. */
    fun read(file: TaoPickedFile): ByteArray = sealer().open(PURPOSE, File(checkNotNull(file.uri.path)).readBytes())

    companion object {
        private const val PURPOSE = "file/kept-recording"

        const val DIRECTORY = "kept-recordings"
    }
}
