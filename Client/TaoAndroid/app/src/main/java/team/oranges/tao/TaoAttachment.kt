package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject

/** A video's first frame (docs/protocol.md "Video attachments"): a small JPEG inside the message, shown before anything is downloaded. */
internal data class TaoPoster(val mimeType: String, val data: String) {
    companion object {
        /** A sender's poster is a few tens of KB; one the size of a photo is no poster. */
        const val MAX_BYTES = 512 * 1024
    }
}

internal data class TaoAttachment(
    val kind: String, val filename: String, val mimeType: String, val data: String = "",
    val documentType: String? = null, val description: String? = null, val blob: TaoBlobDescriptor? = null,
    /** How many bytes the store keeps for a [STORED] marker: the file chip shows it. Never on the wire. */
    val storedSize: Long? = null,
    /** A video's first frame, its length and its size as displayed (docs/protocol.md "Video attachments"); null when the sender gave none. */
    val poster: TaoPoster? = null,
    val durationMs: Long? = null,
    val width: Int? = null,
    val height: Int? = null
) {
    /** Inline bytes that live in the store only: the chats in memory keep this marker, not the base64. */
    val isStoredInline: Boolean get() = data == STORED

    /** The file's size in bytes, when this copy knows it: a blob says so, inline bytes are counted. */
    val sizeBytes: Long?
        get() = blob?.sizeBytes ?: storedSize ?: data.takeIf { it.isNotEmpty() && !isStoredInline }?.let(TaoBlobCrypto::decodedSize)

    /** This attachment as the chats in memory hold it: inline bytes stay in the store. */
    fun compacted(): TaoAttachment =
        if (blob == null && data.isNotEmpty() && data != STORED) copy(data = STORED, storedSize = TaoBlobCrypto.decodedSize(data)) else this

    fun toJson() = JSONObject().put("kind", kind).put("filename", filename).put("mime_type", mimeType).put("data", data)
        .apply {
            documentType?.let { put("document_type", it) }
            description?.let { put("description", it) }
            blob?.let { b -> b.validate(); put("blob", b.toJson()) }
            poster?.let { put("poster", JSONObject().put("mime_type", it.mimeType).put("data", it.data)) }
            durationMs?.let { put("duration_ms", it) }
            width?.let { put("width", it) }
            height?.let { put("height", it) }
        }
    companion object {
        const val STORED = "\u0000stored"
        /** A side longer than any screen or encoder is no size worth laying a bubble out by. */
        private const val MAX_SIDE = 16384L

        fun fromJson(json: JSONObject): TaoAttachment {
            val blob = json.optJSONObject("blob")?.let { TaoBlobDescriptor.fromJson(it).also(TaoBlobDescriptor::validate) }
            // The video fields are hints for the bubble: one that makes no sense is left out, never the attachment.
            val poster = json.optJSONObject("poster")?.let { poster ->
                val data = poster.optString("data")
                TaoPoster(poster.optString("mime_type").ifEmpty { "image/jpeg" }, data)
                    .takeIf { data.isNotEmpty() && TaoBlobCrypto.decodedSize(data) <= TaoPoster.MAX_BYTES }
            }
            fun number(key: String) = (json.opt(key) as? Number)?.toLong()
            return TaoAttachment(json.getString("kind"), json.optString("filename"), json.optString("mime_type"), json.optString("data"),
                json.optString("document_type").takeIf(String::isNotEmpty), json.optString("description").takeIf(String::isNotEmpty), blob,
                poster = poster,
                durationMs = number("duration_ms")?.takeIf { it >= 0 },
                width = number("width")?.takeIf { it in 1..MAX_SIDE }?.toInt(),
                height = number("height")?.takeIf { it in 1..MAX_SIDE }?.toInt())
        }
        fun decode(array: JSONArray?): List<TaoAttachment> = if (array == null) emptyList() else (0 until array.length()).map { fromJson(array.getJSONObject(it)) }
        fun encode(attachments: List<TaoAttachment>) = JSONArray().apply { attachments.forEach { put(it.toJson()) } }
    }
}
