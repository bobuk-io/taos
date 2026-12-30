package team.oranges.tao

import org.json.JSONObject
import java.net.URI
import java.net.URLDecoder
import java.security.MessageDigest
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * An invitation as a person brings it (docs/client.md "Registration by invitation", docs/protocol.md
 * "Invites"): a sealed `taos1:<base64url>` invite token carrying encrypted server + code,
 * `taos://invite?token=taos1:...`, `taos://invite?server=<url>&code=<code>`, the landing page's
 * `<server>/invite/<code>`, or the bare code. A link or sealed token names its server; a bare code
 * is for the server already set. A link/token whose server is no origin this build connects to
 * (plain `http://` off the development stack, a path) has [serverRefused] set and no [serverUrl]:
 * it says `invite_https_only` (docs/client.md "The server's address").
 */
internal data class TaoInviteLink(val serverUrl: String?, val code: String, val serverRefused: Boolean = false) {
    companion object {
        private const val SEALED_PREFIX = "taos1:"
        private val SEALED_CONTEXT = "taos:invite-token:v1".toByteArray(Charsets.UTF_8)

        /** A link, sealed token, or bare code; null for anything else. */
        fun parse(text: String): TaoInviteLink? {
            val trimmed = text.trim()
            parseLink(trimmed)?.let { return it }
            return if (isCode(trimmed)) TaoInviteLink(null, trimmed) else null
        }

        /** Decrypts a `taos1:<base64url>` invite token (AES-256-GCM). */
        private fun openSealedToken(text: String): TaoInviteLink? {
            val trimmed = text.trim()
            if (!trimmed.startsWith(SEALED_PREFIX)) return null
            val encoded = trimmed.removePrefix(SEALED_PREFIX)
            if (encoded.isEmpty()) return null
            val wire = try {
                Base64.getUrlDecoder().decode(encoded)
            } catch (_: Exception) {
                return null
            }
            if (wire.size < 12 + 16) return null
            return try {
                val key = MessageDigest.getInstance("SHA-256").digest(SEALED_CONTEXT)
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, wire, 0, 12))
                cipher.updateAAD(SEALED_CONTEXT)
                val plaintext = cipher.doFinal(wire, 12, wire.size - 12)
                val json = JSONObject(String(plaintext, Charsets.UTF_8))
                val server = json.optString("s")
                val code = json.optString("c")
                if (server.isEmpty() || !isCode(code)) return null
                TaoServerAddress.normalize(server)?.let { TaoInviteLink(it, code) }
                    ?: TaoInviteLink(null, code, serverRefused = true)
            } catch (_: Exception) {
                null
            }
        }

        /** Only the link and sealed-token forms, never a bare code. */
        fun parseLink(text: String): TaoInviteLink? {
            val trimmed = text.trim()
            openSealedToken(trimmed)?.let { return it }
            val uri = try { URI(trimmed) } catch (_: Exception) { return null }
            val scheme = uri.scheme?.lowercase() ?: return null
            if (scheme == "taos") {
                if (!uri.host.equals("invite", ignoreCase = true)) return null
                val query = query(uri.rawQuery)
                (query["token"] ?: query["t"])?.let { return openSealedToken(it) }
                val code = query["code"]?.takeIf(::isCode) ?: return null
                val named = query["server"] ?: return TaoInviteLink(null, code)
                return TaoServerAddress.normalize(named)?.let { TaoInviteLink(it, code) } ?: TaoInviteLink(null, code, serverRefused = true)
            }
            if (scheme != "https" && scheme != "http") return null
            val host = uri.rawAuthority?.takeIf(String::isNotEmpty) ?: return null
            val parts = uri.path.orEmpty().split('/').filter(String::isNotEmpty)
            if (parts.size < 2 || parts[parts.size - 2] != "invite" || !isCode(parts.last())) return null
            // A broker runs at the root of its host (docs/protocol.md "The broker's public address").
            val server = if (parts.size == 2) TaoServerAddress.normalize("$scheme://$host") else null
            return server?.let { TaoInviteLink(it, parts.last()) } ?: TaoInviteLink(null, parts.last(), serverRefused = true)
        }

        /** A code is base62 (20 characters from the broker; 8 to 128 pass, the lookup judges the rest). */
        fun isCode(value: String): Boolean =
            value.length in 8..128 && value.all { it in '0'..'9' || it in 'A'..'Z' || it in 'a'..'z' }

        fun sameServer(a: String, b: String): Boolean = TaoServerAddress.same(a, b)

        /** The host a person reads to know where the account will live. */
        fun displayHost(serverUrl: String): String = TaoServerAddress.displayHost(serverUrl)

        private fun query(raw: String?): Map<String, String> =
            raw.orEmpty().split('&').mapNotNull { pair ->
                val parts = pair.split('=', limit = 2)
                if (parts.size == 2 && parts[0].isNotEmpty()) parts[0] to URLDecoder.decode(parts[1], Charsets.UTF_8.name()) else null
            }.toMap()
    }
}

/**
 * What the first run's invitation field holds (docs/client.md "The server's address",
 * docs/client-ui.md §4.22.1): a link with its server, ready for Continue; a code for the server a link
 * already set here (`server`); or why it will not do.
 */
internal sealed interface TaoInviteInput {
    data class Ready(val serverUrl: String, val code: String) : TaoInviteInput
    /** Nothing yet, or nothing that is an invitation. */
    data object None : TaoInviteInput
    /** `invite_need_link`: a bare code, and no server set. */
    data object NeedLink : TaoInviteInput
    /** `invite_https_only`: the link names a server in the clear, or not at a host's root. */
    data object HttpsOnly : TaoInviteInput

    companion object {
        fun of(text: String, server: String?): TaoInviteInput {
            val invite = TaoInviteLink.parse(text) ?: return None
            return when {
                invite.serverRefused -> HttpsOnly
                invite.serverUrl != null -> Ready(invite.serverUrl, invite.code)
                server != null -> Ready(server, invite.code)
                else -> NeedLink
            }
        }
    }
}

/** Why the broker would not register the account (`403` on `POST /v1/accounts`, docs/protocol.md "Invites"). */
internal enum class TaoInviteRefusal {
    /** `invite_required`: the broker registers only by invitation and none was sent. */
    REQUIRED,
    /** `invite_invalid`: unknown, expired, revoked or used up — the broker never says which. */
    INVALID;

    val message: Int get() = if (this == REQUIRED) R.string.invite_required else R.string.invite_invalid

    companion object {
        fun of(error: TaoServerException): TaoInviteRefusal? = when {
            error.status != 403 -> null
            error.code == "invite_required" -> REQUIRED
            error.code == "invite_invalid" -> INVALID
            else -> null
        }
    }
}

/** `GET /v1/invites/{code}`: whether a code is good, before it is spent on a registration. */
internal data class TaoInviteLookup(val valid: Boolean, val serverName: String?) {
    companion object {
        fun from(json: JSONObject) = TaoInviteLookup(
            valid = json.optBoolean("valid", false),
            serverName = json.optString("server_name").takeIf { json.has("server_name") && !json.isNull("server_name") && it.isNotBlank() }
        )
    }
}

/** The registration `tao-core` signed, with `invite_code` beside it: outside the signature, absent without one. */
internal fun taoRegistrationWithInvite(registrationJson: String, inviteCode: String?): String {
    val code = inviteCode?.trim()?.takeIf(String::isNotEmpty) ?: return registrationJson
    return JSONObject(registrationJson).put("invite_code", code).toString()
}
