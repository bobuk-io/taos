package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.ChatRevision

/**
 * The encrypted payloads of docs/protocol.md ("Messages", "Reactions, Edits, Read Receipts, and
 * Streaming", "Secret Requests", the IAM): what this client reads out of a plaintext and what it
 * writes into one. A plaintext is parsed once; every decision below reads the parsed object.
 */
internal object TaoWire {
    const val MESSAGE = "tao-silence-message"
    const val STREAM = "tao-silence-stream"
    const val REACTION = "tao-silence-reaction"
    const val EDIT = "tao-silence-edit"
    const val READ = "tao-silence-read"
    /** The account's settings, to its own devices (docs/protocol.md "Account Settings"). */
    const val SETTINGS = TaoAccountSettings.KIND
    const val IAM = "tao-silence-iam"
    const val SECRET_REQUEST = "tao-silence-secret-request"
    const val SECRET_RESPONSE = "tao-silence-secret-response"
    const val FILE_GRANT = "tao-silence-file-grant"
    const val DELETE = "tao-silence-delete"
    /** A live location's move or stop (docs/protocol.md "Live locations"). */
    const val LOCATION = "tao-silence-location"
    /** The member list a group or We payload was sent under (docs/protocol.md "The chat's revision in a payload"). */
    const val CHAT_REVISION = "chat_revision"
    /** One tombstone names at most this many messages (docs/protocol.md "Deleting Messages"). */
    const val MAX_DELETE_TARGETS = 500

    /** What one plaintext is. Unknown v1 kinds (and unknown `tao-*` ones of any version) are [Ignored]; anything that is not a JSON object is text. */
    fun decode(plaintext: String): TaoPayload {
        val json = plaintext.takeIf { it.trimStart().startsWith('{') }?.let {
            try { JSONObject(it) } catch (_: Exception) { null }
        } ?: return TaoPayload.Text(plaintext)
        val kind = json.string("kind") ?: return TaoPayload.Text(plaintext)
        if (kind == FILE_GRANT) return TaoPayload.FileGrant
        if (json.string("version") != "v1") return if (kind.startsWith("tao-")) TaoPayload.Ignored else TaoPayload.Text(plaintext)
        val syncRecipient = json.string("sync_recipient_account_id")
        // The chat a change belongs to inside the encryption: `we` in We, absent in a direct chat.
        val chat = json.string("chat")?.takeIf(String::isNotEmpty)
        // docs/protocol.md "The chat's revision in a payload": the member list the author had applied, in a group or We.
        val revision = chatRevision(json)
        return when (kind) {
            MESSAGE -> message(json, revision)
            SECRET_REQUEST -> {
                val requestId = json.string("request_id")
                val prompt = json.string("prompt")
                if (requestId.isNullOrEmpty() || prompt.isNullOrEmpty()) TaoPayload.Text(plaintext)
                else TaoPayload.Message(
                    text = prompt, clientMessageId = json.string("client_message_id"), syncRecipientAccountId = syncRecipient,
                    secretRequest = TaoSecretRequest(requestId, prompt, json.string("placeholder"))
                )
            }
            REACTION -> {
                val target = json.string("target_client_message_id")
                val emoji = json.string("emoji")
                if (target.isNullOrEmpty() || emoji.isNullOrEmpty()) TaoPayload.Ignored
                else TaoPayload.Update(TaoUpdate.Reaction(target, emoji, json.string("action") != "remove", json.time("reacted_at")), syncRecipient, chat, revision)
            }
            EDIT -> {
                val target = json.string("target_client_message_id")
                val text = json.string("text")
                if (target.isNullOrEmpty() || text == null) TaoPayload.Ignored
                else TaoPayload.Update(TaoUpdate.Edit(target, text, json.time("edited_at")), syncRecipient, chat, revision)
            }
            READ -> TaoPayload.Update(TaoUpdate.Read(json.strings("client_message_ids")), null, chat, revision)
            STREAM -> {
                val target = json.string("target_client_message_id")
                if (target.isNullOrEmpty()) TaoPayload.Ignored
                else if (json.string("state") == "done") TaoPayload.Update(TaoUpdate.StreamDone(target, json.string("text"), json.string("thread_root_id")), syncRecipient, chat, revision)
                // docs/protocol.md "Streaming": `seq` numbers a sender's deltas from 1; one below 1 is no number.
                else TaoPayload.Update(TaoUpdate.StreamDelta(target, json.string("delta").orEmpty(), json.string("thread_root_id"),
                    json.time("seq")?.takeIf { it >= 1 }), syncRecipient, chat, revision)
            }
            LOCATION -> TaoLocationUpdate.fromJson(json)?.let { TaoPayload.Update(TaoUpdate.Location(it), syncRecipient, chat, revision) } ?: TaoPayload.Ignored
            DELETE -> {
                val targets = json.strings("target_client_message_ids").filter(String::isNotEmpty).distinct()
                if (targets.isEmpty() || targets.size > MAX_DELETE_TARGETS) TaoPayload.Ignored
                else TaoPayload.Update(TaoUpdate.Delete(targets), syncRecipient, chat, revision)
            }
            IAM -> TaoPayload.Iam(
                displayName = json.string("display_name").orEmpty(),
                avatar = json.optJSONObject("avatar")?.let { attachments(JSONArray().put(it)).firstOrNull() },
                avatarVideo = TaoAvatarVideo.fromJson(json.optJSONObject("avatar_video"))
            )
            SECRET_RESPONSE -> {
                val requestId = json.string("request_id")
                val text = json.string("text")
                if (requestId.isNullOrEmpty() || text.isNullOrEmpty()) TaoPayload.Ignored else TaoPayload.SecretResponse(requestId, text)
            }
            SETTINGS -> TaoPayload.Settings(json.optJSONObject("settings"))
            // A v1 kind this client does not know yet is skipped (docs/protocol.md "Payload kinds a client does not know").
            else -> TaoPayload.Ignored
        }
    }

    /**
     * `chat_revision` as it came: absent is null; anything else is a [ChatRevision], one the core calls a
     * mismatch when its revision or hash is not one (docs/protocol.md "The chat's revision in a payload").
     */
    private fun chatRevision(json: JSONObject): ChatRevision? {
        if (!json.has(CHAT_REVISION) || json.isNull(CHAT_REVISION)) return null
        val named = json.optJSONObject(CHAT_REVISION) ?: return ChatRevision(0, "")
        return ChatRevision(named.time("revision") ?: 0, named.string("hash").orEmpty())
    }

    /** An integer field, or null when it is missing or not a whole number. */
    private fun JSONObject.time(key: String): Long? = when (val value = if (has(key) && !isNull(key)) opt(key) else null) {
        is Int -> value.toLong()
        is Long -> value
        is Number -> value.toDouble().takeIf { it == Math.floor(it) && !it.isInfinite() }?.toLong()
        else -> null
    }

    private fun message(json: JSONObject, revision: ChatRevision? = null): TaoPayload.Message {
        val action = json.optJSONObject("mini_app_action")
        val miniApp = action?.let { miniAppButtonMarkup(it.optString("type"), it.optString("title"), it.optString("instance_id")) }
        val origin = json.optJSONObject("origin")?.let { origin ->
            val surface = origin.string("surface")?.takeIf(String::isNotBlank)
            val label = origin.string("label")?.trim()?.takeIf(String::isNotEmpty)
            if (surface == null && label == null) null else TaoMessageOrigin(surface, label)
        }
        val forwarded = json.optJSONObject("forwarded_from")?.let { from ->
            from.string("account_id")?.let { TaoForwardOrigin(it, from.string("display_name").orEmpty()) }
        }
        // A card without its account or either key is no card; its comment still shows.
        val contact = json.optJSONObject("contact")?.let { card ->
            val accountId = card.string("account_id")?.takeIf(String::isNotEmpty) ?: return@let null
            val signing = card.string("signing_public_key")?.takeIf(String::isNotEmpty) ?: return@let null
            val encryption = card.string("encryption_public_key")?.takeIf(String::isNotEmpty) ?: return@let null
            TaoContactCard(accountId, card.string("display_name")?.trim().orEmpty(),
                card.string("kind")?.takeIf { it == "person" || it == "bot" }, signing, encryption)
        }
        // A location with a bad coordinate is no location: its fallback `text` shows instead (docs/protocol.md "Locations").
        val location = TaoLocation.fromJson(json.optJSONObject("location"))
        // A message sent by pressing a bot's button shows its `chat_text` here as on the device that
        // pressed it; `text` is what the bot reads (docs/protocol.md "Messages", `button`).
        val buttonText = json.optJSONObject("button")?.string("chat_text")?.trim()?.takeIf(String::isNotEmpty)
        return TaoPayload.Message(
            text = buttonText ?: (json.string("text").orEmpty() + miniApp.orEmpty()),
            attachments = attachments(json.optJSONArray("attachments")),
            threadRootId = json.string("thread_root_id"),
            syncRecipientAccountId = json.string("sync_recipient_account_id"),
            clientMessageId = json.string("client_message_id")?.takeIf(String::isNotEmpty),
            streaming = json.optBoolean("streaming", false),
            syncServerSequence = if (json.has("sync_server_sequence") && !json.isNull("sync_server_sequence")) json.optLong("sync_server_sequence") else null,
            forwardedFrom = forwarded,
            quiet = json.optBoolean("quiet", false),
            origin = origin,
            chat = json.string("chat")?.takeIf(String::isNotEmpty),
            contact = contact,
            location = location,
            addressedTo = json.strings("addressed_to").filter(String::isNotEmpty).distinct(),
            miniAppAction = action != null,
            replyTo = TaoReplyTo.fromJson(json.optJSONObject("reply_to")),
            chatRevision = revision,
            noLinkPreview = json.opt("link_preview") == false,
            call = TaoCallRecord.fromJson(json.optJSONObject("call")),
            callSummary = TaoCallSummary.fromJson(json.optJSONObject("call_summary")),
            inCallId = taoInCallId(json)
        )
    }

    fun messagePayload(
        text: String,
        clientMessageId: String,
        attachments: List<TaoAttachment> = emptyList(),
        threadRootId: String? = null,
        button: TaoMessageButton? = null,
        forwardedFrom: TaoForwardOrigin? = null,
        syncRecipientAccountId: String? = null,
        contact: TaoContactCard? = null,
        location: TaoLocation? = null,
        replyTo: TaoReplyTo? = null,
        noLinkPreview: Boolean = false,
        call: TaoCallRecord? = null
    ): JSONObject = JSONObject().put("version", "v1").put("kind", MESSAGE)
        .put("text", text).put("client_message_id", clientMessageId)
        .put("attachments", TaoAttachment.encode(attachments))
        .apply {
            threadRootId?.let { put("thread_root_id", it) }
            button?.let { put("button", JSONObject().put("title", it.title).put("chat_text", it.chatText).put("message_text", it.messageText)) }
            forwardedFrom?.let { put("forwarded_from", JSONObject().put("account_id", it.accountId).put("display_name", it.displayName)) }
            syncRecipientAccountId?.let { put("sync_recipient_account_id", it) }
            contact?.let { put("contact", contactJson(it)) }
            location?.let { put("location", it.toJson()) }
            replyTo?.let { put("reply_to", it.toJson()) }
            if (noLinkPreview) put("link_preview", false)
            call?.let { put("call", it.toJson()) }
        }

    /**
     * A We message (docs/protocol.md "We", "Message features in We"): what a direct chat sends but
     * buttons, and `chat` says where it belongs — inside the encryption, where no broker can change
     * it. Every copy of it carries this same payload.
     */
    fun weMessagePayload(
        text: String,
        clientMessageId: String,
        attachments: List<TaoAttachment> = emptyList(),
        threadRootId: String? = null,
        forwardedFrom: TaoForwardOrigin? = null,
        contact: TaoContactCard? = null,
        location: TaoLocation? = null,
        replyTo: TaoReplyTo? = null,
        noLinkPreview: Boolean = false
    ): JSONObject = messagePayload(text, clientMessageId, attachments, threadRootId, forwardedFrom = forwardedFrom, contact = contact, location = location,
        replyTo = replyTo, noLinkPreview = noLinkPreview)
        .put("chat", TaoWe.CHAT_ID)

    /**
     * A group message (docs/protocol.md "Group payloads"): We's payload with the group's id in `chat`
     * and `addressed_to`, whom it is addressed to (the bot's copy adds the history package itself).
     */
    fun groupMessagePayload(
        groupId: String,
        text: String,
        clientMessageId: String,
        addressedTo: List<String>,
        attachments: List<TaoAttachment> = emptyList(),
        threadRootId: String? = null,
        forwardedFrom: TaoForwardOrigin? = null,
        contact: TaoContactCard? = null,
        location: TaoLocation? = null,
        replyTo: TaoReplyTo? = null,
        noLinkPreview: Boolean = false
    ): JSONObject = messagePayload(text, clientMessageId, attachments, threadRootId, forwardedFrom = forwardedFrom, contact = contact, location = location,
        replyTo = replyTo, noLinkPreview = noLinkPreview)
        .put("chat", groupId)
        .apply { if (addressedTo.isNotEmpty()) put("addressed_to", JSONArray(addressedTo)) }

    private fun contactJson(card: TaoContactCard): JSONObject = JSONObject().put("account_id", card.accountId)
        .put("display_name", card.displayName).put("signing_public_key", card.signingPublicKey)
        .put("encryption_public_key", card.encryptionPublicKey)
        .apply { card.kind?.let { put("kind", it) } }

    /**
     * A group or We payload as sealed now (docs/protocol.md "The chat's revision in a payload"): a copy naming the
     * member list this device has applied, `revision`, or naming none while it has none (We before its first signed list).
     */
    fun stamped(payload: JSONObject, revision: ChatRevision?): JSONObject = JSONObject(payload.toString()).apply {
        if (revision == null) remove(CHAT_REVISION)
        else put(CHAT_REVISION, JSONObject().put("revision", revision.revision).put("hash", revision.hash))
    }

    /** The same-account copy of a sent message: where it belongs and its causal place (docs/client.md). */
    fun selfSyncCopy(payload: JSONObject, recipientAccountId: String, serverSequence: Long?): JSONObject =
        JSONObject(payload.toString()).put("sync_recipient_account_id", recipientAccountId)
            .apply { serverSequence?.let { put("sync_server_sequence", it) } }

    /**
     * `chat`: `we` for a change to a We message, which says so inside the encryption as the message does. `now` is its
     * `reacted_at`, the time this device keys its own reaction by too (docs/protocol.md "Reactions, Edits…").
     */
    fun reaction(target: String, emoji: String, add: Boolean, syncRecipientAccountId: String? = null, chat: String? = null,
                 now: Long = System.currentTimeMillis()): JSONObject =
        JSONObject().put("version", "v1").put("kind", REACTION).put("target_client_message_id", target)
            .put("emoji", emoji).put("action", if (add) "add" else "remove").put("reacted_at", now)
            .apply { syncRecipientAccountId?.let { put("sync_recipient_account_id", it) }; chat?.let { put("chat", it) } }

    /** `now` is its `edited_at`, the time this device keys its own edit by too. */
    fun edit(target: String, text: String, syncRecipientAccountId: String? = null, chat: String? = null, now: Long = System.currentTimeMillis()): JSONObject =
        JSONObject().put("version", "v1").put("kind", EDIT).put("target_client_message_id", target)
            .put("text", text).put("edited_at", now)
            .apply { syncRecipientAccountId?.let { put("sync_recipient_account_id", it) }; chat?.let { put("chat", it) } }

    /**
     * The tombstone of messages deleted for both sides (docs/protocol.md "Deleting Messages"), named
     * by the ids reactions and edits name them by.
     */
    fun delete(targets: List<String>, syncRecipientAccountId: String? = null, chat: String? = null, now: Long = System.currentTimeMillis()): JSONObject =
        JSONObject().put("version", "v1").put("kind", DELETE).put("target_client_message_ids", JSONArray(targets)).put("deleted_at", now)
            .apply { syncRecipientAccountId?.let { put("sync_recipient_account_id", it) }; chat?.let { put("chat", it) } }

    /**
     * The unsigned deletion keys an envelope carries beside its ciphertext (docs/protocol.md
     * "Messages", schema 22), so the broker can find every copy of a deleted message and the thread
     * it roots: a message's `client_message_id` — and a reply's `thread_root_id` — or the
     * `target_client_message_id` of a reaction, an edit or a stream. Nothing else carries one; an id
     * the broker would refuse is left out.
     */
    fun deletionKeys(payload: JSONObject): Map<String, String> {
        val keys = when (payload.string("kind")) {
            MESSAGE -> listOf("client_message_id", "thread_root_id")
            REACTION, EDIT, STREAM, LOCATION -> listOf("target_client_message_id")
            else -> emptyList()
        }
        return keys.mapNotNull { key -> payload.string(key)?.takeIf(::isDeletionKey)?.let { key to it } }.toMap()
    }

    /**
     * `envelope` with the unsigned hints of the `payload` it seals: its deletion keys, and `file_ids`,
     * the encrypted files its attachments point at (docs/protocol.md "Messages", schema 27).
     */
    fun withDeletionKeys(envelope: JSONObject, payload: JSONObject): JSONObject =
        envelope.apply {
            val keys = deletionKeys(payload)
            keys.forEach { (key, id) -> put(key, id) }
            fileIds(payload).takeIf { it.isNotEmpty() }?.let { put("file_ids", JSONArray(it)) }
            // docs/protocol.md "Messages", `supersede`: a live location's update replaces the earlier ones of its share.
            if (payload.string("kind") == LOCATION && payload.string("state") == "update" && "target_client_message_id" in keys) put("supersede", "location")
        }

    /**
     * The `blob.file_id` of each attachment of a message payload — every part's, in order, for a file in
     * `blob.parts` ("Big files in parts") — 32 lowercase hex digits, at most 32 of them, and nothing for
     * any other payload (docs/protocol.md "Messages": `file_ids`).
     */
    fun fileIds(payload: JSONObject): List<String> {
        if (payload.string("kind") != MESSAGE) return emptyList()
        val attachments = payload.optJSONArray("attachments") ?: return emptyList()
        return (0 until attachments.length()).flatMap { index ->
            val blob = attachments.optJSONObject(index)?.optJSONObject("blob") ?: return@flatMap emptyList<String?>()
            val parts = blob.optJSONArray("parts")?.takeIf { it.length() > 0 }
            if (parts == null) listOf(blob.string("file_id")) else (0 until parts.length()).map { parts.optJSONObject(it)?.string("file_id") }
        }.filterNotNull().filter(FILE_ID::matches).distinct().take(32)
    }

    private val FILE_ID = Regex("[0-9a-f]{32}")

    /** 1 to 128 of `[A-Za-z0-9._:-]`: what a broker takes as a deletion key, and as an id to delete by. */
    fun isDeletionKey(id: String): Boolean = DELETION_KEY.matches(id)

    private val DELETION_KEY = Regex("[A-Za-z0-9._:-]{1,128}")

    fun readReceipt(clientMessageIds: List<String>): JSONObject =
        JSONObject().put("version", "v1").put("kind", READ).put("client_message_ids", JSONArray(clientMessageIds))
            .put("read_at", System.currentTimeMillis())

    /** Our name and picture; a video avatar goes as its description only, the receiver fetches it from the broker. */
    fun iam(displayName: String, avatar: TaoAttachment?, avatarVideo: TaoAvatarVideo? = null): JSONObject =
        JSONObject().put("version", "v1").put("kind", IAM).put("display_name", displayName)
            .apply {
                avatar?.let { put("avatar", TaoAttachment.encode(listOf(it)).getJSONObject(0)) }
                avatarVideo?.let { put("avatar_video", it.toJson()) }
            }

    fun secretResponse(requestId: String, text: String): JSONObject =
        JSONObject().put("version", "v1").put("kind", SECRET_RESPONSE).put("request_id", requestId).put("text", text)

    /** One malformed attachment drops itself, not the message: a payload that throws is never acked. */
    private fun attachments(array: JSONArray?): List<TaoAttachment> =
        if (array == null) emptyList()
        else (0 until array.length()).mapNotNull { index ->
            try { array.optJSONObject(index)?.let(TaoAttachment::fromJson) } catch (_: Exception) { null }
        }

    private fun JSONObject.string(key: String): String? = if (has(key) && !isNull(key)) opt(key) as? String else null

    private fun JSONObject.strings(key: String): List<String> {
        val array = optJSONArray(key) ?: return emptyList()
        return (0 until array.length()).mapNotNull { array.opt(it) as? String }
    }
}

internal sealed interface TaoPayload {
    /** A visible message: `tao-silence-message`, a secret request, or plain UTF-8 text. */
    data class Message(
        val text: String,
        val attachments: List<TaoAttachment> = emptyList(),
        val threadRootId: String? = null,
        val syncRecipientAccountId: String? = null,
        val clientMessageId: String? = null,
        val streaming: Boolean = false,
        val syncServerSequence: Long? = null,
        val forwardedFrom: TaoForwardOrigin? = null,
        val quiet: Boolean = false,
        val origin: TaoMessageOrigin? = null,
        val secretRequest: TaoSecretRequest? = null,
        /** The chat the author put it in: `we` for We, a group's id, null for a direct message (docs/protocol.md "We", "Groups"). */
        val chat: String? = null,
        val contact: TaoContactCard? = null,
        /** A point on the map (docs/protocol.md "Locations"); `text` is then only its fallback line. */
        val location: TaoLocation? = null,
        /** In a group, the accounts it is addressed to (docs/protocol.md "Group payloads"). */
        val addressedTo: List<String> = emptyList(),
        /** It carried a `mini_app_action`, which no group has (docs/group-chats.md §4.3). */
        val miniAppAction: Boolean = false,
        /** The message it quotes (docs/protocol.md "replies"). */
        val replyTo: TaoReplyTo? = null,
        /** In a group or We, the member list the author had applied (docs/protocol.md "The chat's revision in a payload"). */
        val chatRevision: ChatRevision? = null,
        /** `"link_preview": false` (docs/protocol.md "Link Previews"); absent, `true` or anything else leaves it to the reader. */
        val noLinkPreview: Boolean = false,
        /** The call this message tells of (docs/protocol.md "The call in the chat"); `text` is then only its fallback line. */
        val call: TaoCallRecord? = null,
        /** A bot's summary of a call (docs/protocol.md "The call summary"), shown over `text`. */
        val callSummary: TaoCallSummary? = null,
        /** The call its sender shows it in (docs/protocol.md "Messages in a call"). */
        val inCallId: String? = null
    ) : TaoPayload

    /** `chat`: as a message's, `we` for a change to a We message; `chatRevision` as a message's. */
    data class Update(val update: TaoUpdate, val syncRecipientAccountId: String?, val chat: String? = null, val chatRevision: ChatRevision? = null) : TaoPayload
    data class Iam(val displayName: String, val avatar: TaoAttachment?, val avatarVideo: TaoAvatarVideo? = null) : TaoPayload
    data class SecretResponse(val requestId: String, val text: String) : TaoPayload
    data object FileGrant : TaoPayload
    /** `tao-silence-settings`: never a message — the repository merges it when it is the account's own (docs/client.md "Account settings"). */
    data class Settings(val settings: JSONObject?) : TaoPayload
    data object Ignored : TaoPayload

    companion object {
        @Suppress("FunctionName")
        fun Text(text: String) = Message(text = text)
    }
}

internal sealed interface TaoUpdate {
    /** `reactedAt`: the payload's `reacted_at`, null from a sender that sends none (its envelope's `sent_at` stands in). */
    data class Reaction(val target: String, val emoji: String, val add: Boolean, val reactedAt: Long? = null) : TaoUpdate
    /** `editedAt`: the payload's `edited_at`, as a reaction's `reacted_at`. */
    data class Edit(val target: String, val text: String, val editedAt: Long? = null) : TaoUpdate
    data class Read(val clientMessageIds: List<String>) : TaoUpdate
    /** `seq`: the delta's number from 1, null from a sender that numbers none (applied as it arrives). */
    data class StreamDelta(val target: String, val delta: String, val threadRootId: String?, val seq: Long? = null) : TaoUpdate
    data class StreamDone(val target: String, val text: String?, val threadRootId: String?) : TaoUpdate
    /** A tombstone: these messages are deleted for both sides (docs/protocol.md "Deleting Messages"). */
    data class Delete(val targets: List<String>) : TaoUpdate
    /** A live location's move or stop (docs/protocol.md "Live locations"). */
    data class Location(val update: TaoLocationUpdate) : TaoUpdate
}
