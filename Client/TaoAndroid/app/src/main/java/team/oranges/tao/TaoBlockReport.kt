package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** `403 {"error":"blocked"}` (docs/protocol.md "Blocking"): final for the sender — never retried. */
internal val TaoServerException.isBlocked: Boolean get() = status == 403 && code == "blocked"

/** A message's status once the broker refused it with `403 blocked` (docs/client.md "Being blocked"): out of the outbox, no Retry. */
internal const val TAO_STATUS_BLOCKED = "blocked"

/** A message that did not go: refused for good (`failed`), by someone who blocked this account, or to a frozen one. */
internal val TaoMessage.undelivered: Boolean get() = status == "failed" || status == TAO_STATUS_BLOCKED || status == TAO_STATUS_FROZEN

/** The four reasons of a report (docs/protocol.md "Reports"), in the sheet's order. */
internal enum class TaoReportReason(val wire: String, val title: Int) {
    SPAM("spam", R.string.report_reason_spam),
    ABUSE("abuse", R.string.report_reason_abuse),
    ILLEGAL("illegal", R.string.report_reason_illegal),
    OTHER("other", R.string.report_reason_other)
}

/** One message as a report carries it: what this client shows of it, and its key when the client could prove it. */
internal data class TaoReportedMessage(
    val messageId: String,
    val text: String,
    val attachments: List<TaoAttachment>,
    val messageKey: String? = null
)

/** The most messages one report carries, and what each of its texts and the comment may hold. */
internal const val TAO_REPORT_MESSAGES = 20
internal const val TAO_REPORT_TEXT = 4000
internal const val TAO_REPORT_COMMENT = 2000

/**
 * The body of `POST /v1/reports` (docs/protocol.md "Reports"): a new lowercase `report_id`, the account,
 * the reason, the comment when there is one (at most 2000 characters), a Mini App's instance, and each
 * checked message — its transport id, the text as shown (at most 4000), each attachment's kind, file
 * name and type (never its bytes), and `message_key` when this client could derive it.
 */
internal fun taoReportBody(
    reportedAccountId: String,
    reason: TaoReportReason,
    comment: String,
    messages: List<TaoReportedMessage> = emptyList(),
    miniAppInstanceId: String? = null,
    reportId: String = UUID.randomUUID().toString().lowercase()
): JSONObject = JSONObject().apply {
    put("report_id", reportId)
    put("reported_account_id", reportedAccountId)
    put("reason", reason.wire)
    comment.trim().takeIf(String::isNotEmpty)?.let { put("comment", it.take(TAO_REPORT_COMMENT)) }
    miniAppInstanceId?.let { put("mini_app_instance_id", it) }
    put("messages", JSONArray(messages.take(TAO_REPORT_MESSAGES).map { message ->
        JSONObject().put("message_id", message.messageId).put("text", message.text.take(TAO_REPORT_TEXT))
            .put("attachments", JSONArray(message.attachments.map { JSONObject().put("kind", it.kind).put("filename", it.filename).put("mime_type", it.mimeType) }))
            .apply { message.messageKey?.let { put("message_key", it) } }
    }))
}

/**
 * The messages the report sheet offers (docs/client.md "Blocking and reporting"): the last 20 that
 * `reportedAccountId` sent in this chat, newest first — in We, the ones it wrote.
 */
internal fun taoReportCandidates(messages: List<TaoMessage>, reportedAccountId: String, we: Boolean): List<TaoMessage> =
    messages.filter { !it.outgoing && (if (we) it.authorId == reportedAccountId else it.contactId == reportedAccountId) }
        .takeLast(TAO_REPORT_MESSAGES).reversed()

/** Who a message's report names: its author in We, else the chat's contact. Null for one's own and for Saved Messages. */
internal fun taoReportedAccount(message: TaoMessage, ownAccountId: String?): String? = when {
    message.outgoing || message.contactId == ownAccountId -> null
    taoIsSharedChat(message.contactId) -> message.authorId
    else -> message.contactId
}
