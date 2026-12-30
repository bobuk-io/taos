package team.oranges.tao

/** A bot-provided button (docs/protocol.md, `:::[Title|chat text=>message text]`). */
internal data class TaoMessageButton(val title: String, val chatText: String, val messageText: String) {
    /** The instance a Mini App button opens, when it is one (`=>tao-mini-app:<id>`). */
    val miniAppInstanceId: String?
        get() = messageText.removePrefix(MINI_APP_PREFIX).takeIf { messageText.startsWith(MINI_APP_PREFIX) && it.matches(MINI_APP_ID) }

    private companion object {
        const val MINI_APP_PREFIX = "tao-mini-app:"
        val MINI_APP_ID = Regex("[A-Za-z0-9_-]{8,128}")
    }
}

/**
 * The buttons a message offers: a Mini App's (`tao-mini-app:`) only when a bot wrote it — a
 * person's message never opens a Mini App; every other button as it came.
 */
internal fun taoOfferedButtons(buttons: List<TaoMessageButton>, authorIsBot: Boolean): List<TaoMessageButton> =
    if (authorIsBot) buttons else buttons.filter { it.miniAppInstanceId == null }

/** Whether `message` was written by a bot: the bot of a direct chat, or the group's bot (`groupBot`). */
internal fun taoAuthorIsBot(message: TaoMessage, chat: TaoContact, groupBot: String?): Boolean = when {
    message.outgoing -> false
    taoIsSharedChat(chat.accountId) -> groupBot != null && message.authorId == groupBot
    else -> chat.isBot
}

/**
 * A message's visible text and the buttons under it: every `:::` run of `[...]` specs becomes
 * buttons and leaves the text. The port of the Apple clients' `TaoParsedMessage.parse`.
 */
internal data class TaoParsedMessage(val text: String, val buttons: List<TaoMessageButton>) {
    companion object {
        fun parse(source: String): TaoParsedMessage {
            var remaining = source
            val visible = StringBuilder()
            val buttons = mutableListOf<TaoMessageButton>()
            while (true) {
                val marker = remaining.indexOf(":::")
                if (marker < 0) break
                visible.append(remaining, 0, marker)
                val tail = remaining.substring(marker + 3)
                val (parsed, consumed) = buttonRun(tail)
                if (parsed.isEmpty()) {
                    visible.append(":::")
                    remaining = tail
                    continue
                }
                buttons += parsed
                remaining = tail.substring(consumed)
            }
            visible.append(remaining)
            val text = visible.toString().replace("\n\n\n", "\n\n").trim()
            return TaoParsedMessage(text, buttons)
        }

        private fun buttonRun(source: String): Pair<List<TaoMessageButton>, Int> {
            var index = 0
            val buttons = mutableListOf<TaoMessageButton>()
            while (index < source.length) {
                while (index < source.length && source[index].isWhitespace()) index++
                if (index >= source.length || source[index] != '[') break
                val close = source.indexOf(']', index + 1)
                if (close < 0) break
                spec(source.substring(index + 1, close))?.let(buttons::add)
                index = close + 1
            }
            return buttons to index
        }

        private fun spec(source: String): TaoMessageButton? {
            val trimmed = source.trim()
            if (trimmed.isEmpty()) return null
            val (titleSource, textSource) = splitOnce(trimmed, "|")
            val (titlePart, titleTarget) = splitOnce(titleSource, "=>")
            val title = titlePart.trim()
            if (title.isEmpty()) return null
            if (textSource != null) {
                val (chatPart, messagePart) = splitOnce(textSource, "=>")
                val chatText = chatPart.trim()
                return TaoMessageButton(title, chatText, (messagePart ?: chatText).trim())
            }
            return TaoMessageButton(title, title, (titleTarget ?: title).trim())
        }

        private fun splitOnce(source: String, separator: String): Pair<String, String?> {
            val at = source.indexOf(separator)
            return if (at < 0) source to null else source.substring(0, at) to source.substring(at + separator.length)
        }
    }
}
