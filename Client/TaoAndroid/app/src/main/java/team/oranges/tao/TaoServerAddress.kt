package team.oranges.tao

/**
 * A server's address (docs/client.md "The server's address", docs/protocol.md "The broker's public
 * address"): an `https://` origin — scheme, host and an optional port, nothing else. `http://` only
 * for this machine (`localhost`, `127.0.0.1`, `[::1]`) or the emulator's host `10.0.2.2`, and only in a
 * debug build. Addresses are compared normalized: lowercase scheme and host, no default port, no
 * trailing `/`. tao-core's `normalize_server_origin` reads a transfer payload's `server_url` the same way.
 */
internal object TaoServerAddress {
    private val LOCAL_HOSTS = setOf("localhost", "127.0.0.1", "[::1]", "10.0.2.2")

    /** `value` as a normalized origin, or null when it is not one this build may connect to. */
    fun normalize(value: String, allowLocalHttp: Boolean = BuildConfig.DEBUG): String? {
        val trimmed = value.trim()
        val separator = trimmed.indexOf("://").takeIf { it > 0 } ?: return null
        val scheme = trimmed.substring(0, separator).lowercase()
        if (scheme != "https" && scheme != "http") return null
        val authority = trimmed.substring(separator + 3).removeSuffix("/")
        if (authority.isEmpty() || authority.any { it in "/?#@\\" || it.isWhitespace() || it.isISOControl() }) return null
        val host: String
        val port: String?
        if (authority.startsWith("[")) {
            val close = authority.indexOf(']').takeIf { it > 1 } ?: return null
            val inside = authority.substring(1, close)
            if (!inside.all { it.isHexDigitOrColonOrDot() }) return null
            host = "[" + inside.lowercase() + "]"
            val tail = authority.substring(close + 1)
            port = when {
                tail.isEmpty() -> null
                tail.startsWith(":") -> tail.substring(1)
                else -> return null
            }
        } else {
            val colon = authority.lastIndexOf(':')
            val name = if (colon >= 0) authority.substring(0, colon) else authority
            port = if (colon >= 0) authority.substring(colon + 1) else null
            if (name.isEmpty() || name.startsWith(".") || name.startsWith("-") ||
                !name.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '.' || it == '-' }) return null
            host = name.lowercase()
        }
        val number = port?.let { digits ->
            if (digits.isEmpty() || digits.length > 5 || !digits.all { it in '0'..'9' }) return null
            digits.toInt().takeIf { it in 1..65535 } ?: return null
        }
        if (scheme == "http" && (!allowLocalHttp || host !in LOCAL_HOSTS)) return null
        val defaultPort = if (scheme == "https") 443 else 80
        return if (number != null && number != defaultPort) "$scheme://$host:$number" else "$scheme://$host"
    }

    /** Whether two addresses name the same origin; an address that is none matches nothing. */
    fun same(a: String?, b: String?): Boolean {
        val left = a?.let { normalize(it, allowLocalHttp = true) } ?: return false
        return left == b?.let { normalize(it, allowLocalHttp = true) }
    }

    /** The host (and a port other than the default) a person reads to know where the account lives. */
    fun displayHost(serverUrl: String): String =
        (normalize(serverUrl, allowLocalHttp = true) ?: serverUrl.trim()).substringAfter("://")

    private fun Char.isHexDigitOrColonOrDot() = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F' || this == ':' || this == '.'
}
