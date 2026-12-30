package team.oranges.tao

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import org.json.JSONObject

/**
 * A reply's `reply_to` (docs/protocol.md "replies", docs/client.md "Replies"): the message it quotes,
 * by the id reactions and edits name it by, who wrote it, and a snapshot for a device that does not
 * hold it — its text as a notification shows it, at most [MAX_TEXT] characters, and its media kind.
 */
internal data class TaoReplyTo(
    val messageId: String,
    val authorAccountId: String,
    val text: String? = null,
    /** `image`, `video`, `audio`, `file`, `location` or `contact`; null for plain text. */
    val media: String? = null
) {
    fun toJson(): JSONObject = JSONObject().put("message_id", messageId).put("author_account_id", authorAccountId)
        .apply {
            text?.let { put("text", it) }
            media?.let { put("media", it) }
        }

    companion object {
        const val MAX_TEXT = 200
        val MEDIA = setOf("image", "video", "audio", "file", "location", "contact")

        /** Only `message_id` and `author_account_id` are required; without either it is no reply. A media word we do not know is dropped. */
        fun fromJson(json: JSONObject?): TaoReplyTo? {
            json ?: return null
            fun string(key: String) = if (json.has(key) && !json.isNull(key)) json.opt(key) as? String else null
            val id = string("message_id")?.takeIf(String::isNotEmpty) ?: return null
            val author = string("author_account_id")?.takeIf(String::isNotEmpty) ?: return null
            return TaoReplyTo(id, author, string("text")?.let(::taoCompactText)?.takeIf(String::isNotEmpty)?.let(::taoReplyClip),
                string("media")?.takeIf { it in MEDIA })
        }
    }
}

/** At most 200 characters: 197 and "..." for a longer one (docs/protocol.md "replies"). */
internal fun taoReplyClip(text: String): String =
    if (text.length <= TaoReplyTo.MAX_TEXT) text else text.take(TaoReplyTo.MAX_TEXT - 3) + "..."

/** Who wrote `message`: this account for its own, the member named in We and groups, else the contact of the chat. */
internal fun taoMessageAuthor(message: TaoMessage, ownAccountId: String): String =
    if (message.outgoing) ownAccountId else message.authorId ?: message.contactId

/**
 * The snapshot a reply sends of `message` (docs/client.md "Replies", "The snapshot"): its text by the
 * rules of the notification text — a location's place title, a secret request's prompt when it has no
 * text — cut to 200 characters, and the kind of its first attachment, `location` or `contact`.
 */
internal fun taoReplySnapshot(message: TaoMessage, authorAccountId: String): TaoReplyTo {
    val media = when {
        message.location != null -> "location"
        message.contactCard != null -> "contact"
        else -> message.attachments.firstOrNull()?.let { attachment ->
            when {
                attachment.kind == "file" && attachment.mimeType.startsWith("video/") -> "video"
                attachment.kind in TaoReplyTo.MEDIA -> attachment.kind
                else -> "file"
            }
        }
    }
    val text = if (message.location != null) message.location.title?.let(::taoCompactText)
        else taoCompactText(message.text).ifEmpty { message.secretRequest?.prompt?.let(::taoCompactText).orEmpty() }
    return TaoReplyTo(message.messageId, authorAccountId, text?.takeIf(String::isNotEmpty)?.let(::taoReplyClip), media)
}

/** Which reply a chat's swipe and the first reply item of the menu make (docs/client.md "Replies", "Which comes first"). */
internal enum class TaoReplyMode { QUOTE, THREAD }

/**
 * Settings › Quick reply (docs/client.md "Replies", "Which comes first"), kept on this device like the
 * theme: Auto — a quote with people, Saved Messages, We and groups, a thread with a bot —, In a thread
 * everywhere, or In the chat (a quote) everywhere, bots included.
 */
internal enum class TaoQuickReply(val key: String, val label: Int) {
    AUTO("auto", R.string.reply_mode_auto),
    THREAD("thread", R.string.reply_mode_thread),
    CHAT("chat", R.string.reply_mode_chat);

    companion object {
        const val PREFERENCE = "quickReply"

        /** A stored word; nothing, or a word we do not know, is Auto. */
        fun of(key: String?): TaoQuickReply = entries.firstOrNull { it.key == key } ?: AUTO

        /** The per-device UI preferences the message text size lives in too. */
        fun preferences(context: Context): SharedPreferences = TaoMessageTextSize.preferences(context)

        fun get(context: Context): TaoQuickReply = of(preferences(context).getString(PREFERENCE, null))

        fun set(context: Context, value: TaoQuickReply) {
            preferences(context).edit().putString(PREFERENCE, value.key).apply()
        }
    }
}

/** The Quick reply chosen in Settings, followed while it changes. */
@Composable
internal fun rememberTaoQuickReply(): TaoQuickReply {
    val preferences = TaoQuickReply.preferences(LocalContext.current)
    var value by remember { mutableStateOf(TaoQuickReply.of(preferences.getString(TaoQuickReply.PREFERENCE, null))) }
    DisposableEffect(preferences) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { changed, key ->
            if (key == TaoQuickReply.PREFERENCE) value = TaoQuickReply.of(changed.getString(key, null))
        }
        preferences.registerOnSharedPreferenceChangeListener(listener)
        onDispose { preferences.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return value
}

/**
 * The default reply to one message — what the swipe does and which reply item the menu puts first — by
 * the Quick reply setting and the chat's kind. Reply in Thread needs a root that can start one
 * (`canThread`): a thread reply, an id-less message, anything inside a thread, Saved Messages get Reply.
 */
internal fun taoDefaultReply(chatKind: String, canThread: Boolean, mode: TaoQuickReply = TaoQuickReply.AUTO): TaoReplyMode {
    if (!canThread) return TaoReplyMode.QUOTE
    return when (mode) {
        TaoQuickReply.AUTO -> if (chatKind == "bot") TaoReplyMode.THREAD else TaoReplyMode.QUOTE
        TaoQuickReply.THREAD -> TaoReplyMode.THREAD
        TaoQuickReply.CHAT -> TaoReplyMode.QUOTE
    }
}

/** A message can be quoted once it is finished: a stream's text is still changing. */
internal fun taoCanQuote(message: TaoMessage): Boolean = !message.streaming

/**
 * Whether `message` is in the thread `rootId` names (by the root's `messageId` or its transport id):
 * its root, or one of its replies. `rootOf` resolves a reply's root as the chat does.
 */
internal fun taoInThread(message: TaoMessage, rootId: String, rootOf: (TaoMessage) -> TaoMessage?): Boolean {
    if (message.threadRootId == null) return message.messageId == rootId || message.transportMessageId == rootId
    if (message.threadRootId == rootId) return true
    val root = rootOf(message) ?: return false
    return root.messageId == rootId || root.transportMessageId == rootId
}

/**
 * What a reply's quote shows (docs/client.md "Replies", "Showing"): the quoted message when this
 * device holds it (`original`), else only the snapshot; `deleted` when it is known deleted here.
 * `authorAccountId` is whose name heads it — the original's author, whatever the snapshot claims;
 * without the original the snapshot's, and only when that is the chat's peer (a direct chat) or a current
 * member (a group, We) — never this account, whose own words a snapshot cannot vouch for; null otherwise. `notFound`: the original is neither here nor known deleted — the quote
 * says "Not found in this chat".
 */
internal data class TaoQuote(val replyTo: TaoReplyTo, val original: TaoMessage?, val deleted: Boolean, val authorAccountId: String?,
                             val notFound: Boolean = false) {
    /** The snapshot the line is drawn from: the live original's own — its current text, so an edit shows — else what came. */
    val shown: TaoReplyTo get() = original?.let { taoReplySnapshot(it, authorAccountId ?: replyTo.authorAccountId) } ?: replyTo
}

/**
 * The quote of `reply` among `chat` (every message of its chat, thread replies included), or null when
 * there is none to show: no `reply_to`, a `reply_to` naming the reply itself, a message held in another
 * chat (`inOtherChat`), or — for a reply in a thread — a message outside that thread. `deleted` says
 * whether an id was deleted in this chat. `rootOf` resolves a thread reply's root.
 */
internal fun taoResolveQuote(
    reply: TaoMessage,
    chat: List<TaoMessage>,
    ownAccountId: String,
    deleted: (String) -> Boolean,
    inOtherChat: (String) -> Boolean,
    rootOf: (TaoMessage) -> TaoMessage?,
    /** Whether a quote whose original is not here may name its snapshot's author: the peer, or a current member. */
    knownAuthor: (String) -> Boolean = { false }
): TaoQuote? {
    val replyTo = reply.replyTo ?: return null
    val id = replyTo.messageId
    if (id == reply.messageId || id == reply.transportMessageId) return null
    val original = chat.firstOrNull { it.messageId == id } ?: chat.firstOrNull { it.transportMessageId == id }
    if (original == null && inOtherChat(id)) return null
    val replyRoot = reply.threadRootId
    if (original != null && replyRoot != null) {
        // A reply in a thread quotes only its root or another reply of it.
        val root = rootOf(reply)
        val inThread = if (root != null) taoInThread(original, root.messageId, rootOf) || taoInThread(original, replyRoot, rootOf)
            else taoInThread(original, replyRoot, rootOf)
        if (!inThread) return null
    }
    if (original != null) return TaoQuote(replyTo, original, deleted = false, authorAccountId = taoMessageAuthor(original, ownAccountId))
    val gone = deleted(id)
    return TaoQuote(replyTo, null, deleted = gone,
        authorAccountId = replyTo.authorAccountId.takeIf { it != ownAccountId && knownAuthor(it) }, notFound = !gone)
}

/** The words a quote's line falls back to: each media kind's notification word, "Message", "Deleted message". */
internal data class TaoReplyWords(val media: (String) -> String?, val message: String, val deleted: String) {
    companion object {
        fun of(context: Context) = TaoReplyWords(
            media = { kind ->
                when (kind) {
                    "image" -> context.getString(R.string.notif_photo)
                    "video" -> context.getString(R.string.notif_video)
                    "audio" -> context.getString(R.string.notif_voice)
                    "file" -> context.getString(R.string.notif_file)
                    "location" -> context.getString(R.string.notif_location)
                    // "Contact: %1$s" without a name: the word alone.
                    "contact" -> context.getString(R.string.notif_contact, "").trimEnd(' ', ':', ' ')
                    else -> null
                }
            },
            message = context.getString(R.string.reply_message),
            deleted = context.getString(R.string.reply_deleted)
        )
    }
}

/**
 * The one line of a quote: "Deleted message" for one known deleted, whatever the snapshot says; else
 * the text (the original's current one when held), else its media word, else "Message". A contact card
 * this device holds is named.
 */
internal fun taoQuoteLine(quote: TaoQuote, words: TaoReplyWords, contactWord: ((String) -> String)? = null): String {
    if (quote.deleted) return words.deleted
    val shown = quote.shown
    shown.text?.let { return it }
    quote.original?.contactCard?.let { card -> contactWord?.let { return it(card.displayName.ifBlank { taoShortAccount(card.accountId) }) } }
    return shown.media?.let(words.media) ?: words.message
}

/**
 * docs/client.md "Replies", "Groups": a reply quoting the group's bot is addressed to the bot — its id
 * joins the `@`-chosen ones handed to `group_addressed_to`.
 */
internal fun taoGroupReplyMentions(mentioned: List<String>, replyTo: TaoReplyTo?, bot: String?): List<String> =
    if (bot != null && replyTo?.authorAccountId == bot && bot !in mentioned) mentioned + bot else mentioned
