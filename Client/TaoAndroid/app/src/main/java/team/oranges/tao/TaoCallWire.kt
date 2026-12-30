package team.oranges.tao

import org.json.JSONObject

/** The words of docs/protocol.md "Calls" and "Video", and the engine's times (docs/client.md "Calls"). */
internal object TaoCalls {
    /** `GET /v1/server-info` lists it when the broker has a LiveKit server. */
    const val CAPABILITY = "calls"
    /** Beside `calls`: this broker's calls can have video. */
    const val VIDEO_CAPABILITY = "calls-video"
    const val INVITE_KIND = "tao-silence-call"
    const val AUDIO = "audio"
    const val VIDEO = "video"

    /** An ended call stays on screen this long before the call screen goes away. */
    const val ENDED_LINGER_MS = 2_000L
    /** A call the broker no longer lists is over, but only once it has had time to appear there: a poll that started before `POST /v1/calls` answered does not know the call yet. */
    const val MISSING_GRACE_MS = 10_000L
    /** While a call is on the engine reads `GET /v1/calls` this often itself: an app woken by a push has no inbox loop, and an answer elsewhere has to stop the ringing soon. */
    const val WATCH_INTERVAL_MS = 1_500L
    /** How long the line of a call that ended without a word waits for the broker's. */
    const val OUTCOME_WAIT_MS = 3_000L
    /** The broker ends a ringing call after 60 s; a device that cannot hear it say so stops ringing by itself. */
    const val RING_LIMIT_MS = 75_000L
    /** A push rang: its invite has to be here and verified within this. */
    const val PUSH_CONFIRM_MS = 10_000L
    /** The other side is in the room without a microphone track this long: its microphone is off. */
    const val PEER_MICROPHONE_GRACE_MS = 3_000L
    /** A peer that leaves a call which can have video may only be joining again, with a token that allows its camera. */
    const val PEER_RETURN_WINDOW_MS = 8_000L
    /** How long LiveKit may take to tell this device that it may publish its camera. */
    const val CAMERA_PERMISSION_WAIT_MS = 3_000L
    /** A connection lost this long pauses the picture on screen. */
    const val PICTURE_LOST_GRACE_MS = 5_000L
    const val VIDEO_NOTICE_MS = 5_000L

    /** docs/protocol.md `accepts_calls`: a person can always be called, a bot only when it said it takes calls. */
    fun offersCall(isBot: Boolean, acceptsCalls: Boolean?): Boolean = !isBot || acceptsCalls == true
}

/** One call as the broker keeps it (docs/protocol.md "Calls"). */
internal data class TaoCallObject(
    val callId: String,
    val media: String,
    val state: String,
    val callerAccountId: String,
    val callerDeviceId: String,
    val calleeAccountId: String,
    val answeredDeviceId: String? = null,
    val endReason: String? = null,
    val revision: Long = 0,
    val ringExpiresAtMs: Long? = null,
    /** The sealed invite, only on the callee's side and only until the call ends. */
    val invite: JSONObject? = null,
    /** Which sides said that they can show and send video. */
    val callerVideo: Boolean = false,
    val calleeVideo: Boolean = false
) {
    val isRinging: Boolean get() = state == "ringing"
    val isActive: Boolean get() = state == "active"
    val isEnded: Boolean get() = state == "ended"

    companion object {
        fun fromJson(json: JSONObject) = TaoCallObject(
            callId = json.getString("call_id"),
            media = json.optString("media", TaoCalls.AUDIO),
            state = json.getString("state"),
            callerAccountId = json.getString("caller_account_id"),
            callerDeviceId = json.word("caller_device_id").orEmpty(),
            calleeAccountId = json.getString("callee_account_id"),
            answeredDeviceId = json.word("answered_device_id"),
            endReason = json.word("end_reason"),
            revision = json.optLong("revision", 0),
            ringExpiresAtMs = if (json.isNull("ring_expires_at_ms")) null else json.optLong("ring_expires_at_ms"),
            invite = json.optJSONObject("invite"),
            callerVideo = json.optBoolean("caller_video", false),
            calleeVideo = json.optBoolean("callee_video", false)
        )

        /** `calls` of `GET /v1/calls` or of an inbox poll; one that cannot be read costs only itself. Null when there is no list. */
        fun list(json: JSONObject): List<TaoCallObject>? {
            val calls = json.optJSONArray("calls") ?: return null
            return (0 until calls.length()).mapNotNull { index ->
                try { calls.optJSONObject(index)?.let(::fromJson) } catch (_: org.json.JSONException) { null }
            }
        }
    }
}

/** What `POST /v1/calls`, `/answer` and `/video` return: the call and the way into its room. */
internal data class TaoCallJoin(val call: TaoCallObject, val url: String, val token: String,
                                /** `/video` only. False: this device has to join the room again with this answer's token. */
                                val cameraGranted: Boolean) {
    companion object {
        fun fromJson(json: JSONObject): TaoCallJoin {
            val livekit = json.getJSONObject("livekit")
            return TaoCallJoin(TaoCallObject.fromJson(json.getJSONObject("call")), livekit.getString("url"), livekit.getString("token"),
                json.optBoolean("camera_granted", false))
        }
    }
}

/**
 * The invite's plaintext: the call it belongs to and the key its media is encrypted with. Its `media` is the
 * caller's own word for what rings; the call object's is the broker's.
 */
internal data class TaoCallInvite(val callId: String, val media: String, val key: String) {
    fun toJson(): String = JSONObject().put("version", "v1").put("kind", TaoCalls.INVITE_KIND)
        .put("call_id", callId).put("media", media).put("key", key).toString()

    override fun toString() = "TaoCallInvite($callId, $media)"

    companion object {
        /** The invite in `plaintext`, which the host opened out of a verified envelope of the call's caller, when it is one for `callId`. */
        fun fromJson(plaintext: String, callId: String): TaoCallInvite? {
            val json = try { JSONObject(plaintext) } catch (_: org.json.JSONException) { return null }
            if (json.word("version") != "v1" || json.word("kind") != TaoCalls.INVITE_KIND || json.word("call_id") != callId) return null
            val key = json.word("key")?.takeIf(String::isNotEmpty) ?: return null
            return TaoCallInvite(callId, json.word("media") ?: TaoCalls.AUDIO, key)
        }

        /** 32 random bytes, base64url without padding. */
        fun newKey(): String = ByteArray(32).also(java.security.SecureRandom()::nextBytes).let { bytes ->
            java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(bytes).also { bytes.fill(0) }
        }
    }
}

/**
 * The `call` object of the message a caller writes into the chat once a call is over (docs/protocol.md "The call
 * in the chat").
 */
internal data class TaoCallRecord(
    val callId: String,
    val media: String,
    /** `answered`, or how a call that never got an answer ended. */
    val outcome: String,
    /** The talk time, only for `answered`. */
    val durationMs: Long? = null
) {
    val isVideo: Boolean get() = media == TaoCalls.VIDEO
    val isAnswered: Boolean get() = outcome == "answered"
    /** The callee did not pick up: the message to them is the missed-call notification. */
    val isMissedByCallee: Boolean get() = outcome == "missed" || outcome == "cancelled"

    /** The message's `text`, for a client that does not know `call`; one that does never shows it. */
    val fallbackText: String get() {
        val icon = if (isVideo) "📹" else "📞"
        return "$icon " + when (outcome) {
            "answered" -> if (isVideo) "Video call · ${durationText(durationMs ?: 0)}" else "Call · ${durationText(durationMs ?: 0)}"
            "missed", "cancelled" -> if (isVideo) "Missed video call" else "Missed call"
            "declined" -> if (isVideo) "Declined video call" else "Declined call"
            "busy" -> "Busy"
            else -> if (isVideo) "Video call failed" else "Call failed"
        }
    }

    /**
     * The call's line in the chat, from this side's point of view (docs/client-ui.md §4.19.1, §4.19.2). `outgoing`
     * is the message's direction, which only the caller writes. `words` gives a string of the app.
     */
    fun line(outgoing: Boolean, words: (Int, Array<out Any>) -> String): String {
        fun word(id: Int, vararg arguments: Any) = words(id, arguments)
        val time = durationText(durationMs ?: 0)
        val text = when {
            isAnswered -> word(if (isVideo) R.string.call_line_video else if (outgoing) R.string.call_line_out else R.string.call_line_in, time)
            outgoing && outcome == "missed" -> word(R.string.call_no_answer)
            outgoing && outcome == "cancelled" -> word(R.string.call_line_cancelled)
            outgoing && outcome == "declined" -> word(R.string.call_declined)
            outgoing && outcome == "busy" -> word(R.string.call_busy)
            isMissedByCallee || outcome == "busy" -> word(if (isVideo) R.string.call_line_video_missed else R.string.call_line_missed)
            outcome == "declined" -> word(if (isVideo) R.string.call_line_video_declined else R.string.call_line_declined_here)
            else -> word(if (isVideo) R.string.call_line_video_failed else R.string.call_failed)
        }
        return (if (isVideo) "📹 " else "📞 ") + text
    }

    fun toJson(): JSONObject = JSONObject().put("call_id", callId).put("media", media).put("outcome", outcome)
        .apply { durationMs?.let { put("duration_ms", it) } }

    companion object {
        /** Read leniently: a malformed one costs the call line, never the message, which then shows its fallback text. */
        fun fromJson(json: JSONObject?): TaoCallRecord? {
            if (json == null) return null
            return TaoCallRecord(
                callId = json.word("call_id") ?: return null,
                media = json.word("media") ?: return null,
                outcome = json.word("outcome") ?: return null,
                durationMs = when (val value = json.opt("duration_ms")) { is Int -> value.toLong(); is Long -> value; else -> null }
            )
        }

        /** "3:24", or "1:02:03" past an hour. */
        fun durationText(milliseconds: Long): String {
            val seconds = maxOf(0, milliseconds / 1000)
            val hours = seconds / 3600
            return if (hours > 0) String.format(java.util.Locale.ROOT, "%d:%02d:%02d", hours, seconds / 60 % 60, seconds % 60)
            else String.format(java.util.Locale.ROOT, "%d:%02d", seconds / 60, seconds % 60)
        }
    }
}

private fun JSONObject.word(key: String): String? = opt(key) as? String

/** The body of `POST /v1/calls`: this device can show and send video, with a camera or without one. */
internal fun taoCallStartBody(invite: TaoCallInvite, envelope: JSONObject): JSONObject =
    JSONObject().put("call_id", invite.callId).put("media", invite.media).put("invite", envelope).put("video", true)

/**
 * The `call_summary` of a bot's message after a call it answered (docs/protocol.md "The call summary"); the
 * message's `text` is the summary itself.
 */
internal data class TaoCallSummary(
    val callId: String,
    val durationMs: Long? = null,
    /** The `client_message_id`s of what the bot showed during the call, in the order it did. */
    val artifacts: List<String> = emptyList()
) {
    fun toJson(): JSONObject = JSONObject().put("call_id", callId).put("artifacts", org.json.JSONArray(artifacts))
        .apply { durationMs?.let { put("duration_ms", it) } }

    companion object {
        private const val ARTIFACT_LIMIT = 50

        fun fromJson(json: JSONObject?): TaoCallSummary? {
            if (json == null) return null
            val listed = json.optJSONArray("artifacts")
            return TaoCallSummary(
                callId = json.word("call_id").orEmpty(),
                durationMs = when (val value = json.opt("duration_ms")) { is Int -> value.toLong(); is Long -> value; else -> null },
                artifacts = (0 until (listed?.length() ?: 0)).mapNotNull { listed!!.opt(it) as? String }.filter(String::isNotEmpty).take(ARTIFACT_LIMIT)
            )
        }
    }
}

/** `in_call.call_id` of a message, which never goes with a call record or a summary (docs/protocol.md "Messages in a call"). */
internal fun taoInCallId(json: JSONObject): String? =
    if (json.has("call") || json.optJSONObject("call_summary") != null) null
    else json.optJSONObject("in_call")?.word("call_id")?.takeIf(String::isNotEmpty)
