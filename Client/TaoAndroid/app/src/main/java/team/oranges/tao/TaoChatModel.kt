package team.oranges.tao

import org.json.JSONObject
internal data class TaoContact(
    val accountId: String,
    val displayName: String,
    val encryptionPublicKey: String,
    val signingPublicKey: String,
    /** `person` or `bot` as the roster says; `system` for Saved Messages. */
    val kind: String,
    /** The roster's profile picture, or the one a person's IAM sent since. */
    val avatar: TaoAttachment? = null,
    /** Our own name and picture went to this person already (docs/protocol.md IAM). */
    val iamSent: Boolean = false,
    /** The video avatar the roster, the account or an IAM named (docs/protocol.md "Video avatars"); `avatar` is its still. */
    val avatarVideo: TaoAvatarVideo? = null,
    /** docs/client.md "Key pinning and the safety code": the bundle last verified for the pinned keys. */
    val keyBundle: TaoKeyBundle? = null,
    /** Keys the broker offered that differ from the pinned ones, held aside; sending is paused while set. */
    val pendingKeys: TaoPendingKeys? = null,
    /** When the person compared the safety code and marked this contact verified; local to this phone. */
    val keysVerifiedAt: Long? = null,
    /** docs/protocol.md "Account trust": [TaoTrust.SERVER] for the broker's own bots, whose chats the server reads; else e2e. */
    val trust: String = TaoTrust.E2E,
    /**
     * docs/protocol.md "Notification sounds": the catalog id its messages knock with, as the roster or
     * `GET /v1/accounts/{id}` said; null before a broker said one (TaoNotificationSounds picks then).
     */
    val notificationSound: String? = null,
    /**
     * docs/client.md "Technical accounts": the roster or `GET /v1/accounts/{id}` said `"technical": true` —
     * the server's own machinery. Kept like any contact, never listed as one ([taoListedContacts]).
     */
    val technical: Boolean = false,
    /** docs/client.md "Key rotation": when this contact's rotation along its chain was taken; the chat's footnote until OK. */
    val keysReissuedAt: Long? = null
) {
    val isBot: Boolean get() = kind == "bot"

    /** One of the broker's server-trusted bots: the server's operator reads what is sent to it. */
    val serverReads: Boolean get() = trust == TaoTrust.SERVER
}

/**
 * docs/protocol.md "Account trust": whether an account's messages are its own. `server` is one of the
 * broker's server-trusted bots — the broker decrypts for it, so its operator reads what is sent to it;
 * `e2e` is everyone else. An older broker sends nothing, which is e2e, as is any word we do not know.
 */
internal object TaoTrust {
    const val SERVER = "server"
    const val E2E = "e2e"

    /** The `trust` of a roster contact or of `GET /v1/accounts/{id}`, or of a stored contact (null before it was kept). */
    fun of(value: String?): String = if (value == SERVER) SERVER else E2E
}

/** A secret request's answer goes to a server-trusted bot only after the person agreed to the operator reading it. */
internal fun taoSecretNeedsServerConsent(contact: TaoContact?): Boolean = contact?.serverReads == true

/**
 * One message of a chat. `messageId` is what every device names it by: the author's
 * `client_message_id`, or the transport id when the payload has none (docs/protocol.md
 * "Message Identity"), so the real message and its self-sync copy are one row.
 */
internal data class TaoMessage(
    val messageId: String,
    val contactId: String,
    val text: String,
    val sentAt: Long,
    val serverSequence: Long?,
    val outgoing: Boolean,
    /** `pending`, `sent` or `received`. */
    val status: String,
    val origin: TaoMessageOrigin? = null,
    val attachments: List<TaoAttachment> = emptyList(),
    /** The envelope this row came from (or was sent as), when known. */
    val transportMessageId: String? = null,
    /**
     * For a thread reply, the id it names its root by: the root's `messageId`, as the Apple clients
     * send it, or the root's transport id (docs/client.md "Threads"). Null for a message of the chat itself.
     */
    val threadRootId: String? = null,
    /** Emoji → the accounts that reacted with it. */
    val reactions: Map<String, Set<String>> = emptyMap(),
    /** The accounts whose read receipt named this (outgoing) message. */
    val readBy: Set<String> = emptySet(),
    val edited: Boolean = false,
    /** Still being written by stream deltas. */
    val streaming: Boolean = false,
    /** For a stream whose anchor message is not retained: where its first envelope sits. */
    val streamPosition: TaoStreamPosition? = null,
    val secretRequest: TaoSecretRequest? = null,
    val forwardedFrom: TaoForwardOrigin? = null,
    /** One of this message's bot buttons was pressed: the keyboard is spent. */
    val buttonsUsed: Boolean = false,
    /** A `quiet` bot message (docs/protocol.md): shown, never counted as unread. Not persisted. */
    val quiet: Boolean = false,
    /** In We and in a group, who wrote someone else's message (docs/protocol.md "We", "Groups"); null in a direct chat and for our own. */
    val authorId: String? = null,
    /** The account this message shares (docs/protocol.md "Contact Cards"); `text` is its comment. */
    val contactCard: TaoContactCard? = null,
    /** The point this message shares (docs/protocol.md "Locations"); `text` is only its fallback line then, never shown. */
    val location: TaoLocation? = null,
    /** In a group, the accounts the message was addressed to (docs/protocol.md "Group payloads", `addressed_to`). */
    val addressedTo: List<String> = emptyList(),
    /** The message this one quotes (docs/protocol.md "replies"), as it came; [taoResolveQuote] decides what shows. */
    val replyTo: TaoReplyTo? = null,
    /** The latest add or remove behind [reactions], per reactor and emoji ([taoReactionSlot]): docs/protocol.md. */
    val reactionMarks: Map<String, TaoReactionMark> = emptyMap(),
    /** A stream that numbers its deltas: the next `seq` and the deltas waiting for a gap. */
    val streamOrder: TaoStreamOrder? = null,
    /** Its sender asked for no link preview (docs/protocol.md "Link Previews", `"link_preview": false`). */
    val noLinkPreview: Boolean = false,
    /** A finished call (docs/protocol.md "The call in the chat"); `text` is only its fallback line then, never shown. */
    val call: TaoCallRecord? = null,
    /** A bot's summary of a call (docs/protocol.md "The call summary"), shown over [text]. */
    val callSummary: TaoCallSummary? = null,
    /** The call its sender showed it in, as it arrived (docs/protocol.md "Messages in a call"). Not persisted. */
    val inCallId: String? = null
) {
    /** Whether `reply` is in this message's thread: it names this root by its `messageId` or its transport id. */
    fun isThreadRootOf(reply: TaoMessage): Boolean {
        val named = reply.threadRootId ?: return false
        return threadRootId == null && (named == messageId || named == transportMessageId)
    }
}

/** Whose composer: a chat's own (`threadRootId` null), or one of its threads', by the root's `messageId`. */
internal data class TaoComposerKey(val contactId: String, val threadRootId: String? = null)

/** The most files one message carries: the composer's tray takes no more. */
internal const val TAO_MAX_ATTACHMENTS = 10

/** A tray after files were added to it: what it holds now, and what did not fit and was refused. */
internal data class TaoStaging<T>(val staged: List<T>, val refused: List<T>)

/**
 * `added` after the `staged` files, in order: a file already in the tray (by `key`) is skipped, and
 * past [TAO_MAX_ATTACHMENTS] the rest is refused.
 */
internal fun <T, K> taoStaging(staged: List<T>, added: List<T>, key: (T) -> K): TaoStaging<T> {
    val fresh = added.distinctBy(key).filter { file -> staged.none { key(it) == key(file) } }
    val room = (TAO_MAX_ATTACHMENTS - staged.size).coerceAtLeast(0)
    return TaoStaging(staged + fresh.take(room), fresh.drop(room))
}

/** The tray without `gone` (by `key`), the rest in its order: a file's ✕, or the files that were just sent. */
internal fun <T, K> taoUnstaging(staged: List<T>, gone: Collection<T>, key: (T) -> K): List<T> {
    val keys = gone.mapTo(HashSet(), key)
    return staged.filterNot { key(it) in keys }
}

/**
 * One composer as it was left (docs/client.md "Local State That Is Per Chat"): its text, the
 * message it is editing and the draft that edit interrupted, and the files staged for the next
 * Send — one message carries them all, at most [TAO_MAX_ATTACHMENTS].
 */
internal data class TaoComposerState(
    val text: String = "",
    val editingId: String? = null,
    val preEditText: String? = null,
    val staged: List<TaoPickedFile> = emptyList(),
    /** The message the next send quotes (docs/client.md "Replies", "Writing"), by its `messageId`; kept with the draft. */
    val replyToId: String? = null
) {
    val isEditing: Boolean get() = editingId != null
    val isEmpty: Boolean get() = text.isEmpty() && editingId == null && preEditText == null && staged.isEmpty() && replyToId == null

    /** Reply: the reply bar for `message`, in place of another reply's; an edit in progress ends first, its draft back. */
    fun beginReply(message: TaoMessage): TaoComposerState = endEdit().copy(replyToId = message.messageId)

    /** ✕ on the reply bar, or the reply sent. */
    fun endReply(): TaoComposerState = copy(replyToId = null)

    /** How many more files the tray takes: a kept recording goes as a message of its own, so it takes no place. */
    val room: Int get() = (TAO_MAX_ATTACHMENTS - staged.count { !it.recording }).coerceAtLeast(0)

    /** `files` added after the staged ones; those past the limit come back refused, for their caller to discard. */
    fun stage(files: List<TaoPickedFile>): Pair<TaoComposerState, List<TaoPickedFile>> =
        staged.partition { it.recording }.let { (recordings, others) ->
            taoStaging(others, files) { it.uri }.let { copy(staged = recordings + it.staged) to it.refused }
        }

    /** A recording that could not be sent, back in the tray whatever else is in it; the reply it was made for with it. */
    fun keepRecording(recording: TaoPickedFile, quotedId: String?): TaoComposerState =
        copy(staged = listOf(recording) + staged, replyToId = if (isEditing) replyToId else replyToId ?: quotedId)

    /** `files` out of the tray: removed, or sent. */
    fun unstage(files: Collection<TaoPickedFile>): TaoComposerState = copy(staged = taoUnstaging(staged, files) { it.uri })

    /** Edit borrows the field: the draft it interrupts is kept once, however many edits follow it. Edit replaces a reply. */
    fun beginEdit(message: TaoMessage): TaoComposerState =
        copy(editingId = message.messageId, preEditText = if (isEditing) preEditText else text, text = message.text, replyToId = null)

    /** Cancel or save: the edit goes and the draft it interrupted comes back. Staged files were only hidden. */
    fun endEdit(): TaoComposerState = if (!isEditing) this else copy(editingId = null, preEditText = null, text = preEditText.orEmpty())

    /** The chat row's "Draft:" (docs/client-ui.md §4.3.1): unsent text, never an edit in progress. */
    val draft: String? get() = text.takeIf { !isEditing && it.isNotBlank() }
}

/** One thread of the chat header's Threads list (docs/client-ui.md §4.7.2): its root, its newest reply, how many it has. */
internal data class TaoThreadActivity(val root: TaoMessage, val latestReply: TaoMessage, val replyCount: Int)

/**
 * Replies that came into a thread nobody was looking at (docs/client-ui.md §4.7.6 "Thread-reply
 * banner"): how many, and the newest of them.
 */
internal data class TaoThreadNotice(val count: Int, val latestReplyId: String)

/**
 * A message as a pin or a notification names it (docs/protocol.md "Pinned Messages"): its
 * `client_message_id`, its transport id, or both.
 */
internal data class TaoMessageRef(val clientMessageId: String?, val transportMessageId: String?) {
    fun matches(message: TaoMessage): Boolean =
        (clientMessageId != null && message.messageId == clientMessageId) ||
            (transportMessageId != null && (message.transportMessageId == transportMessageId || message.messageId == transportMessageId))

    companion object {
        /** Both ids when known; a message whose author gave it no client id goes by its transport id alone. */
        fun of(message: TaoMessage) = TaoMessageRef(message.messageId.takeIf { it != message.transportMessageId }, message.transportMessageId)
    }
}

/** A pinned message of one chat (`GET /v1/chats/{peer}/pins`), pinned on any device of the account. */
internal data class TaoPin(val pinId: String, val ref: TaoMessageRef, val pinnedAt: Long) {
    /** As the store keeps it. */
    fun toJson(): JSONObject = JSONObject().put("pin_id", pinId).put("client_message_id", ref.clientMessageId)
        .put("transport_message_id", ref.transportMessageId).put("pinned_at", pinnedAt)

    companion object {
        fun fromJson(json: JSONObject) = TaoPin(json.getString("pin_id"),
            TaoMessageRef(json.optString("client_message_id").ifEmpty { null }, json.optString("transport_message_id").ifEmpty { null }), json.getLong("pinned_at"))
    }
}

/** A bot's banner for this account (docs/protocol.md "Bot Chat Banners"), decrypted: Markdown with buttons, never a bubble. */
internal data class TaoBanner(val text: String, val messageId: String, val updatedAt: Long) {
    /** As the store keeps it. */
    fun toJson(): JSONObject = JSONObject().put("text", text).put("message_id", messageId).put("updated_at", updatedAt)

    companion object {
        fun fromJson(json: JSONObject) = TaoBanner(json.getString("text"), json.getString("message_id"), json.getLong("updated_at"))
    }
}

/** What the server last had over a chat's timeline: its pins and, for a bot, the banner. */
internal data class TaoChatMetadata(val pins: List<TaoPin> = emptyList(), val banner: TaoBanner? = null) {
    val isEmpty: Boolean get() = pins.isEmpty() && banner == null
}

/** A message the open chat scrolls to and flashes once; `serial` tells a second jump to it from the first. */
internal data class TaoScrollTarget(val contactId: String, val messageId: String, val serial: Long)

/** Where the person left a chat's timeline: the row at its bottom edge and how far it was scrolled, or the latest message (`key` null). */
internal data class TaoReadingPosition(val key: String?, val offset: Int = 0)

/** Where a message was written when that was not this messenger, e.g. a browser extension. */
internal data class TaoMessageOrigin(val surface: String?, val label: String?)

internal data class TaoForwardOrigin(val accountId: String, val displayName: String)

/**
 * A contact card (docs/protocol.md "Contact Cards"): an account, its keys, the name its sender
 * knows it by and, when the sender knows it, whether it is a `person` or a `bot`.
 */
internal data class TaoContactCard(
    val accountId: String,
    val displayName: String,
    val kind: String?,
    val signingPublicKey: String,
    val encryptionPublicKey: String
) {
    companion object {
        /** The card of a contact this account has: its kind only when the roster knows it. */
        fun of(contact: TaoContact) = TaoContactCard(contact.accountId, contact.displayName,
            contact.kind.takeIf { it == "person" || it == "bot" }, contact.signingPublicKey, contact.encryptionPublicKey)
    }
}

/**
 * Whether two public keys are one key — a card's and the server's (docs/protocol.md "Contact
 * Cards"): base64url, padded or not; keys that do not decode are compared as written.
 */
internal fun taoSameKey(left: String, right: String): Boolean {
    fun bytes(key: String) = try { java.util.Base64.getUrlDecoder().decode(key.trim().replace('+', '-').replace('/', '_').trimEnd('=')) }
        catch (_: IllegalArgumentException) { null }
    val (a, b) = bytes(left) to bytes(right)
    return if (a != null && b != null) a.contentEquals(b) else left.trim() == right.trim()
}

/**
 * A message deleted for both sides (docs/protocol.md "Deleting Messages"), remembered so a copy of
 * it that arrives later is dropped: by the chat and either of its ids. In We a deletion only ever
 * covers its author's message, so it is remembered with that author (`authorId`); null elsewhere.
 */
internal data class TaoDeletion(val contactId: String, val messageId: String, val authorId: String? = null) {
    val key: String get() = key(contactId, messageId, authorId)

    companion object {
        fun key(contactId: String, messageId: String, authorId: String?) = "$contactId\n$messageId\n${authorId.orEmpty()}"
    }
}

internal data class TaoSecretRequest(val requestId: String, val prompt: String, val placeholder: String?)

internal data class TaoStreamPosition(val sentAt: Long, val sequence: Long?) {
    fun earliest(other: TaoStreamPosition): TaoStreamPosition = TaoStreamPosition(
        minOf(sentAt, other.sentAt),
        listOfNotNull(sequence, other.sequence).minOrNull()
    )
}

/** A secret answer, shown once and never stored (docs/protocol.md "Secret Requests"). */
internal data class TaoIncomingSecret(val requestId: String, val text: String, val senderName: String)

/**
 * The causal sequence a message sorts by (docs/client.md "History Hydration"): a self-sync copy
 * carries its original's `sync_server_sequence` — its own later transport sequence would put a
 * question after a fast bot reply — and everything else the broker's acceptance sequence.
 */
internal fun taoEffectiveSortSequence(isSelfSync: Boolean, syncServerSequence: Long?, envelopeServerSequence: Long?): Long? =
    if (isSelfSync) syncServerSequence else envelopeServerSequence

/** History never downgrades a sequence the client already holds. */
internal fun taoMergedSortSequence(existing: Long?, incoming: Long?): Long? = incoming ?: existing
