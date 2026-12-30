package team.oranges.tao

import org.json.JSONObject

/**
 * The order of updates to one message (docs/protocol.md "Reactions, Edits, Read Receipts, and
 * Streaming"), on the shared vectors `Bot/tests/update_order_vectors.json`.
 *
 * An update's key is `(t, messageId)`: `t` is the payload's `edited_at` or `reacted_at`, else the
 * envelope's signed `sent_at`; `messageId` is the envelope's transport id — "" for a change made on
 * this device, keyed before its copies come back. Keys compare `t` first, then the id byte for byte.
 */
internal data class TaoUpdateKey(val at: Long, val messageId: String) : Comparable<TaoUpdateKey> {
    override fun compareTo(other: TaoUpdateKey): Int {
        if (at != other.at) return at.compareTo(other.at)
        val mine = messageId.encodeToByteArray()
        val theirs = other.messageId.encodeToByteArray()
        for (index in 0 until minOf(mine.size, theirs.size)) {
            val difference = (mine[index].toInt() and 0xFF) - (theirs[index].toInt() and 0xFF)
            if (difference != 0) return difference
        }
        return mine.size - theirs.size
    }

    companion object {
        /**
         * A received update's key: its payload time when it has one, else its envelope's, in
         * milliseconds (an older sender's seconds normalized, as the Apple clients do).
         */
        fun of(payloadAt: Long?, envelopeSentAt: Long, envelopeId: String) =
            TaoUpdateKey(taoTimestampMillis(payloadAt ?: envelopeSentAt), envelopeId)

        /** A change made here: the time its payload carries, before any copy of it has a transport id. */
        fun local(at: Long) = TaoUpdateKey(taoTimestampMillis(at), "")
    }
}

/** The latest add or remove of one reactor's emoji on a message: a remove stays as a tombstone, so an older add never returns. */
internal data class TaoReactionMark(val key: TaoUpdateKey, val added: Boolean)

/** A reactor's emoji as [TaoMessage.reactionMarks] keys it. */
internal fun taoReactionSlot(reactor: String, emoji: String): String = "$reactor\n$emoji"

/**
 * The message with `reactor`'s `emoji` added or removed at `key`, or itself when it holds a later
 * (or the same) mark for that reactor and emoji. A message kept before the marks has none: its first
 * update applies.
 */
internal fun TaoMessage.reacting(reactor: String, emoji: String, add: Boolean, key: TaoUpdateKey): TaoMessage {
    val slot = taoReactionSlot(reactor, emoji)
    reactionMarks[slot]?.let { if (key <= it.key) return this }
    val reactors = reactions[emoji].orEmpty().let { if (add) it + reactor else it - reactor }
    return copy(
        reactions = if (reactors.isEmpty()) reactions - emoji else reactions + (emoji to reactors),
        reactionMarks = reactionMarks + (slot to TaoReactionMark(key, add))
    )
}

/** The marks as the store keeps them: slot → `{"at", "id", "added"}`. */
internal fun taoReactionMarksJson(marks: Map<String, TaoReactionMark>): JSONObject = JSONObject().apply {
    marks.forEach { (slot, mark) -> put(slot, JSONObject().put("at", mark.key.at).put("id", mark.key.messageId).put("added", mark.added)) }
}

internal fun taoReactionMarks(json: JSONObject?): Map<String, TaoReactionMark> {
    json ?: return emptyMap()
    return json.keys().asSequence().mapNotNull { slot ->
        val mark = json.optJSONObject(slot) ?: return@mapNotNull null
        slot to TaoReactionMark(TaoUpdateKey(mark.optLong("at"), mark.optString("id")), mark.optBoolean("added"))
    }.toMap()
}

/**
 * Where a stream that numbers its deltas stands (docs/protocol.md "Streaming"): the next `seq` it
 * applies and the deltas that came early, waiting for the gap before them. Kept with the message.
 */
internal data class TaoStreamOrder(val nextSeq: Long = 1, val waiting: Map<Long, String> = emptyMap()) {
    fun toJson(): JSONObject = JSONObject().put("next_seq", nextSeq)
        .put("waiting", JSONObject().apply { waiting.forEach { (seq, delta) -> put(seq.toString(), delta) } })

    companion object {
        fun fromJson(json: JSONObject?): TaoStreamOrder? {
            json ?: return null
            val waiting = json.optJSONObject("waiting")
            return TaoStreamOrder(json.optLong("next_seq", 1).coerceAtLeast(1),
                waiting?.keys()?.asSequence()?.mapNotNull { key -> key.toLongOrNull()?.let { it to waiting.optString(key) } }?.toMap().orEmpty())
        }
    }
}

/**
 * A still-streaming message with one delta applied: without `seq` it appends as it arrives; with one,
 * in order from 1 — an early one waits for the gap before it, and a repeat (below the next, or
 * already waiting) changes nothing. A finished stream takes no delta at all.
 */
internal fun TaoMessage.appendingDelta(delta: String, seq: Long?): TaoMessage {
    if (!streaming) return this
    if (seq == null) return copy(text = text + delta)
    val order = streamOrder ?: TaoStreamOrder()
    if (seq < order.nextSeq || seq in order.waiting) return this
    val waiting = order.waiting.toMutableMap().apply { put(seq, delta) }
    var next = order.nextSeq
    val appended = StringBuilder(text)
    while (true) {
        val due = waiting.remove(next) ?: break
        appended.append(due)
        next++
    }
    return copy(text = appended.toString(), streamOrder = TaoStreamOrder(next, waiting))
}

/** A still-streaming message finished by `done`, with its whole text when the `done` carries one; a finished one stays as it is. */
internal fun TaoMessage.finishingStream(finalText: String?): TaoMessage =
    if (!streaming) this else copy(text = finalText ?: text, streaming = false, streamOrder = streamOrder?.copy(waiting = emptyMap()))
