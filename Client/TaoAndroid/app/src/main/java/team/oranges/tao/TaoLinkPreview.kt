package team.oranges.tao

import java.net.IDN
import java.net.InetAddress
import java.net.URL
import java.net.URLDecoder

/*
 * Link previews made by the device that shows the message (docs/client.md "Link previews",
 * docs/protocol.md "Link Previews"): the pure rules, which run the shared vectors
 * (Client/tao-core/tests/vectors/link_preview.json). TaoLinkFetcher.kt goes to the network by them.
 */

/** `\s` as the other clients read it: Unicode's spaces too, whichever regex engine runs (the JVM's `\s` is ASCII only). */
private const val SPACES = "\\s\\u0085\\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000"

private fun isSpace(char: Char): Boolean = char.isWhitespace() || char == '\u0085' || char == '\u00A0' || char == '\u202F' || char == '\u2007'

/** Which link of a text gets a preview (vectors `candidates`). */
internal object TaoLinkCandidate {
    const val MAX_LENGTH = 2048
    private val fenced = Regex("```[\\s\\S]*?(?:```|$)")
    private val inlineCode = Regex("(`+)[\\s\\S]*?\\1")
    private val markdownImage = Regex("!\\[[^\\]]*\\]\\([^)$SPACES]*\\)")
    private val markdownLink = Regex("\\[[^\\]]*\\]\\(([^)$SPACES]+)\\)")
    private val bare = Regex("https://[^$SPACES<>\"]+")
    private val blockedSuffixes = listOf(".local", ".internal", ".lan", ".home.arpa")

    private fun mask(text: String, pattern: Regex): String = pattern.replace(text) { " ".repeat(it.value.length) }

    private fun trim(url: String): String {
        var end = url.length
        while (end > 0) {
            val last = url[end - 1]
            val part = url.substring(0, end)
            if (last in ".,:;!?'\"" || (last == ')' && part.count { it == '(' } < part.count { it == ')' })) end-- else break
        }
        return url.substring(0, end)
    }

    /** The links written in `text` outside code, a markdown link's target or a bare `scheme://…` run, in order. */
    private fun links(text: String, bareLink: Regex): List<String> {
        if (!text.contains("://")) return emptyList()
        val source = mask(mask(mask(text, fenced), inlineCode), markdownImage)
        val found = markdownLink.findAll(source).map { it.range.first to it.groupValues[1] }.toMutableList()
        bareLink.findAll(mask(source, markdownLink)).forEach { found += it.range.first to trim(it.value) }
        return found.sortedBy { it.first }.map { it.second }
    }

    /** The first qualifying link of `text`. */
    fun first(text: String): String? = links(text, bare).firstOrNull(::qualifies)

    private val bareWeb = Regex("https?://[^$SPACES<>\"]+", RegexOption.IGNORE_CASE)

    /** The first link of `text` a browser opens, for the message menu's Copy Link and Open in Browser: any `http(s)` address, a card or not. */
    fun firstWeb(text: String): String? = links(text, bareWeb).firstOrNull(::taoIsWebLink)

    /** The host of an `https://` link that may be previewed, lowercased without a trailing dot. */
    fun previewHost(url: String): String? {
        if (url.length > MAX_LENGTH || !url.startsWith("https://")) return null
        val authority = url.substring("https://".length).takeWhile { it !in "/?#\\" }
        if ('@' in authority || authority.startsWith("[")) return null
        val colon = authority.lastIndexOf(':')
        if (colon >= 0 && authority.substring(colon + 1) != "443") return null
        val host = (if (colon >= 0) authority.substring(0, colon) else authority).lowercase().trimEnd('.')
        // What still has a colon is an IPv6 literal written without its brackets.
        if (host.isEmpty() || ':' in host || TaoPublicAddress.isIPv4Literal(host)) return null
        val labels = host.split('.')
        if (labels.size < 2 || labels.any(String::isEmpty)) return null
        if (blockedSuffixes.any(host::endsWith)) return null
        return host
    }

    fun qualifies(url: String): Boolean = previewHost(url) != null

    /** The domain line of a card: the host without `www.`. */
    fun displayHost(url: String): String = (previewHost(url) ?: TaoYouTubeLink.host(url) ?: url).removePrefix("www.")
}

/** An address a browser may be handed: `http(s)` with a host, never `file:`, `intent:`, `javascript:` and the like. */
internal fun taoIsWebLink(url: String): Boolean {
    val scheme = url.substringBefore("://", "").lowercase()
    return (scheme == "http" || scheme == "https") && !TaoYouTubeLink.host(url).isNullOrEmpty()
}

/** The video a link points at (vectors `youtube`). */
internal data class TaoYouTubeLink(val id: String, val start: Int? = null) {
    /** The video's page, for Open in YouTube. */
    val watchUrl: String get() = "https://www.youtube.com/watch?v=$id" + (start?.let { "&t=${it}s" } ?: "")

    /** "1:30", "1:02:03"; null at the beginning. */
    val startLabel: String? get() {
        val seconds = start?.takeIf { it > 0 } ?: return null
        val h = seconds / 3600
        val m = seconds % 3600 / 60
        val s = seconds % 60
        fun two(n: Int) = n.toString().padStart(2, '0')
        return if (h > 0) "$h:${two(m)}:${two(s)}" else "$m:${two(s)}"
    }

    companion object {
        /** The longest start a link may ask for, a day; a larger one, or one too large to count, is no start. */
        const val MAX_START_SECONDS = 24 * 3600L
        private val hosts = setOf("youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
            "youtube-nocookie.com", "www.youtube-nocookie.com")
        private val idPattern = Regex("[A-Za-z0-9_-]{11}")
        private val timePattern = Regex("(?:([0-9]+)h)?(?:([0-9]+)m)?(?:([0-9]+)s)?")
        private val digits = Regex("[0-9]+")

        fun host(url: String): String? {
            val scheme = url.indexOf("://").takeIf { it >= 0 } ?: return null
            val authority = url.substring(scheme + 3).takeWhile { it !in "/?#\\" }.substringAfterLast('@')
            return (if (authority.startsWith("[")) authority else authority.substringBeforeLast(':')).lowercase()
        }

        private fun decode(value: String): String = try { URLDecoder.decode(value, "UTF-8") } catch (_: IllegalArgumentException) { value }

        private fun queryItems(query: String): Map<String, String> {
            val items = LinkedHashMap<String, String>()
            for (pair in query.split('&')) {
                val value = pair.substringAfter('=', "")
                if (value.isNotEmpty()) items.putIfAbsent(decode(pair.substringBefore('=')), decode(value))
            }
            return items
        }

        fun startSeconds(value: String?): Int? {
            if (value.isNullOrEmpty()) return null
            val total = if (digits.matches(value)) value.toLongOrNull() else {
                val match = timePattern.matchEntire(value) ?: return null
                var sum = 0L
                for ((group, unit) in listOf(1 to 3600L, 2 to 60L, 3 to 1L)) {
                    val text = match.groupValues[group]
                    if (text.isEmpty()) continue
                    // Past a day in one unit is already no start, so the products and their sum always fit.
                    val number = text.toLongOrNull()?.takeIf { it <= MAX_START_SECONDS } ?: return null
                    sum += number * unit
                }
                sum
            }
            return total?.takeIf { it <= MAX_START_SECONDS }?.toInt()
        }

        /** `http://` counts for the player, never for a card. */
        fun parse(url: String): TaoYouTubeLink? {
            val scheme = url.substringBefore("://", "").lowercase()
            if (scheme != "http" && scheme != "https") return null
            val host = host(url) ?: return null
            val rest = url.substringAfter("://").dropWhile { it !in "/?#\\" }.substringBefore('#')
            val path = rest.substringBefore('?')
            val items = queryItems(rest.substringAfter('?', ""))
            val segments = path.split('/').filter(String::isNotEmpty)
            val video = when {
                host == "youtu.be" -> segments.singleOrNull()
                host !in hosts -> null
                path == "/watch" -> items["v"]
                segments.size == 2 && segments[0] in setOf("shorts", "live", "embed") -> segments[1]
                else -> null
            }
            if (video == null || !idPattern.matches(video)) return null
            return TaoYouTubeLink(video, startSeconds(items["t"] ?: items["start"]))
        }
    }
}

/** What a page says about itself. `siteName` is never the card's domain line: that is always the link's host. */
internal data class TaoLinkPreviewFields(val title: String?, val description: String?, val siteName: String?, val image: String?)

/** The card's fields out of a page (vectors `html`). */
internal object TaoLinkPreviewHtml {
    private val meta = Regex("<meta\\b([^>]*)>", RegexOption.IGNORE_CASE)
    private val attribute = Regex("([a-zA-Z_:-]+)[$SPACES]*=[$SPACES]*(?:\"([^\"]*)\"|'([^']*)'|([^$SPACES\"'>]+))")
    private val titleTag = Regex("<title\\b[^>]*>([\\s\\S]*?)</title>", RegexOption.IGNORE_CASE)
    private val entity = Regex("&(#[0-9]+|#[xX][0-9a-fA-F]+|amp|lt|gt|quot|apos|nbsp);")
    private val whitespace = Regex("[$SPACES]+")
    private val named = mapOf("amp" to "&", "lt" to "<", "gt" to ">", "quot" to "\"", "apos" to "'", "nbsp" to "\u00A0")

    fun decode(value: String): String = entity.replace(value) { match ->
        val name = match.groupValues[1]
        val code = when {
            name.startsWith("#x", ignoreCase = true) -> name.substring(2).toIntOrNull(16)
            name.startsWith("#") -> name.substring(1).toIntOrNull()
            else -> return@replace named.getValue(name)
        }
        if (code != null && Character.isValidCodePoint(code) && code !in 0xD800..0xDFFF) String(Character.toChars(code)) else match.value
    }

    /** Entities decoded, whitespace folded, cut to `limit` code points. */
    fun clean(value: String?, limit: Int): String? {
        val folded = whitespace.replace(decode(value ?: return null), " ").trim(::isSpace)
        if (folded.isEmpty()) return null
        if (folded.codePointCount(0, folded.length) <= limit) return folded
        return folded.substring(0, folded.offsetByCodePoints(0, limit - 1)).trimEnd(::isSpace) + "…"
    }

    fun parse(html: String, baseUrl: String): TaoLinkPreviewFields {
        val head = html.indexOf("</head>", ignoreCase = true).let { if (it >= 0) html.substring(0, it) else html }
        val metas = HashMap<String, String>()
        for (match in meta.findAll(head)) {
            val values = HashMap<String, String>()
            for (found in attribute.findAll(match.groupValues[1])) {
                values[found.groupValues[1].lowercase()] = (2..4).firstNotNullOfOrNull { found.groups[it]?.value }.orEmpty()
            }
            val key = (values["property"] ?: values["name"]).orEmpty().lowercase()
            val content = values["content"].orEmpty()
            if (key.isNotEmpty() && !content.all(::isSpace)) metas.putIfAbsent(key, content)
        }
        fun first(vararg keys: String) = keys.firstNotNullOfOrNull(metas::get)
        val title = first("og:title", "twitter:title") ?: titleTag.find(head)?.groupValues?.get(1)?.takeUnless { it.all(::isSpace) }
        val image = first("og:image:secure_url", "og:image", "twitter:image")
            ?.let { taoResolveUrl(baseUrl, decode(it).trim(::isSpace)) }?.takeIf { it.startsWith("https://") }
        return TaoLinkPreviewFields(clean(title, 200), clean(first("og:description", "twitter:description", "description"), 300),
            clean(first("og:site_name"), 100), image)
    }
}

/** `reference` against `base`, as a page's or a redirect's relative address is read; null when it is no address a stream opens. */
internal fun taoResolveUrl(base: String, reference: String): String? = try { URL(URL(base), reference).toString() } catch (_: Exception) { null }

/** Where a preview may connect to (vectors `addresses`): a public address, never the phone itself or its local network. */
internal object TaoPublicAddress {
    private val ipv4 = Regex("[0-9]{1,3}(\\.[0-9]{1,3}){3}")

    /** Four numbers with dots: an address whatever its numbers are, never a name to look up. */
    fun isIPv4Literal(host: String): Boolean = ipv4.matches(host)

    fun isPublic(address: InetAddress): Boolean = isPublic(address.address)

    fun isPublic(bytes: ByteArray): Boolean {
        val b = IntArray(bytes.size) { bytes[it].toInt() and 0xFF }
        return when (b.size) {
            4 -> isPublicV4(b)
            16 -> isPublicV6(b)
            else -> false
        }
    }

    private fun isPublicV4(b: IntArray): Boolean = when {
        b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224 -> false
        b[0] == 100 && b[1] in 64..127 -> false
        b[0] == 169 && b[1] == 254 -> false
        b[0] == 172 && b[1] in 16..31 -> false
        b[0] == 192 && b[1] == 168 -> false
        b[0] == 192 && b[1] == 0 && b[2] == 0 -> false
        b[0] == 198 && b[1] in 18..19 -> false
        else -> true
    }

    private fun isPublicV6(b: IntArray): Boolean {
        fun zeros(from: Int, until: Int) = (from until until).all { b[it] == 0 }
        fun v4(at: Int) = isPublicV4(b.copyOfRange(at, at + 4))
        return when {
            // ::, ::1 and every IPv4-compatible address: judged by the IPv4 one inside, and 0.0.0.0/8 is not public.
            zeros(0, 12) -> v4(12)
            zeros(0, 10) && b[10] == 0xFF && b[11] == 0xFF -> v4(12)
            b[0] and 0xFE == 0xFC || b[0] == 0xFF -> false
            b[0] == 0xFE && b[1] and 0x80 != 0 -> false
            b[0] == 0 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && zeros(4, 12) -> v4(12)
            b[0] == 0x20 && b[1] == 0x02 -> v4(2)
            else -> true
        }
    }
}

/**
 * An address the fetcher may ask, in the form its request goes in: the host in ASCII, everything a
 * request line cannot carry percent-encoded — so no address, wherever it came from, can add a line
 * of its own to the request.
 */
internal class TaoLinkTarget private constructor(val url: String, val host: String, val path: String) {
    companion object {
        private val hostName = Regex("[a-z0-9._-]+")

        fun of(url: String): TaoLinkTarget? {
            val written = TaoLinkCandidate.previewHost(url) ?: return null
            val host = try { IDN.toASCII(written, IDN.ALLOW_UNASSIGNED).lowercase() } catch (_: IllegalArgumentException) { return null }
            // The ASCII form is judged again: compatibility characters fold into others (`ⓛocal` into `local`).
            if (!hostName.matches(host) || TaoLinkCandidate.previewHost("https://$host") != host) return null
            val rest = url.substring("https://".length).dropWhile { it !in "/?#\\" }.substringBefore('#').replace('\\', '/')
            val path = encode(if (rest.startsWith("/")) rest else "/$rest")
            return TaoLinkTarget("https://$host$path", host, path)
        }

        private fun encode(path: String): String = buildString {
            for (byte in path.toByteArray(Charsets.UTF_8)) {
                val code = byte.toInt() and 0xFF
                if (code in 0x21..0x7E && code.toChar() !in "\"<>^`{|}") append(code.toChar()) else append('%').append("%02X".format(java.util.Locale.ROOT, code))
            }
        }
    }
}
