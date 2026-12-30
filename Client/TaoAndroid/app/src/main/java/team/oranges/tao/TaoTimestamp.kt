package team.oranges.tao

/** Signed wire values must stay raw; normalize only display/local ordering epochs. */
internal fun taoTimestampMillis(value: Long): Long =
    if (value < 100_000_000_000L) value * 1000 else value

internal fun taoOrderMessages(messages: List<TaoMessage>): List<TaoMessage> {
    val timed = messages.sortedWith(compareBy({ taoTimestampMillis(it.sentAt) }, { it.messageId }))
    var sequence = timed.firstOrNull()?.serverSequence ?: 0L
    var tie = 0
    return timed.map { message ->
        message.serverSequence?.let { sequence = it; tie = 0 } ?: run { tie++ }
        Triple(message, sequence, tie)
    }.sortedWith(compareBy({ it.second }, { it.third }, { taoTimestampMillis(it.first.sentAt) }, { it.first.messageId }))
        .map { it.first }
}
