package team.oranges.tao

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.TaoIdentity
import java.io.EOFException
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URI
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

internal data class RemoteContact(
    val accountId: String,
    val displayName: String,
    val encryptionPublicKey: String,
    val signingPublicKey: String,
    val kind: String,
    val avatar: TaoAttachment? = null,
    val avatarVideo: TaoAvatarVideo? = null,
    /** docs/protocol.md "Key bundle v2"; null on older brokers and for an account without one. */
    val keyBundle: TaoKeyBundle? = null,
    /** docs/protocol.md "Account trust"; e2e when the broker does not say (an older one, or a contact bundle). */
    val trust: String = TaoTrust.E2E,
    /** docs/protocol.md "Frozen accounts": the server admin switched the account off; absent (false) otherwise. */
    val frozen: Boolean = false,
    /** docs/protocol.md "Notification sounds": one of the catalog's ids; null when the broker sent none (or one this app does not ship). */
    val notificationSound: String? = null,
    /** docs/protocol.md "Technical accounts": the server's own machinery, never listed as a contact; absent (false) otherwise. */
    val technical: Boolean = false,
    /** docs/protocol.md `accepts_calls`: a bot said it takes calls; null when the broker did not say. */
    val acceptsCalls: Boolean? = null
) {
    fun toContact() = TaoContact(accountId, displayName, encryptionPublicKey, signingPublicKey, kind, avatar, avatarVideo = avatarVideo,
        keyBundle = keyBundle, trust = trust, notificationSound = notificationSound, technical = technical)
}

/**
 * A client's stand-in for a contact without a name (docs/client.md "Roster Sync"): the Apple clients'
 * "Contact 3fA9xQ...7LmP2z" or "Bot …", and this client's "Contact " with the id's first 8. It is never a
 * name anybody chose; older Apple clients wrote theirs as the roster override.
 */
internal fun taoIsPlaceholderName(name: String?, accountId: String): Boolean {
    val trimmed = name?.trim().orEmpty()
    if (trimmed.isEmpty()) return true
    val short = if (accountId.length > 12) "${accountId.take(6)}...${accountId.takeLast(6)}" else accountId
    return trimmed == "Contact $short" || trimmed == "Bot $short" || trimmed == "Contact ${accountId.take(8)}"
}

/**
 * The name a roster entry shows, or null for none: the override this account gave the contact, then the
 * contact's own name, then `display_name` (all an older broker sends). An override that is only a stand-in
 * gives way to the contact's own name, so a name the person sets later wins over it.
 */
internal fun taoRosterName(accountId: String, displayName: String?, rosterDisplayName: String?, profileDisplayName: String?): String? =
    listOf(rosterDisplayName, profileDisplayName, displayName).firstOrNull { !taoIsPlaceholderName(it, accountId) }?.trim()

/** The server has no Mini Apps (`mini-apps` is not among its capabilities). */
internal class TaoMiniAppsUnsupported : IllegalStateException("The server does not list mini-apps.")

/** What `GET /v1/accounts/{id}` says an account calls itself and looks like; each null when it has none. */
internal data class TaoRemoteProfile(val name: String?, val avatar: TaoAttachment?, val avatarVideo: TaoAvatarVideo?)

/** The body of `PUT /v1/accounts/me/profile`: the name, and the picture as the broker stores one — or `null` — when it changed. */
internal fun taoProfileBody(displayName: String, avatar: TaoAvatarChange): JSONObject = JSONObject().put("display_name", displayName).apply {
    when (avatar) {
        TaoAvatarChange.Keep -> Unit
        TaoAvatarChange.Remove -> put("avatar", JSONObject.NULL)
        is TaoAvatarChange.Set -> put("avatar", JSONObject().put("kind", "image").put("filename", avatar.avatar.filename)
            .put("mime_type", avatar.avatar.mimeType).put("data", avatar.avatar.data))
    }
}

/**
 * The body of `POST /v1/files`, `{"recipient_account_id":…,"ciphertext":"base64url"}`, as bytes:
 * the ciphertext is encoded straight into the one array that goes out. A file for We names the
 * chat instead, `{"chat_id":"we",…}` (docs/protocol.md "Opaque file transport").
 */
internal fun taoFileUploadBody(recipientAccountId: String, ciphertext: ByteArray): ByteArray {
    // A group's file names its group the same way (docs/protocol.md "Group files").
    val target = if (taoIsSharedChat(recipientAccountId)) JSONObject().put("chat_id", recipientAccountId)
        else JSONObject().put("recipient_account_id", recipientAccountId)
    val head = target.toString().removeSuffix("}").toByteArray(Charsets.UTF_8) +
        ",\"ciphertext\":\"".toByteArray(Charsets.UTF_8)
    val tail = "\"}".toByteArray(Charsets.UTF_8)
    val encodedLength = (ciphertext.size / 3) * 4 + when (ciphertext.size % 3) { 0 -> 0; 1 -> 2; else -> 3 }
    val body = ByteArray(head.size + encodedLength + tail.size)
    head.copyInto(body)
    var position = head.size
    java.util.Base64.getUrlEncoder().withoutPadding().wrap(object : java.io.OutputStream() {
        override fun write(byte: Int) { body[position++] = byte.toByte() }
        override fun write(bytes: ByteArray, offset: Int, length: Int) { bytes.copyInto(body, position, offset, offset + length); position += length }
    }).use { it.write(ciphertext) }
    check(position == head.size + encodedLength)
    tail.copyInto(body, position)
    return body
}

/** How an encrypted file goes up (docs/protocol.md "Opaque file transport"). */
internal enum class TaoFileUploadMode { JSON, RAW }

/**
 * How a file for `recipientAccountId` goes up, by what `GET /v1/server-info` lists: as an encrypted
 * file with `encrypted-files` for a contact or Saved Messages, `we-files` for We, whose file every
 * member reads (docs/protocol.md "Message features in We"), and as its bare ciphertext when the
 * broker lists `raw-file-upload` too. Null: its bytes go inside the message.
 */
internal fun taoFileUploadMode(capabilities: Set<String>, recipientAccountId: String): TaoFileUploadMode? = when {
    // A group's file goes up once for every member, on any broker with groups (docs/protocol.md "Group files").
    (when {
        recipientAccountId == TaoWe.CHAT_ID -> "we-files"
        TaoGroups.isGroupId(recipientAccountId) -> TaoGroups.CAPABILITY
        else -> "encrypted-files"
    }) !in capabilities -> null
    "raw-file-upload" in capabilities -> TaoFileUploadMode.RAW
    else -> TaoFileUploadMode.JSON
}

/** The request that uploads one file: where it goes, as what, and its body. */
internal class TaoFileUploadRequest(val path: String, val contentType: String, val body: ByteArray)

/**
 * The request that uploads `ciphertext`. A raw one is `POST /v1/files/raw/{recipient}` — `we` for a
 * We file — whose body is the ciphertext array itself, not a copy: a quarter fewer bytes on the wire
 * than the base64 of the JSON `POST /v1/files`. The recipient goes in the path because the signature
 * covers the path and the body, not a query.
 */
internal fun taoFileUploadRequest(recipientAccountId: String, ciphertext: ByteArray, mode: TaoFileUploadMode): TaoFileUploadRequest = when (mode) {
    TaoFileUploadMode.RAW -> TaoFileUploadRequest("/v1/files/raw/" + TaoServerClient.encodePathSegment(recipientAccountId),
        "application/octet-stream", ciphertext)
    TaoFileUploadMode.JSON -> TaoFileUploadRequest("/v1/files", "application/json", taoFileUploadBody(recipientAccountId, ciphertext))
}

/** The descriptor of a file uploaded in `parts` (one-file descriptors under its one key), `size` bytes of plaintext in all. */
internal fun taoPartsDescriptor(parts: List<TaoBlobDescriptor>, size: Long): TaoBlobDescriptor =
    TaoBlobDescriptor(parts[0].fileId, parts[0].keyB64, parts[0].sha256, size, parts.map { TaoBlobPart(it.fileId, it.sha256, it.sizeBytes + 28) })
        .also(TaoBlobDescriptor::validate)

/** Reads into `buffer` from `offset` until it is full or `input` ends; how many bytes it read. */
internal fun taoReadFully(input: java.io.InputStream, buffer: ByteArray, offset: Int = 0): Int {
    var count = offset
    while (count < buffer.size) {
        val read = input.read(buffer, count, buffer.size - count)
        if (read < 0) break
        count += read
    }
    return count - offset
}

/**
 * At most `limit` bytes of `input`, in an array of exactly what it read. `sizeHint` (the file's length,
 * when known) sizes it at once; otherwise it grows as the bytes come, never past `limit`.
 */
internal fun taoReadUpTo(input: java.io.InputStream, limit: Int, sizeHint: Long?): ByteArray {
    var buffer = ByteArray(sizeHint?.coerceIn(0, limit.toLong())?.toInt() ?: minOf(limit, 1 shl 20))
    var count = 0
    while (true) {
        if (count == buffer.size) {
            if (buffer.size == limit) break
            // One byte more first: a file exactly as long as its hint ends here, without a bigger array.
            val probe = input.read()
            if (probe < 0) break
            val grown = buffer.copyOf(minOf(limit, maxOf(buffer.size * 2, 1 shl 20)))
            buffer.fill(0); buffer = grown
            buffer[count++] = probe.toByte()
            continue
        }
        val read = input.read(buffer, count, buffer.size - count)
        if (read < 0) break
        count += read
    }
    if (count == buffer.size) return buffer
    return buffer.copyOf(count).also { buffer.fill(0) }
}

/** A file transfer fails when no bytes move for this long, however long the whole of it takes (docs/client.md "File transfer"). */
internal const val TAO_FILE_IDLE_TIMEOUT_MS = 60_000

/** How many times a download that breaks off is asked for again, each time from where it stopped. */
internal const val TAO_FILE_RETRIES = 3

/** How much of an upload's body is written at a time; each one that goes out counts as progress. */
internal const val TAO_UPLOAD_CHUNK_BYTES = 256 * 1024

/**
 * Writes `body` to `connection` and cuts the connection when none of it has gone out for `idleMs`.
 * HttpURLConnection has a connect and a read timeout but none for a body being written, so a stalled
 * uplink would otherwise hold a 64 MiB upload for as long as TCP keeps retrying; a slow one that
 * keeps moving takes as long as it needs.
 */
internal suspend fun taoWriteBody(connection: HttpURLConnection, body: ByteArray, idleMs: Long = TAO_FILE_IDLE_TIMEOUT_MS.toLong()) = coroutineScope {
    val moved = AtomicLong(System.nanoTime())
    val stalled = AtomicBoolean(false)
    // On a thread of its own: the write below blocks the one it runs on.
    val watchdog = launch(Dispatchers.Default) {
        while (true) {
            delay((idleMs / 4).coerceAtLeast(1))
            if (System.nanoTime() - moved.get() >= idleMs * 1_000_000) { stalled.set(true); connection.disconnect(); break }
        }
    }
    try {
        connection.outputStream.use { stream ->
            var offset = 0
            while (offset < body.size) {
                val length = minOf(TAO_UPLOAD_CHUNK_BYTES, body.size - offset)
                stream.write(body, offset, length)
                offset += length
                moved.set(System.nanoTime())
            }
        }
    } catch (error: IOException) {
        if (stalled.get()) throw SocketTimeoutException("No bytes of the upload went out for ${idleMs / 1000} s")
        throw error
    } finally {
        watchdog.cancel()
    }
}

/** The `Range` of a request that resumes a download after its first `received` bytes (docs/protocol.md "Ranges"). */
internal fun taoResumeRange(received: Int) = "bytes=$received-"

/**
 * Where in a file of `size` bytes the body of a response starts, for a request that asked for its
 * bytes from `requested` on (docs/protocol.md "Ranges"). A `200` is the whole file, so it starts over
 * at 0. A `206` counts only when its `Content-Range` is exactly the rest that was asked for,
 * `bytes requested-(size-1)/size`. Anything else is null and fails the download: bytes from another
 * offset, or of another length of file, must never be spliced in.
 */
internal fun taoFileResponseStart(requested: Int, size: Int, status: Int, contentRange: String?): Int? = when (status) {
    200 -> 0
    206 -> CONTENT_RANGE.matchEntire(contentRange?.trim().orEmpty())?.destructured?.let { (start, end, total) ->
        requested.takeIf { start.toLongOrNull() == requested.toLong() && end.toLongOrNull() == size - 1L && total.toLongOrNull() == size.toLong() }
    }
    else -> null
}

private val CONTENT_RANGE = Regex("""bytes\s+(\d+)-(\d+)/(\d+)""", RegexOption.IGNORE_CASE)

/**
 * A file of `size` encrypted bytes, read as the network delivers them into one array of that size,
 * which is returned as it is: a 64 MiB file is not copied once more. `open` makes a fresh signed
 * request each time, as nonces are single-use. One that breaks off — the connection lost or reset,
 * no bytes for the read timeout, a body that ends short — is asked for again up to [TAO_FILE_RETRIES]
 * times with `Range: bytes=<received>-`: a `206` from there is appended, a `200` starts the file
 * over, anything else fails (docs/client.md "File transfer"). `onProgress` hears the bytes in hand,
 * so a resumed download goes on from where it stopped. The caller verifies the assembled bytes.
 */
internal suspend fun taoReceiveFile(size: Int, onProgress: ((Long, Long) -> Unit)? = null, retryDelayMs: Long = 1000,
                                    open: () -> HttpURLConnection): ByteArray {
    val buffer = ByteArray(size)
    var count = 0
    var retries = 0
    while (true) {
        val requested = count
        val connection = open()
        try {
            if (requested > 0) connection.setRequestProperty("Range", taoResumeRange(requested))
            val status = connection.responseCode
            if (status !in 200..299) throw taoServerError(connection, status)
            check(connection.contentType?.substringBefore(';') == "application/octet-stream") { "File fetch failed: HTTP $status" }
            count = taoFileResponseStart(requested, size, status, connection.getHeaderField("Content-Range"))
                ?: error("File fetch failed: HTTP $status does not resume at byte $requested")
            connection.inputStream.use { stream ->
                while (count < size) {
                    val read = stream.read(buffer, count, size - count)
                    if (read < 0) throw EOFException("The file ended after $count of $size bytes")
                    count += read
                    onProgress?.invoke(count.toLong(), size.toLong())
                }
                // A byte more is a file longer than its descriptor says, which no retry mends.
                check(stream.read() < 0) { "Encrypted file size mismatch" }
            }
            return buffer
        } catch (broken: IOException) {
            // Every byte is here and only the end of the response broke: the caller checks them anyway.
            if (count == size) return buffer
            if (retries == TAO_FILE_RETRIES) throw broken
            retries++
        } finally {
            connection.disconnect()
        }
        delay(retryDelayMs * retries)
    }
}

/** The error a response outside 2xx stands for: its status, the broker's `code`, and at most 64 KiB of its body. */
internal fun taoServerError(connection: HttpURLConnection, status: Int): TaoServerException {
    val errorBytes = (if (status >= 400) connection.errorStream else connection.inputStream)?.use {
        TaoResponseBytes.read(it, TaoResponseBytes.SMALL_RESPONSE_LIMIT)
    } ?: ByteArray(0)
    return taoServerErrorOf(status, errorBytes.toString(Charsets.UTF_8))
}

/** The error of a response outside 2xx with this body: the broker's `code`, and what its JSON carries beside it. */
internal fun taoServerErrorOf(status: Int, details: String): TaoServerException {
    val json = try { JSONObject(details) } catch (_: Exception) { null }
    val code = json?.let { it.optString("code").takeIf(String::isNotBlank) ?: it.optString("error").takeIf(String::isNotBlank) }
    val by = json?.optString("by")?.takeIf(String::isNotBlank)
    val accountId = json?.optString("account_id")?.takeIf(String::isNotBlank)
    val serverTime = json?.takeIf { it.has("server_time") && !it.isNull("server_time") }?.optLong("server_time")?.takeIf { it > 0 }
    // docs/protocol.md "Signed orders": the order or statement with its signer, and key_rotated's chain.
    return TaoServerException(status, "Tao server returned HTTP $status: $details", code, by, accountId, serverTime,
        order = json?.optJSONObject("order"), signer = json?.optJSONObject("signer"), statement = json?.optJSONObject("statement"),
        keyChain = json?.optJSONArray("key_chain"),
        keyGeneration = json?.takeIf { it.has("key_generation") && !it.isNull("key_generation") }?.optLong("key_generation"))
}

/**
 * docs/protocol.md "Request canon v2": the path and the raw query of a request's target — what
 * follows `?` byte for byte, empty when there is none — as the URL that goes out holds them.
 */
internal fun taoSignedTarget(target: String): Pair<String, String> = target.substringBefore('?') to target.substringAfter('?', "")

/**
 * docs/client.md "Device request keys": whether a `key_rotated` for `refused` only means this device's certificate is
 * stale — it has a request key and already holds that generation (`held`).
 */
internal fun taoCertificateOnlyStale(refused: Long?, held: Long, hasRequestKey: Boolean): Boolean =
    hasRequestKey && refused != null && refused > 0 && held >= refused

/** The header that names the canon of a v2 signature (docs/protocol.md "Request canon v2"). */
internal const val TAO_SIGNATURE_VERSION_HEADER = "x-tao-signature-version"

/** Canon v3's other two headers (docs/protocol.md "Request canon v3"): who signed, and for which broker. */
internal const val TAO_SIGNER_HEADER = "x-tao-signer"
internal const val TAO_HOST_HEADER = "x-tao-host"

/**
 * How one try of a request is signed: its canon (1, 2 or 3) and, for v3, who signs it — the device's
 * request key or the account's key (docs/protocol.md "Request canon v3"). v1 and v2 are the account's.
 */
internal data class TaoSigning(val canon: Int, val signer: String = TAO_SIGNER_ACCOUNT) {
    val byDevice: Boolean get() = canon == 3 && signer == TAO_SIGNER_DEVICE
}

/** Why a refused request is signed again and sent once more. */
internal enum class TaoRetry {
    CLOCK, V2,
    /** `401 device_key_required`: the device is bound after all — signed again by its request key. */
    DEVICE,
    /** `401 device_key_unknown`: the broker does not know the binding — signed again by the account. */
    ACCOUNT;

    /** Each kind goes once per request; the two signer changes share one go, so they never ping-pong. */
    val budget: String get() = if (this == DEVICE || this == ACCOUNT) "signer" else name
}

/**
 * Whether a refused request goes once more: `400 clock_skew` with the broker's time, after the clock
 * is corrected (docs/protocol.md "The device's clock"); `400 request_v2_required` to one signed v1,
 * signed v2 (a broker that takes only v2 speaks it, whatever this device read of its capabilities);
 * docs/client.md "Device request keys": `401 device_key_required` to one the account signed, by the
 * device's request key when it has one and the route is not `POST /v1/devices` (`canSignAsDevice`),
 * and `401 device_key_unknown` to one the device signed, by the account.
 * Anything else, or the second try's answer, is an ordinary error.
 */
internal fun taoRetryFor(error: TaoServerException, signing: TaoSigning, canSignAsDevice: Boolean = false): TaoRetry? = when {
    error.status == 400 && error.code == "clock_skew" && error.serverTime != null -> TaoRetry.CLOCK
    error.status == 400 && error.code == "request_v2_required" && signing.canon < 2 -> TaoRetry.V2
    error.status == 401 && error.code == "device_key_required" && !signing.byDevice && canSignAsDevice -> TaoRetry.DEVICE
    error.status == 401 && error.code == "device_key_unknown" && signing.byDevice -> TaoRetry.ACCOUNT
    else -> null
}

/** Whether `method` and `path` (no query) are `POST /v1/devices`, which the account's key always signs. */
internal fun taoAccountSignedRoute(method: String, path: String): Boolean = method == "POST" && path == "/v1/devices"

/** The body of `POST /v1/ai/complete`, with the model the Apple clients ask for. */
internal fun taoAIRequestBody(prompt: String, text: String): JSONObject =
    JSONObject().put("model", "openai/gpt-4o-mini").put("prompt", prompt).put("text", text)

/** One pin as the server describes it; `pinned_at` in either clock unit (docs/protocol.md schema 15). */
internal fun taoPin(json: JSONObject): TaoPin {
    val ref = json.optJSONObject("message_ref") ?: JSONObject()
    fun id(key: String) = if (ref.isNull(key)) null else ref.optString(key).takeIf(String::isNotEmpty)
    return TaoPin(json.getString("pin_id"), TaoMessageRef(id("client_message_id"), id("transport_message_id")), taoTimestampMillis(json.optLong("pinned_at")))
}

/**
 * The bots of `GET /v1/delegations` this account lets write its own side of their chat
 * (docs/protocol.md "Delegated Self-Sync"); a grant without a scope is the one scope there is.
 */
internal fun taoSelfSyncDelegates(json: JSONObject): Set<String> {
    val delegations = json.optJSONArray("delegations") ?: JSONArray()
    return (0 until delegations.length()).mapNotNull { delegations.optJSONObject(it) }
        .filter { (if (it.isNull("scope")) SELF_SYNC_SCOPE else it.optString("scope", SELF_SYNC_SCOPE)) == SELF_SYNC_SCOPE }
        .mapNotNullTo(HashSet()) { it.optString("delegate_account_id").takeIf(String::isNotEmpty) }
}

private const val SELF_SYNC_SCOPE = "self-sync"

/** docs/protocol.md "Request canon v2": the broker takes requests signed over their query. */
internal const val TAO_REQUEST_V2 = "request-v2"

/** docs/protocol.md "Server stats": the counts are at the signed `GET /v1/server-info/stats`. */
internal const val TAO_SIGNED_STATS = "signed-stats"

/** What a broker lists in `GET /v1/server-info` as `capabilities`. */
internal fun taoCapabilities(serverInfo: JSONObject): Set<String> {
    val capabilities = serverInfo.optJSONArray("capabilities") ?: JSONArray()
    return (0 until capabilities.length()).map { capabilities.optString(it) }.toSet()
}

/**
 * The broker's own address, `public_url` of `GET /v1/server-info` (docs/protocol.md "The broker's public
 * address"), normalized; null when it names none, or none this build may connect to — never followed then.
 */
internal fun taoPublicUrl(serverInfo: JSONObject, allowLocalHttp: Boolean = BuildConfig.DEBUG): String? =
    serverInfo.optString("public_url").takeIf { serverInfo.has("public_url") && !serverInfo.isNull("public_url") }
        ?.let { TaoServerAddress.normalize(it, allowLocalHttp) }

/** The server roster (docs/protocol.md "Roster"): its contacts, and the ones removed on some device. */
internal data class RemoteRoster(val contacts: List<RemoteContact>, val removed: Set<String>)

/** What `GET /v1/contact-bundles/{code}` lists: people to add, with no kind (the roster knows it). */
internal data class RemoteBundle(val title: String?, val contacts: List<RemoteContact>)

internal data class RemoteEnvelope(
    val messageId: String,
    val senderAccountId: String,
    val senderDeviceId: String,
    val recipientAccountId: String,
    val sentAt: Long,
    val nonce: String,
    val ciphertext: String,
    val envelopeSignature: String,
    val serverSequence: Long?,
    val delegatedBy: String?,
    /** Broker-attested: `we` for a copy of a We message, null for a direct one (docs/protocol.md "We"). */
    val chatId: String? = null,
    /**
     * docs/protocol.md "Envelope v2": `v2` on everything sent since the flag day; null on a stored v1
     * envelope, read and never sent. Signed through the canon's first line, so it is passed on as it came.
     */
    val version: String? = null
)

internal data class RemoteInboxItem(val envelope: RemoteEnvelope)

/**
 * One `GET /v1/inbox/{device}`: what waits for this device, and the account's read-state revision
 * (docs/protocol.md "Read State") — null when the broker sends none (none yet, or an older broker).
 */
internal data class RemoteInbox(val items: List<RemoteInboxItem>, val readStateRevision: Long? = null,
                                 /** docs/protocol.md "Key rotation": the account's keys are due to be reissued. */
                                 val keyRotationDue: Boolean = false,
                                 /** docs/protocol.md "When groups change": the account's groups revision, once above 0. */
                                 val groupsRevision: Long? = null,
                                 /** docs/protocol.md "System messages": the account's newest system message id, once above 0. */
                                 val systemRevision: Long? = null,
                                 /** docs/protocol.md "Muted chats": the revision of the account's mutes, once above 0. */
                                 val mutesRevision: Long? = null,
                                 /** docs/protocol.md "How devices learn about calls": the account's calls; empty when there are none. */
                                 val calls: List<TaoCallObject> = emptyList()) {
    companion object {
        fun fromJson(json: JSONObject, envelope: (JSONObject) -> RemoteEnvelope): RemoteInbox {
            val messages = json.optJSONArray("messages") ?: JSONArray()
            val revision = if (json.isNull("read_state_revision")) null else json.optLong("read_state_revision").takeIf { it > 0 }
            val groups = if (json.isNull("groups_revision")) null else json.optLong("groups_revision").takeIf { it > 0 }
            val system = if (json.isNull("system_revision")) null else json.optLong("system_revision").takeIf { it > 0 }
            val mutes = if (json.isNull("mutes_revision")) null else json.optLong("mutes_revision").takeIf { it > 0 }
            return RemoteInbox((0 until messages.length()).map { RemoteInboxItem(envelope(messages.getJSONObject(it).getJSONObject("envelope"))) }, revision,
                json.optBoolean("key_rotation_due", false), groups, system, mutes, TaoCallObject.list(json).orEmpty())
        }
    }
}

/**
 * A request signed now and sent later (docs/client.md "Remote wipe"): the wipe's acknowledgement is
 * signed with the keys while they are still here, and sent once they are gone — within the broker's
 * five-minute window. Its answer does not matter: the broker refuses the device either way.
 */
internal class TaoPreparedRequest(private val url: String, private val method: String, private val headers: Map<String, String>, private val body: ByteArray) {
    suspend fun send(): Int = withContext(Dispatchers.IO) {
        val connection = URI.create(url).toURL().openConnection() as HttpURLConnection
        try {
            connection.requestMethod = method
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 15_000
            connection.readTimeout = 15_000
            headers.forEach { (name, value) -> connection.setRequestProperty(name, value) }
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json")
            connection.setFixedLengthStreamingMode(body.size)
            connection.outputStream.use { it.write(body) }
            connection.responseCode
        } finally {
            connection.disconnect()
        }
    }
}

/**
 * `onDeviceWiped` hears `403 device_wiped` from any signed request, with who ordered it and the signed
 * order when there is one (docs/client.md "Remote wipe", "Signed orders": the order decides); `onAccountFrozen`
 * hears `403 account_frozen` with the account it names — this one, or the one the request reached
 * (docs/client.md "Frozen accounts").
 */
internal class TaoServerClient(
    serverUrl: String,
    private val identity: TaoIdentity,
    private val deviceId: String,
    /** The account's own ([TaoAccountScope.memory]): its clock, its chains, its bindings, what its server takes. */
    private val memory: TaoAccountMemory = TaoAccountMemory(),
    private val openConnection: (URI) -> HttpURLConnection = { it.toURL().openConnection() as HttpURLConnection },
    private val onDeviceWiped: (TaoWipeSignal) -> Unit = {},
    /** `403 device_signed_out`: this device took itself off the account (docs/protocol.md "Signing out"). */
    private val onSignedOut: () -> Unit = {},
    private val onAccountFrozen: (String) -> Unit = {}
) {
    private val baseUrl = normalizeBaseUrl(serverUrl)

    /**
     * docs/client.md "Key rotation": `401 key_rotated` from any request — another device reissued the
     * account's keys. The repository takes this device's package and opens the account again with the new keys,
     * once the chain the broker sent beside it proves the rotation ("Signed orders"; null: none was sent).
     */
    @Volatile var onKeyRotated: (JSONArray?) -> Unit = {}

    /**
     * docs/client.md "Device request keys": a `401 key_rotated` naming a generation this bound device already
     * holds — only its certificate is from before. The repository renews it; no package, no proof needed.
     */
    @Volatile var onCertificateStale: () -> Unit = {}

    /**
     * docs/client.md "Key rotation": the account's keys were reissued on another device without this one — or
     * ("Signed orders") the broker gave a wipe or a deletion nobody signed. Every signed request fails at once
     * with [TaoNetworkStoppedException]; nothing leaves the device but the one check of [orderCheck].
     */
    @Volatile var stopped: Boolean = false

    /** `PUT /v1/devices/{own}/key`: this device's own key, certified by the current signing key (docs/client.md "Key rotation"). */
    suspend fun registerDeviceKey() {
        request("PUT", "/v1/devices/${encodePathSegment(deviceId)}/key",
            JSONObject().put("device_key", JSONObject(identity.deviceKeyJson(deviceId))).toString())
    }

    /** The broker lists `device-keys-v2`, as its last `GET /v1/server-info` said (docs/protocol.md "Device request keys"). */
    val supportsDeviceKeysV2: Boolean get() = baseUrl in memory.deviceKeysV2Servers

    /** This device's request key is bound at this broker, as far as this install knows. */
    val isBound: Boolean get() = memory.bindings.isBound(origin, accountId, deviceId)

    private fun setBound(bound: Boolean) = memory.bindings.setBound(origin, accountId, deviceId, bound)

    /** This device's certificate v2 under the identity's keys, issued now (docs/protocol.md "Device request keys"). */
    private fun deviceKeyV2(): JSONObject = JSONObject(identity.deviceKeyV2Json(deviceId, memory.clock.nowMillis()))

    /**
     * docs/client.md "Device request keys", at every start and after taking a package: the claim. With
     * `device-keys-v2`, this device's certificate v2 (at the identity's generation) goes in
     * `PUT /v1/devices/{own}/key` — signed by the request key once bound, by the account's key before
     * (the claim) — and `200` binds it; `401 device_key_required` means it is bound: the request key
     * signs again, and a refusal of that ([TaoDeviceClaim.TAKEN]) means another installation bound this
     * id first. `401 device_key_unknown` to the request key: the broker does not know the binding —
     * forgotten, and the account claims again. Without `device-keys-v2`: the v1 certificate, as before
     * ([TaoDeviceClaim.LEGACY]).
     */
    suspend fun claimDeviceKey(): TaoDeviceClaim {
        if (!supportsDeviceKeysV2 || !identity.hasRequestKey()) {
            registerDeviceKey()
            return TaoDeviceClaim.LEGACY
        }
        val path = "/v1/devices/${encodePathSegment(deviceId)}/key"
        var signer = if (isBound && baseUrl in memory.requestV3Servers) TAO_SIGNER_DEVICE else TAO_SIGNER_ACCOUNT
        var again = true
        while (true) {
            try {
                request("PUT", path, JSONObject().put("device_key", deviceKeyV2()).toString(), signer = signer)
                setBound(true)
                return TaoDeviceClaim.BOUND
            } catch (error: TaoServerException) {
                when {
                    again && signer == TAO_SIGNER_ACCOUNT && error.status == 401 && error.code == "device_key_required" -> {
                        setBound(true); memory.requestV3Servers += baseUrl; signer = TAO_SIGNER_DEVICE
                    }
                    again && signer == TAO_SIGNER_DEVICE && error.status == 401 && error.code == "device_key_unknown" -> {
                        setBound(false); signer = TAO_SIGNER_ACCOUNT
                    }
                    // The broker holds a request key for this id, and it is not this device's.
                    signer == TAO_SIGNER_DEVICE && error.status == 401 && error.code == "invalid signature" -> return TaoDeviceClaim.TAKEN
                    else -> throw error
                }
                again = false
            }
        }
    }

    /** `GET /v1/devices/{own}/key-package`, signed with the key this device still holds: the package's JSON as the core takes it. */
    suspend fun keyPackageJson(): String = request("GET", "/v1/devices/${encodePathSegment(deviceId)}/key-package", maxJsonBytes = 1024L * 1024)

    /** `GET /v1/devices` as JSON, as the core's rotation takes it. */
    suspend fun devicesJson(): String = request("GET", "/v1/devices", maxJsonBytes = 1024L * 1024)

    /**
     * `POST /v1/accounts/me/keys/rotate` with the body the core made; the account's public data. A body
     * with this device's certificate v2 under the new keys (`device_key`) binds it, if it was not yet
     * (docs/protocol.md "Device request keys").
     */
    suspend fun rotateKeys(bodyJson: String): JSONObject =
        JSONObject(request("POST", "/v1/accounts/me/keys/rotate", bodyJson, maxJsonBytes = 4L * 1024 * 1024)).also {
            if (supportsDeviceKeysV2 && JSONObject(bodyJson).has("device_key")) setBound(true)
        }

    // MARK: Blocking and reports (docs/protocol.md "Blocking", "Reports")

    /** `GET /v1/blocks`: the accounts this account blocks. */
    suspend fun blocks(): Set<String> {
        val rows = JSONObject(request("GET", "/v1/blocks", maxJsonBytes = 1024L * 1024)).optJSONArray("blocks") ?: JSONArray()
        return (0 until rows.length()).mapNotNullTo(LinkedHashSet()) { rows.optJSONObject(it)?.optString("account_id")?.takeIf(String::isNotEmpty) }
    }

    /** `PUT /v1/blocks/{id}`: idempotent. */
    suspend fun block(accountId: String) {
        request("PUT", "/v1/blocks/${encodePathSegment(accountId)}", "{}")
    }

    /** `DELETE /v1/blocks/{id}`. */
    suspend fun unblock(accountId: String) {
        request("DELETE", "/v1/blocks/${encodePathSegment(accountId)}")
    }

    /** `POST /v1/reports` with the body of [taoReportBody]. */
    suspend fun report(body: JSONObject): JSONObject = JSONObject(request("POST", "/v1/reports", body.toString(), maxJsonBytes = 1024L * 1024))

    // MARK: Devices (docs/protocol.md "Remote wipe")

    /** `GET /v1/devices`: this account's devices, the wipes waiting and the ones done. */
    suspend fun devices(): TaoDeviceList {
        val answer = devicesJson()
        val json = JSONObject(answer)
        json.optJSONArray("key_chain")?.let { memory.keyChains.register(identity.publicIdentity().accountId, it.toString()) }
        // docs/client.md "App lock": the list says whether the server admin exempts this device.
        taoOwnAppLockExempt(json)?.let { TaoAppLock.setAdminExempt(memory.slot, it) }
        return TaoDeviceList.fromJson(json, identity.rotationLeavesOut(answer, deviceId).toSet())
    }

    /**
     * `POST /v1/devices/{id}/wipe` for another device of this account, with the order signed by this account
     * (docs/protocol.md "Signed orders"; a broker before them ignores it). It cannot be withdrawn.
     */
    suspend fun wipeDevice(targetDeviceId: String) {
        val accountId = identity.publicIdentity().accountId
        request("POST", "/v1/devices/${encodePathSegment(targetDeviceId)}/wipe",
            TaoSignedOrders.wipeOrderBody(identity, accountId, targetDeviceId, TaoWipeMarker.BY_ACCOUNT, System.currentTimeMillis()))
    }

    /**
     * docs/client.md "Signed orders": the one request an account stopped for an unconfirmed order still makes,
     * `GET /v1/devices`, to learn whether a signed order came meanwhile (`403` / `410` with it, told as any
     * other refusal) or the broker lets it in again (`200`).
     */
    suspend fun orderCheck() {
        request("GET", "/v1/devices", maxJsonBytes = 1024L * 1024, allowStopped = true)
    }

    // MARK: The admin signs its orders (docs/protocol.md "Signed orders", ordering by the admin)

    /** `GET /v1/server-admin/wipe-orders`: the admin's orders and deletions that wait for its signature. */
    suspend fun unsignedOrders(): TaoUnsignedOrders =
        TaoUnsignedOrders.fromJson(JSONObject(request("GET", "/v1/server-admin/wipe-orders", maxJsonBytes = 1024L * 1024)))

    /** `PUT /v1/server-admin/accounts/{a}/devices/{d}/wipe/order` with the order this admin signs. */
    suspend fun signWipeOrder(order: TaoUnsignedWipe) {
        request("PUT", "/v1/server-admin/accounts/${encodePathSegment(order.accountId)}/devices/${encodePathSegment(order.deviceId)}/wipe/order",
            TaoSignedOrders.wipeOrderBody(identity, order.accountId, order.deviceId, TaoWipeMarker.BY_ADMIN, order.orderedAt))
    }

    /** `PUT /v1/server-admin/accounts/{a}/statement` with the deletion this admin signs. */
    suspend fun signDeletion(deletion: TaoUnsignedDeletion) {
        request("PUT", "/v1/server-admin/accounts/${encodePathSegment(deletion.accountId)}/statement",
            TaoSignedOrders.statementBodyFor(identity, deletion.accountId, TaoWipeMarker.BY_ADMIN, deletion.deletedAt))
    }

    /**
     * `POST /v1/devices/{own}/sign-out` (docs/protocol.md "Signing out"), always by this device's own request key; an
     * id not bound yet is claimed first. `lastDevice` only after the person agreed to lose the account's only device.
     * Asked again after a lost answer it says the same, and `403 device_signed_out` means that it is done.
     */
    suspend fun signOut(lastDevice: Boolean) {
        val body = JSONObject().apply { if (lastDevice) put("last_device", true) }.toString()
        suspend fun send() = request("POST", "/v1/devices/${encodePathSegment(deviceId)}/sign-out", body, signer = TAO_SIGNER_DEVICE)
        try {
            if (!isBound) claimDeviceKey()
            try { send() } catch (error: TaoServerException) {
                if (error.status != 401 || error.code != "device_key_unknown") throw error
                claimDeviceKey()
                send()
            }
        } catch (error: TaoServerException) {
            if (!taoDeviceSignedOut(error)) throw error
        }
    }

    /** `POST /v1/devices/{own}/wiped`, signed now, to be sent once the keys are gone ([TaoPreparedRequest]). */
    fun prepareWipeAcknowledgement(): TaoPreparedRequest {
        val path = "/v1/devices/${encodePathSegment(deviceId)}/wiped"
        val body = "{}".toByteArray(Charsets.UTF_8)
        return TaoPreparedRequest(baseUrl + path, "POST", signedHeaders("POST", path, body) + ("Accept" to "application/json"), body)
    }

    /** The `host:` of canon v3: this broker's origin (docs/protocol.md "Request canon v3"). */
    private val origin: String by lazy { team.oranges.tao.core.requestOriginData(baseUrl) ?: baseUrl }

    private val accountId: String by lazy { identity.publicIdentity().accountId }

    /**
     * How a request is signed now (docs/client.md "Device request keys"). Which canons a broker takes
     * is known per address for the whole process, by every client of it: canon v3 where the broker
     * takes it — by the request key once this device is bound, by the account's key before that and
     * always for `POST /v1/devices` — else v2 where it takes that, else v1. `signer` forces who signs
     * (the claim does), and with it canon v3.
     */
    private fun signing(method: String, target: String, signer: String? = null): TaoSigning = when {
        signer != null -> TaoSigning(3, signer)
        baseUrl in memory.requestV3Servers -> TaoSigning(3, if (isBound && canSignAsDevice(method, target)) TAO_SIGNER_DEVICE else TAO_SIGNER_ACCOUNT)
        baseUrl in memory.requestV2Servers -> TaoSigning(2)
        else -> TaoSigning(1)
    }

    private fun canSignAsDevice(method: String, target: String): Boolean =
        !taoAccountSignedRoute(method, taoSignedTarget(target).first) && identity.hasRequestKey()

    /**
     * The signature headers of a request to `target` (its path and query, as it goes out), signed
     * now by the corrected clock (docs/protocol.md "The device's clock") with a nonce of its own: v3
     * where the broker takes it (with `x-tao-signer` and `x-tao-host`), v2 where it takes that, else v1.
     */
    private fun signedHeaders(method: String, target: String, body: ByteArray, signing: TaoSigning = signing(method, target)): Map<String, String> {
        val (path, query) = taoSignedTarget(target)
        val now = memory.clock.nowSeconds()
        val signed = when (signing.canon) {
            3 -> identity.signRequestV3(origin, signing.signer, method, path, query, body, deviceId, now, null)
            2 -> identity.signRequestV2(method, path, query, body, deviceId, now, null)
            else -> identity.signRequestAt(method, path, body, deviceId, now)
        }
        return buildMap {
            put("x-tao-account-id", signed.accountId)
            put("x-tao-device-id", signed.deviceId)
            put("x-tao-timestamp", signed.timestamp.toString())
            put("x-tao-nonce", signed.nonce)
            put("x-tao-signature", signed.signature)
            when (signing.canon) {
                2 -> put(TAO_SIGNATURE_VERSION_HEADER, "v2")
                3 -> {
                    put(TAO_SIGNATURE_VERSION_HEADER, "v3")
                    put(TAO_SIGNER_HEADER, signing.signer)
                    put(TAO_HOST_HEADER, origin)
                }
            }
        }
    }

    /**
     * Whether a request to `target` refused with `error`, signed as `signing`, goes once more
     * ([taoRetryFor]) — each kind of retry once, kept in `used`; what it needs is done here. A request
     * whose signer is `forced` never changes it here.
     */
    private fun mayRetry(error: TaoServerException, signing: TaoSigning, method: String, target: String, forced: Boolean, used: MutableSet<String>): Boolean {
        val reason = taoRetryFor(error, signing, canSignAsDevice(method, target)) ?: return false
        if (forced && (reason == TaoRetry.DEVICE || reason == TaoRetry.ACCOUNT)) return false
        if (!used.add(reason.budget)) return false
        when (reason) {
            TaoRetry.CLOCK -> memory.clock.adopt(checkNotNull(error.serverTime))
            TaoRetry.V2 -> memory.requestV2Servers += baseUrl
            // A broker that says so takes canon v3, whatever this device read of its capabilities.
            TaoRetry.DEVICE -> { setBound(true); memory.requestV3Servers += baseUrl }
            TaoRetry.ACCOUNT -> setBound(false)
        }
        return true
    }

    /**
     * A `GET /v1/server-info` that succeeded: its `server_time` sets the clock's offset again
     * (docs/protocol.md "The device's clock"), and its capabilities say whether requests sign v2.
     */
    private fun noteServerInfo(body: ByteArray) {
        val json = try { JSONObject(body.toString(Charsets.UTF_8)) } catch (_: Exception) { return }
        // Unix seconds (docs/protocol.md); a value in milliseconds is read as such.
        json.optLong("server_time").takeIf { it > 0 }?.let { memory.clock.adopt(taoTimestampMillis(it) / 1000) }
        val capabilities = taoCapabilities(json)
        if (TAO_REQUEST_V2 in capabilities) memory.requestV2Servers += baseUrl else memory.requestV2Servers -= baseUrl
        if (TAO_REQUEST_V3 in capabilities) memory.requestV3Servers += baseUrl else memory.requestV3Servers -= baseUrl
        if (TAO_DEVICE_KEYS_V2 in capabilities) memory.deviceKeysV2Servers += baseUrl else memory.deviceKeysV2Servers -= baseUrl
        if (TAO_TRANSFER_V2 in capabilities) memory.transferV2Servers += baseUrl else memory.transferV2Servers -= baseUrl
        memory.capabilitiesKnown += baseUrl
    }

    /**
     * The capabilities before this device's first signed request: `GET /v1/server-info`, unsigned, when
     * no answer of this broker was read yet in this process — so a new device registers with a
     * certificate v2 where the broker takes one. One that cannot say is asked again later.
     */
    private suspend fun learnCapabilities() {
        if (baseUrl in memory.capabilitiesKnown || stopped) return
        withContext(Dispatchers.IO) {
            try {
                val connection = openConnection(URI.create(baseUrl + SERVER_INFO_PATH))
                try {
                    connection.requestMethod = "GET"
                    connection.instanceFollowRedirects = false
                    connection.useCaches = false
                    connection.connectTimeout = CONNECT_TIMEOUT_MS
                    connection.readTimeout = READ_TIMEOUT_MS
                    connection.setRequestProperty("Accept", "application/json")
                    if (connection.responseCode == 200) noteServerInfo(connection.inputStream.use { TaoResponseBytes.read(it, TaoResponseBytes.SMALL_RESPONSE_LIMIT) })
                } finally {
                    connection.disconnect()
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
            }
        }
    }

    private fun tell(error: TaoServerException) {
        taoWipeSignal(error)?.let(onDeviceWiped)
        if (taoDeviceSignedOut(error)) onSignedOut()
        taoAccountFrozen(error)?.let(onAccountFrozen)
        if (error.status == 401 && error.code == "key_rotated") {
            if (taoCertificateOnlyStale(error.keyGeneration, identity.keyGeneration().toLong(), identity.hasRequestKey())) onCertificateStale()
            else onKeyRotated(error.keyChain)
        }
    }

    // MARK: Frozen accounts (docs/protocol.md "Frozen accounts")

    /** `GET /v1/accounts/me/freeze`: the one request a frozen account may sign. */
    suspend fun freezeState(): TaoFreezeState = TaoFreezeState.fromJson(JSONObject(request("GET", "/v1/accounts/me/freeze")))

    /**
     * Registers this device; one registered already (another launch, another install) is fine. With
     * `device-keys-v2` (docs/client.md "Device request keys") its certificate v2 goes with it, signed by
     * the account's key, and a new device is bound from the answer; `409 device_key_bound` — another
     * installation bound this id first — is [TaoDeviceKeyBoundException].
     */
    suspend fun registerDevice(label: String) {
        try {
            registerNewDevice(label)
        } catch (error: TaoServerException) {
            if (error.status != 409) throw error
            if (error.code == "device_key_bound") throw TaoDeviceKeyBoundException()
        }
    }

    /**
     * `POST /v1/devices` for this device id, every refusal an error — Move to a New ID (docs/client.md
     * "Device request keys"): with `device-keys-v2`, its certificate v2 goes with it and binds it.
     */
    suspend fun registerNewDevice(label: String) {
        learnCapabilities()
        val withKey = supportsDeviceKeysV2 && identity.hasRequestKey()
        val body = jsonObject("device_id" to deviceId, "label" to label).apply { if (withKey) put("device_key", deviceKeyV2()) }
        request("POST", "/v1/devices", body.toString())
        if (withKey) setBound(true)
    }

    /**
     * This device's FCM token, replacing any token it registered before (docs/protocol.md "push-token"), with the
     * extra pushes the app takes (`accepts`, docs/protocol.md "Push tags and extra pushes"; empty for none) and the
     * account's `push_tag`, which comes back in every push for it.
     */
    suspend fun registerPushToken(token: String, packageName: String, accepts: String = "", pushTag: String = "") {
        request("POST", "/v1/devices/${encodePathSegment(deviceId)}/push-token",
            JSONObject().put("platform", "fcm").put("token", token).put("bundle_id", packageName)
                .apply { if (accepts.isNotEmpty()) put("accepts", JSONArray(accepts.split(' ')))
                    if (pushTag.isNotEmpty()) put("push_tag", pushTag) }.toString())
    }

    /** The account's muted chats (`GET /v1/mutes`, docs/protocol.md "Muted chats"). */
    suspend fun mutes(): TaoMutes = TaoMutes.fromJson(JSONObject(request("GET", "/v1/mutes")))

    /** Mutes a chat until `untilMs`, or for good with null (`PUT /v1/chats/{chat}/mute`). */
    suspend fun muteChat(chatId: String, untilMs: Long?): TaoMuteAnswer = muteAnswer(request("PUT", "/v1/chats/${encodePathSegment(chatId)}/mute",
        JSONObject().apply { if (untilMs == null) put("forever", true) else put("until_ms", untilMs) }.toString()))

    /** Ends a chat's mute (`DELETE /v1/chats/{chat}/mute`): fine for one that has none. */
    suspend fun unmuteChat(chatId: String): TaoMuteAnswer = muteAnswer(request("DELETE", "/v1/chats/${encodePathSegment(chatId)}/mute"))

    private fun muteAnswer(body: String): TaoMuteAnswer =
        JSONObject(body).let { json -> TaoMuteAnswer(json.optLong("revision"), json.optJSONObject("mute")?.let(TaoMute::fromJson)?.second) }

    suspend fun roster(): RemoteRoster {
        val json = JSONObject(request("GET", "/v1/roster"))
        val contacts = json.optJSONArray("contacts") ?: JSONArray()
        val removed = json.optJSONArray("removed") ?: JSONArray()
        return RemoteRoster(
            contacts = (0 until contacts.length()).map { remoteContact(contacts.getJSONObject(it), rosterName = true, keyChains = memory.keyChains) },
            removed = (0 until removed.length()).mapNotNull { removed.optJSONObject(it)?.optString("account_id")?.takeIf(String::isNotEmpty) }.toSet()
        )
    }

    suspend fun createContactBundle(title: String, accountIds: List<String>): String =
        JSONObject(request("POST", "/v1/contact-bundles", JSONObject().put("title", title).put("account_ids", JSONArray(accountIds)).toString()))
            .getString("qr_payload")

    /** The name, picture and video avatar an account gave itself (`GET /v1/accounts/{id}`). */
    suspend fun profile(accountId: String): TaoRemoteProfile {
        if (!taoIsAccountId(accountId)) throw TaoInvalidAccountId(accountId)
        val json = JSONObject(request("GET", "/v1/accounts/${encodePathSegment(accountId)}"))
        val name = if (json.isNull("display_name")) null else json.optString("display_name").trim().takeIf(String::isNotEmpty)
        return TaoRemoteProfile(name, json.optJSONObject("avatar")?.let { runCatching { TaoAttachment.fromJson(it) }.getOrNull() },
            TaoAvatarVideo.fromJson(json.optJSONObject("avatar_video")))
    }

    /**
     * Our own name and picture as the server publishes them (`PUT /v1/accounts/me/profile`): the
     * picture only when it changed — a new one, or `null` to clear it — so a name change never
     * touches a photo another device published. Returns the video avatar the broker still holds
     * after it: a different still or none drops it, the stored one re-sent keeps it.
     */
    /** `PUT /v1/accounts/me/keys` (docs/protocol.md "Key bundle v2"): this account's checkable signature over its own keys. */
    suspend fun updateAccountKeys(bundle: TaoKeyBundle): RemoteContact =
        remoteContact(JSONObject(request("PUT", "/v1/accounts/me/keys", JSONObject().put("key_bundle", bundle.toJson()).toString())), keyChains = memory.keyChains)

    suspend fun updateProfile(displayName: String, avatar: TaoAvatarChange = TaoAvatarChange.Keep): TaoAvatarVideo? {
        val response = request("PUT", "/v1/accounts/me/profile", taoProfileBody(displayName, avatar).toString())
        return try { TaoAvatarVideo.fromJson(JSONObject(response).optJSONObject("avatar_video")) } catch (_: Exception) { null }
    }

    /**
     * Our video avatar (`PUT /v1/accounts/me/avatar-video`), sent after the profile `PUT` that set its
     * still — which drops any video before it. Returns the video the broker names now.
     */
    suspend fun setAvatarVideo(bytes: ByteArray): TaoAvatarVideo? {
        val body = JSONObject().put("mime_type", TaoAvatarVideo.MIME_TYPE).put("data", TaoBlobCrypto.encode(bytes)).toString()
        return TaoAvatarVideo.fromJson(JSONObject(request("PUT", "/v1/accounts/me/avatar-video", body)).optJSONObject("avatar_video"))
    }

    /**
     * The bytes of an account's video avatar (`GET /v1/accounts/{id}/avatar-video`, public, so not
     * signed), which must be the video `video` names: its size and its SHA-256.
     */
    suspend fun avatarVideo(accountId: String, video: TaoAvatarVideo): ByteArray = withContext(Dispatchers.IO) {
        if (!taoIsAccountId(accountId)) throw TaoInvalidAccountId(accountId)
        val connection = openConnection(URI.create(baseUrl + "/v1/accounts/${encodePathSegment(accountId)}/avatar-video"))
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = CONNECT_TIMEOUT_MS
            connection.readTimeout = READ_TIMEOUT_MS
            val status = connection.responseCode
            if (status != 200) throw TaoServerException(status, "Tao server returned HTTP $status for a video avatar", null)
            check(connection.contentType?.substringBefore(';')?.trim() == TaoAvatarVideo.MIME_TYPE) { "A video avatar must be an MP4." }
            val bytes = connection.inputStream.use { TaoResponseBytes.read(it, TaoAvatarVideo.MAX_BYTES) }
            check(bytes.size.toLong() == video.sizeBytes && TaoBlobCrypto.sha256(bytes) == video.sha256) { "The video avatar does not match its digest." }
            bytes
        } finally {
            connection.disconnect()
        }
    }

    /**
     * Deletes this account on the server, for good (docs/protocol.md "Deleting an account"), with the statement
     * signed by this account ("Signed orders": its other devices leave on it, not on the broker's word).
     */
    suspend fun deleteAccount() {
        val accountId = identity.publicIdentity().accountId
        request("DELETE", "/v1/accounts/me",
            TaoSignedOrders.statementBodyFor(identity, accountId, TaoWipeMarker.BY_ACCOUNT, System.currentTimeMillis()))
    }

    /**
     * Whether this account is in We and who is, with the list the admin signed (docs/protocol.md "Who
     * is in We", "We's signed member list"); 404 from a broker without We.
     */
    suspend fun we(): TaoWeAnswer = weAnswer(request("GET", "/v1/we"))

    /** `GET /v1/we/revisions`: the signed lists of We the account may see, oldest first, unchecked; 404 from a broker before it. */
    suspend fun weRevisions(): List<team.oranges.tao.core.GroupRevisionRecord> =
        TaoGroupChain.fromJson(JSONObject(request("GET", "/v1/we/revisions")), TaoWe.CHAT_ID).revisions

    /** `PUT /v1/we/document`: the next list of We this account, the server admin, signed. */
    suspend fun putWeDocument(document: team.oranges.tao.core.GroupDocument): TaoWeAnswer =
        weAnswer(request("PUT", "/v1/we/document", JSONObject().put("document", document.toJson()).toString()))

    private fun weAnswer(body: String): TaoWeAnswer = TaoWeAnswer.fromJson(JSONObject(body).also { json ->
        val members = json.optJSONArray("members") ?: return@also
        for (index in 0 until members.length()) members.optJSONObject(index)?.let { member ->
            member.optJSONArray("key_chain")?.let { memory.keyChains.register(member.optString("account_id"), it.toString()) }
        }
    })

    /**
     * The copies of one We message (docs/protocol.md "Writing to We"), in requests of at most
     * [TaoWe.COPIES_PER_REQUEST]; sending the same copies again stores nothing twice.
     */
    suspend fun sendWe(copies: JSONArray): TaoWeSendResult {
        val all = (0 until copies.length()).map { copies.getJSONObject(it) }
        return TaoWeSendResult.merge(all.chunked(TaoWe.COPIES_PER_REQUEST).map { chunk ->
            TaoWeSendResult.fromJson(JSONObject(request("POST", "/v1/we/messages", JSONObject().put("copies", JSONArray(chunk)).toString())))
        })
    }

    // MARK: Groups (docs/protocol.md "Groups")

    /** `GET /v1/groups`; the key chains of the accounts it names are kept as `GET /v1/we`'s are (unchecked otherwise). */
    suspend fun groups(): TaoGroupsAnswer = TaoGroupsAnswer.fromJson(JSONObject(request("GET", "/v1/groups")).also(::registerGroupChains))

    /** `GET /v1/groups/{id}/revisions`: the chain the account may see, unchecked. */
    suspend fun groupRevisions(groupId: String): TaoGroupChain =
        TaoGroupChain.fromJson(JSONObject(request("GET", "/v1/groups/${encodePathSegment(groupId)}/revisions")), groupId)

    /** `PUT /v1/groups/{id}`: a revision the admin signed; `readd` names who left and comes back. */
    suspend fun putGroup(document: team.oranges.tao.core.GroupDocument, readd: Collection<String> = emptyList()): TaoGroupWire? =
        TaoGroupWire.fromJson(JSONObject(request("PUT", "/v1/groups/${encodePathSegment(document.groupId)}",
            JSONObject().put("document", document.toJson()).put("readd", JSONArray(readd.sorted())).toString())).also(::registerMemberChains))

    /** `POST /v1/groups/{id}/leave` with this account's signed statement. */
    suspend fun leaveGroup(statement: team.oranges.tao.core.GroupLeave): TaoGroupWire? =
        TaoGroupWire.fromJson(JSONObject(request("POST", "/v1/groups/${encodePathSegment(statement.groupId)}/leave",
            JSONObject().put("statement", statement.toJson()).toString())))

    /** The copies of one group message (docs/protocol.md "Writing to a group"), in requests of at most [TaoGroups.COPIES_PER_REQUEST]. */
    suspend fun sendGroup(groupId: String, copies: JSONArray): TaoGroupSendResult {
        val all = (0 until copies.length()).map { copies.getJSONObject(it) }
        return TaoWeSendResult.merge(all.chunked(TaoGroups.COPIES_PER_REQUEST).map { chunk ->
            TaoWeSendResult.fromJson(JSONObject(request("POST", "/v1/groups/${encodePathSegment(groupId)}/messages",
                JSONObject().put("copies", JSONArray(chunk)).toString())))
        })
    }

    /** The server admin's people (`GET /v1/server-admin`), for New Group and Add Members…; 403 for anyone else. */
    suspend fun groupCandidates(): List<TaoGroupCandidate> = taoGroupCandidates(JSONObject(request("GET", "/v1/server-admin", maxJsonBytes = 16L * 1024 * 1024)))

    private fun registerMemberChains(json: JSONObject) {
        val members = json.optJSONArray("members") ?: return
        for (index in 0 until members.length()) members.optJSONObject(index)?.let { member ->
            member.optJSONArray("key_chain")?.let { memory.keyChains.register(member.optString("account_id"), it.toString()) }
        }
    }

    private fun registerGroupChains(json: JSONObject) {
        json.optJSONObject("admin")?.let { admin -> admin.optJSONArray("key_chain")?.let { memory.keyChains.register(admin.optString("account_id"), it.toString()) } }
        val groups = json.optJSONArray("groups") ?: return
        for (index in 0 until groups.length()) groups.optJSONObject(index)?.let(::registerMemberChains)
    }

    /**
     * Deletes the stored copies of messages deleted for both sides (`POST /v1/messages/delete`,
     * docs/protocol.md "Deleting Messages"): `body` names the chat and the ids. Idempotent.
     */
    suspend fun deleteMessages(body: JSONObject): JSONObject = JSONObject(request("POST", "/v1/messages/delete", body.toString()))

    /**
     * What Settings › Server Info shows (docs/protocol.md `GET /v1/server-info`): the counts from the
     * signed `GET /v1/server-info/stats` where the broker lists `signed-stats` (docs/protocol.md
     * "Server stats"), else from `server-info` itself.
     */
    suspend fun serverInfo(): TaoServerInfo {
        val json = serverInfoJson()
        val info = taoServerInfo(json)
        if (TAO_SIGNED_STATS !in taoCapabilities(json)) return info
        // While that read fails the counts are "—" (docs/client-ui.md §4.17): the public ones are only zeros.
        return try {
            info.copy(stats = taoServerStats(JSONObject(request("GET", "/v1/server-info/stats", maxJsonBytes = 1024L * 1024))))
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            info.copy(stats = emptyMap(), statsUnavailable = true)
        }
    }

    // MARK: System messages (docs/protocol.md "System messages")

    /** `GET /v1/system-messages?after=…&limit=…`: one page, oldest first. */
    suspend fun systemMessages(after: Long, limit: Int = TaoSystemMessages.PAGE): TaoSystemPage =
        TaoSystemPage.fromJson(JSONObject(request("GET", "/v1/system-messages?after=$after&limit=$limit", maxJsonBytes = 4L * 1024 * 1024)))

    /** `PUT /v1/system-messages/read`: shared by the account's devices; returns what the broker keeps. */
    suspend fun markSystemMessagesRead(upToId: Long): Long =
        JSONObject(request("PUT", "/v1/system-messages/read", JSONObject().put("up_to_id", upToId).toString())).optLong("read_up_to_id", upToId)

    suspend fun history(): List<RemoteEnvelope> {
        val messages = mutableListOf<RemoteEnvelope>()
        var beforeSequence: Long? = null
        while (true) {
            val query = buildString {
                append("?limit=500")
                beforeSequence?.let { append("&before_sequence=").append(it) }
            }
            val response = JSONObject(
                request("GET", "/v1/history/${encodePathSegment(deviceId)}$query")
            )
            val page = response.optJSONArray("messages") ?: JSONArray()
            val sequences = response.optJSONObject("server_sequences")
            for (index in 0 until page.length()) {
                val message = page.getJSONObject(index)
                val messageId = message.getString("message_id")
                val sequence = sequences
                    ?.takeIf { it.has(messageId) && !it.isNull(messageId) }
                    ?.getLong(messageId)
                messages += message.toRemoteEnvelope(sequence)
            }
            if (!response.optBoolean("has_more")) return messages
            val nextSequence = response.optLong("next_before_sequence").takeUnless {
                response.isNull("next_before_sequence")
            }
            check(nextSequence != null && (beforeSequence == null || nextSequence < beforeSequence)) {
                "The Tao server returned an invalid history cursor."
            }
            beforeSequence = nextSequence
        }
    }

    /**
     * The retained history around one transport message, oldest first
     * (`GET /v1/history/{device}/around/{message}`): for a message that is not here yet. 404 when
     * the server no longer keeps it.
     */
    suspend fun historyAround(transportMessageId: String, limit: Int = 120): List<RemoteEnvelope> {
        val response = JSONObject(request("GET", "/v1/history/${encodePathSegment(deviceId)}/around/${encodePathSegment(transportMessageId)}?limit=$limit"))
        val page = response.optJSONArray("messages") ?: JSONArray()
        val sequences = response.optJSONObject("server_sequences")
        return (0 until page.length()).map { index ->
            val message = page.getJSONObject(index)
            val messageId = message.getString("message_id")
            message.toRemoteEnvelope(sequences?.takeIf { it.has(messageId) && !it.isNull(messageId) }?.getLong(messageId))
        }
    }

    /** The chat's pinned messages, newest first (docs/protocol.md "Pinned Messages"). */
    suspend fun chatPins(peerAccountId: String): List<TaoPin> {
        val pins = JSONObject(request("GET", "/v1/chats/${encodePathSegment(peerAccountId)}/pins")).optJSONArray("pins") ?: JSONArray()
        return (0 until pins.length()).map { taoPin(pins.getJSONObject(it)) }
    }

    /** Pins a message by both of its ids, so any device can find it and fetch the history around it. */
    suspend fun pinMessage(peerAccountId: String, ref: TaoMessageRef): TaoPin {
        val messageRef = JSONObject().apply {
            ref.clientMessageId?.let { put("client_message_id", it) }
            ref.transportMessageId?.let { put("transport_message_id", it) }
        }
        return taoPin(JSONObject(request("POST", "/v1/chats/${encodePathSegment(peerAccountId)}/pins",
            JSONObject().put("message_ref", messageRef).toString())))
    }

    suspend fun unpinMessage(peerAccountId: String, pinId: String) {
        request("DELETE", "/v1/chats/${encodePathSegment(peerAccountId)}/pins/${encodePathSegment(pinId)}")
    }

    /** A bot's banner for this account, still encrypted, and when the bot last set it; null when it has none. */
    suspend fun chatBanner(botAccountId: String): Pair<RemoteEnvelope, Long>? {
        val banner = JSONObject(request("GET", "/v1/chats/${encodePathSegment(botAccountId)}/banner")).optJSONObject("banner") ?: return null
        return banner.getJSONObject("envelope").toRemoteEnvelope() to banner.optLong("updated_at")
    }

    /** Whether an account has a device connected right now (`GET /v1/presence/{id}`); asked for bots only. */
    suspend fun presence(accountId: String): Boolean =
        JSONObject(request("GET", "/v1/presence/${encodePathSegment(accountId)}")).optBoolean("online")

    /** The bots allowed to post this account's own messages into their chat (docs/protocol.md "Delegated Self-Sync"). */
    suspend fun selfSyncDelegates(): Set<String> = taoSelfSyncDelegates(JSONObject(request("GET", "/v1/delegations")))

    /** Grants (`PUT`, idempotent) or revokes (`DELETE`) a bot's self-sync. */
    suspend fun setSelfSyncDelegation(botAccountId: String, enabled: Boolean) {
        val path = "/v1/delegations/${encodePathSegment(botAccountId)}"
        if (enabled) request("PUT", path, JSONObject().put("scope", SELF_SYNC_SCOPE).toString()) else request("DELETE", path)
    }

    suspend fun inbox(): RemoteInbox =
        RemoteInbox.fromJson(JSONObject(request("GET", "/v1/inbox/${encodePathSegment(deviceId)}"))) { it.toRemoteEnvelope() }

    /** A request of the call engine (docs/protocol.md "Calls"), and its answer. */
    suspend fun callRequest(method: String, path: String, body: JSONObject? = null): JSONObject =
        JSONObject(request(method, path, body?.toString(), maxJsonBytes = 1024L * 1024))

    /** The live socket that also tells of calls (docs/protocol.md "Calls", "Live sockets"), signed for one opening; null while this account stays off the network. */
    suspend fun callSocket(): TaoCallSocketRequest? = withContext(Dispatchers.IO) {
        if (stopped) return@withContext null
        val target = "/v1/live/${encodePathSegment(deviceId)}?calls=1"
        TaoCallSocketRequest(baseUrl + target, signedHeaders("GET", target, ByteArray(0)))
    }

    /** An envelope as the broker sends it, such as a call's invite. */
    fun envelope(json: JSONObject): RemoteEnvelope = json.toRemoteEnvelope()

    /** How far the account has read each chat, on every device (`GET /v1/read-state`, docs/protocol.md "Read State"). */
    suspend fun readState(): TaoReadState = TaoReadState.fromJson(JSONObject(request("GET", "/v1/read-state")))

    /**
     * A chat read here up to a position, or marked unread (`PUT /v1/chats/{peer}/read`); returns the
     * row the broker keeps, or null when its answer is not one (the report was taken all the same).
     */
    suspend fun reportRead(report: TaoReadReport): TaoReadRow? {
        val response = request("PUT", "/v1/chats/${encodePathSegment(report.chatId)}/read", report.body().toString())
        return try { TaoReadRow.fromJson(JSONObject(response)) } catch (_: org.json.JSONException) { null }
    }

    suspend fun acknowledge(messageIds: List<String>) {
        if (messageIds.isEmpty()) return
        request(
            "POST",
            "/v1/inbox/${encodePathSegment(deviceId)}/ack",
            JSONObject().put("message_ids", JSONArray(messageIds)).toString()
        )
    }

    /** `GET /v1/server-info` as it is: the capabilities and the broker's `public_url` ([taoCapabilities], [taoPublicUrl]). */
    suspend fun serverInfoJson(): JSONObject = JSONObject(request("GET", "/v1/server-info", maxJsonBytes = 1024L * 1024))

    suspend fun miniAppCapabilities(): Set<String> = taoCapabilities(serverInfoJson())

    // MARK: Account transfer v2 (docs/protocol.md "Account transfer v2"): the offering device's signed routes

    /** Whether this broker lists `transfer-v2`, as its last `GET /v1/server-info` in this process said; null before one. */
    val supportsTransferV2: Boolean? get() = if (baseUrl in memory.capabilitiesKnown) baseUrl in memory.transferV2Servers else null

    /** `POST /v1/transfers`: a rendezvous of ten minutes; its id and its end (Unix ms). */
    suspend fun createTransfer(): Pair<String, Long> {
        val json = JSONObject(request("POST", "/v1/transfers", "{}"))
        return json.getString("transfer_id") to json.getLong("expires_at")
    }

    /** `GET /v1/transfers/{t}`, `PUT …/payload` and `DELETE /v1/transfers/{t}`. */
    val transferOfferApi: TaoTransferOfferApi get() = object : TaoTransferOfferApi {
        override suspend fun status(transferId: String) =
            TaoTransferStatus.fromJson(JSONObject(request("GET", "/v1/transfers/${encodePathSegment(transferId)}")))
        override suspend fun putPayload(transferId: String, sealed: String) {
            request("PUT", "/v1/transfers/${encodePathSegment(transferId)}/payload", JSONObject().put("sealed", sealed).toString())
        }
        override suspend fun cancel(transferId: String) {
            request("DELETE", "/v1/transfers/${encodePathSegment(transferId)}")
        }
    }

    /**
     * The map styles (docs/protocol.md "Maps"), or null when the server has none (404). Its body is
     * never put in an error: the URLs may carry the map provider's key.
     */
    suspend fun mapsConfig(): TaoMapStyles? {
        val body = try { request("GET", "/v1/maps/config", maxJsonBytes = 65536) }
        catch (error: TaoServerException) {
            if (error.status == 404) return null
            throw TaoServerException(error.status, "Tao server returned HTTP ${error.status} for the map styles", error.code)
        }
        return TaoMapStyles.fromJson(JSONObject(body))
    }

    suspend fun miniAppIcon(instanceId: String, hash: String): ByteArray =
        requestBytes("GET", "/v1/mini-apps/${encodePathSegment(instanceId)}/icon", iconHash = hash)

    suspend fun miniApps(): List<TaoMiniAppSummary> {
        val rows = JSONObject(request("GET", "/v1/mini-apps")).getJSONArray("instances")
        return (0 until rows.length()).map { TaoMiniAppSummary.fromJson(rows.getJSONObject(it)) }
    }

    suspend fun orderMiniApps(instanceIds: List<String>): List<TaoMiniAppSummary> {
        val rows = JSONObject(request("PUT", "/v1/mini-apps/order", JSONObject().put("instance_ids", JSONArray(instanceIds)).toString())).getJSONArray("instances")
        return (0 until rows.length()).map { TaoMiniAppSummary.fromJson(rows.getJSONObject(it)) }
    }

    suspend fun deleteMiniApp(instanceId: String) {
        request("DELETE", "/v1/mini-apps/${encodePathSegment(instanceId)}")
    }

    suspend fun pinMiniApp(instanceId: String, pinned: Boolean): TaoMiniAppSummary = TaoMiniAppSummary.fromJson(JSONObject(
        request("PUT", "/v1/mini-apps/${encodePathSegment(instanceId)}/pin", JSONObject().put("pinned", pinned).toString())
    ))

    /** Throws [TaoMiniAppsUnsupported] when the server does not list `mini-apps`. */
    suspend fun launchMiniApp(instanceId: String): JSONObject {
        val capabilities = JSONObject(request("GET", "/v1/server-info"))
            .optJSONArray("capabilities") ?: JSONArray()
        if ((0 until capabilities.length()).none { capabilities.optString(it) == "mini-apps" }) throw TaoMiniAppsUnsupported()
        return JSONObject(request("POST", "/v1/mini-apps/${encodePathSegment(instanceId)}/launch", "{}"))
    }

    suspend fun miniAppState(instanceId: String): JSONObject = JSONObject(
        request("GET", "/v1/mini-apps/${encodePathSegment(instanceId)}/state")
    )

    suspend fun setMiniAppState(instanceId: String, state: JSONObject, expectedVersion: Long): JSONObject =
        JSONObject(
            request(
                "PUT",
                "/v1/mini-apps/${encodePathSegment(instanceId)}/state",
                JSONObject().put("state", state).put("expected_version", expectedVersion).toString()
            )
        )

    suspend fun sendMiniAppEvent(instanceId: String, event: JSONObject): JSONObject = JSONObject(
        request(
            "POST",
            "/v1/mini-apps/${encodePathSegment(instanceId)}/events",
            JSONObject().put("event_id", java.util.UUID.randomUUID().toString()).put("event", event).toString()
        )
    )

    suspend fun fileVaultInfo(): TaoFileVaultConfig? = TaoFileVaultConfig.advertised(JSONObject(request("GET", "/v1/server-info", maxJsonBytes = 1024L * 1024)))

    suspend fun fileVaultEnabled(): Boolean = JSONObject(request("GET", "/v1/accounts/me/file-vault", maxJsonBytes = 65536)).getBoolean("enabled")

    suspend fun setFileVaultEnabled(enabled: Boolean): Boolean = JSONObject(request("PUT", "/v1/accounts/me/file-vault", JSONObject().put("enabled", enabled).toString(), maxJsonBytes = 65536)).getBoolean("enabled")

    suspend fun addFileReader(fileId: String, accountId: String) {
        request("POST", "/v1/files/${encodePathSegment(fileId)}/readers", JSONObject().put("account_id", accountId).toString(), maxJsonBytes = 65536)
    }

    /**
     * `POST /v1/subscriptions/request`; with `bundleCode` the broker accepts at once when the contact
     * issued that bundle (docs/protocol.md "Contact Bundle Invites"). Returns the state it answered with.
     */
    suspend fun requestSubscription(contactId: String, bundleCode: String? = null): String {
        val body = jsonObject("target_account_id" to contactId)
        if (bundleCode != null) body.put("bundle_code", bundleCode)
        return JSONObject(request("POST", "/v1/subscriptions/request", body.toString())).optString("state")
    }

    /** The accounts that asked to add this one and wait for an answer (`GET /v1/subscriptions/pending`). */
    suspend fun pendingSubscriptions(): List<String> {
        val requests = JSONObject(request("GET", "/v1/subscriptions/pending")).optJSONArray("requests") ?: JSONArray()
        return (0 until requests.length()).mapNotNull { requests.optJSONObject(it)?.optString("requester_account_id")?.takeIf(String::isNotEmpty) }
    }

    suspend fun revokeSubscription(accountId: String) {
        request("POST", "/v1/subscriptions/revoke", jsonObject("other_account_id" to accountId).toString())
    }

    suspend fun sendEnvelope(envelope: JSONObject, maxJsonBytes: Long? = null): Long? {
        val response = JSONObject(request("POST", "/v1/messages", envelope.toString(), maxJsonBytes = maxJsonBytes))
        return if (response.isNull("server_sequence")) null else response.getLong("server_sequence")
    }

    suspend fun sendSavedEnvelope(envelope: JSONObject): Long? {
        val response = JSONObject(request("POST", "/v1/saved-messages", envelope.toString()))
        return if (response.isNull("server_sequence")) null else response.getLong("server_sequence")
    }

    /**
     * `uploaded` gets the descriptor with the exact ciphertext the server now holds, for a local cache.
     * `mode` is [taoFileUploadMode] of what the broker lists. A raw upload sends the ciphertext as it
     * is; a JSON one is written straight into one array, base64 and all: a 64 MiB video must not be
     * held as a string, a JSON string and their bytes at once. Sealing, hashing and the cache write
     * run here, off the main thread, whatever thread the caller is on.
     */
    suspend fun uploadFile(recipientAccountId: String, plaintext: ByteArray, mode: TaoFileUploadMode = TaoFileUploadMode.JSON,
                           uploaded: (TaoBlobDescriptor, ByteArray) -> Unit = { _, _ -> }): TaoBlobDescriptor = withContext(Dispatchers.IO) {
        val key = TaoBlobCrypto.newKey()
        try {
            val size = TaoBlobCrypto.PART_PLAINTEXT_BYTES
            if (plaintext.size <= size) return@withContext uploadPart(recipientAccountId, plaintext, 0, plaintext.size, key, mode, uploaded)
            // A file bigger than one upload goes in parts (docs/protocol.md "Big files in parts").
            val parts = (0 until plaintext.size step size).map { offset ->
                uploadPart(recipientAccountId, plaintext, offset, minOf(size, plaintext.size - offset), key, mode, uploaded)
            }
            taoPartsDescriptor(parts, plaintext.size.toLong())
        } finally { key.fill(0) }
    }

    /**
     * [uploadFile] for a file read from `input` as it goes up: a part at a time is in memory, never the
     * whole file, so a video of a gigabyte goes as well as a photo. `sizeHint`, when the file's length
     * is known, sizes the first buffer.
     */
    suspend fun uploadFile(recipientAccountId: String, input: java.io.InputStream, sizeHint: Long?, mode: TaoFileUploadMode,
                           uploaded: (TaoBlobDescriptor, ByteArray) -> Unit = { _, _ -> }): TaoBlobDescriptor = withContext(Dispatchers.IO) {
        val key = TaoBlobCrypto.newKey()
        val size = TaoBlobCrypto.PART_PLAINTEXT_BYTES
        val buffer = taoReadUpTo(input, size, sizeHint)
        try {
            var next = if (buffer.size == size) input.read() else -1
            if (next < 0) return@withContext uploadPart(recipientAccountId, buffer, 0, buffer.size, key, mode, uploaded)
            val parts = ArrayList<TaoBlobDescriptor>()
            var length = buffer.size
            var total = 0L
            // No reader takes more than MAX_PARTS (docs/protocol.md "Big files in parts"): refused before any upload.
            require(sizeHint == null || sizeHint <= TaoBlobCrypto.MAX_FILE_BYTES) { "File too large" }
            while (true) {
                require(parts.size < TaoBlobCrypto.MAX_PARTS) { "File too large" }
                parts += uploadPart(recipientAccountId, buffer, 0, length, key, mode, uploaded)
                total += length
                if (next < 0) break
                buffer[0] = next.toByte()
                length = 1 + taoReadFully(input, buffer, 1)
                next = if (length == size) input.read() else -1
            }
            taoPartsDescriptor(parts, total)
        } finally { buffer.fill(0); key.fill(0) }
    }

    /**
     * Seals `length` bytes of `plaintext` from `offset` under `key` — a whole small file, or one part —
     * and uploads them, again as a freshly signed request when the link drops (up to [TAO_FILE_RETRIES]
     * times); the receipt must describe exactly the bytes sent. The one-file descriptor it returns is
     * what `uploaded` hears with the ciphertext, for the cache.
     */
    private suspend fun uploadPart(recipientAccountId: String, plaintext: ByteArray, offset: Int, length: Int, key: ByteArray,
                                   mode: TaoFileUploadMode, uploaded: (TaoBlobDescriptor, ByteArray) -> Unit): TaoBlobDescriptor {
        val ciphertext = TaoBlobCrypto.seal(plaintext, offset, length, key)
        var retries = 0
        var answer: JSONObject? = null
        while (answer == null) {
            val upload = taoFileUploadRequest(recipientAccountId, ciphertext, mode)
            try {
                answer = JSONObject(requestBytes("POST", upload.path, maxJsonBytes = TaoResponseBytes.SMALL_RESPONSE_LIMIT.toLong(), upload = upload).toString(Charsets.UTF_8))
            } catch (broken: IOException) {
                if (retries == TAO_FILE_RETRIES) throw broken
                retries++
            } finally {
                // A JSON body is a copy, done with now; a raw one is the ciphertext, still needed below.
                if (upload.body !== ciphertext) upload.body.fill(0)
            }
            if (answer == null) delay(1000L * retries)
        }
        val response = checkNotNull(answer)
        check(response.getLong("size_bytes") == ciphertext.size.toLong() && response.getString("sha256") == TaoBlobCrypto.sha256(ciphertext)) { "Invalid file upload receipt" }
        return TaoBlobDescriptor(response.getString("file_id"), TaoBlobCrypto.encode(key), response.getString("sha256"), length.toLong()).also { blob ->
            blob.validate()
            try { uploaded(blob, ciphertext) } catch (_: Exception) { } // a cache that cannot keep it costs one download
        }
    }

    /**
     * The ciphertext of `blob`, resumed where it broke off ([taoReceiveFile]). `onProgress` hears how
     * many of its bytes have arrived, and how many there are.
     */
    suspend fun fetchFile(blob: TaoBlobDescriptor, onProgress: ((Long, Long) -> Unit)? = null): ByteArray {
        blob.validate()
        require(blob.parts == null) { "A file in parts is fetched part by part" }
        val path = "/v1/files/${blob.fileId}"
        return withContext(Dispatchers.IO) {
            val retries = HashSet<String>()
            var file: ByteArray? = null
            while (file == null) {
                val signing = signing("GET", path)
                try {
                    file = taoReceiveFile(Math.toIntExact(blob.sizeBytes + 28), onProgress) {
                        signedConnection("GET", path, ByteArray(0), TAO_FILE_IDLE_TIMEOUT_MS, signing)
                    }
                } catch (error: TaoServerException) {
                    if (mayRetry(error, signing, "GET", path, forced = false, used = retries)) continue
                    tell(error)
                    throw error
                }
            }
            file
        }
    }

    /**
     * `POST /v1/ai/complete`: one message and the operation's prompt, answered by the server's AI
     * provider. Not end-to-end encrypted — the text reaches the server and OpenRouter as it is.
     */
    suspend fun completeAI(prompt: String, text: String): String =
        JSONObject(request("POST", "/v1/ai/complete", taoAIRequestBody(prompt, text).toString(), readTimeoutMs = AI_READ_TIMEOUT_MS)).getString("text")

    /** `GET /v1/accounts/{id}`; an id that is no account id (it came from the wire) is refused before any request. */
    suspend fun account(accountId: String, maxJsonBytes: Long? = null): RemoteContact {
        if (!taoIsAccountId(accountId)) throw TaoInvalidAccountId(accountId)
        return remoteContact(JSONObject(request("GET", "/v1/accounts/${encodePathSegment(accountId)}", maxJsonBytes = maxJsonBytes)), keyChains = memory.keyChains)
    }

    /** Adds (or keeps) a roster entry; the server keeps the kind it knows when we send none, as we do unless we know it. */
    suspend fun addRosterContact(accountId: String, kind: String? = null) {
        request("PUT", "/v1/roster/${encodePathSegment(accountId)}", JSONObject().apply { kind?.let { put("kind", it) } }.toString())
    }

    /**
     * An account's profile picture (`GET /v1/accounts/{id}/avatar`, public, so not signed), for a
     * contact card (docs/protocol.md "Contact Cards"): its bytes and type, or null when it has none.
     */
    suspend fun publicAvatar(accountId: String): Pair<String, ByteArray>? = withContext(Dispatchers.IO) {
        if (!taoIsAccountId(accountId)) return@withContext null
        val connection = openConnection(URI.create(baseUrl + "/v1/accounts/${encodePathSegment(accountId)}/avatar"))
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = CONNECT_TIMEOUT_MS
            connection.readTimeout = READ_TIMEOUT_MS
            val status = connection.responseCode
            if (status == 404) return@withContext null
            if (status != 200) throw TaoServerException(status, "Tao server returned HTTP $status for an avatar", null)
            val type = connection.contentType?.substringBefore(';')?.trim().orEmpty()
            check(type.startsWith("image/")) { "An avatar must be an image." }
            type to connection.inputStream.use { TaoResponseBytes.read(it, AVATAR_LIMIT) }
        } finally {
            connection.disconnect()
        }
    }

    suspend fun removeRosterContact(accountId: String) {
        request("DELETE", "/v1/roster/${encodePathSegment(accountId)}")
    }

    private suspend fun request(method: String, path: String, body: String? = null, maxJsonBytes: Long? = null, readTimeoutMs: Int = READ_TIMEOUT_MS,
                                signer: String? = null, allowStopped: Boolean = false): String =
        requestBytes(method, path, body, maxJsonBytes = maxJsonBytes, readTimeoutMs = readTimeoutMs, signer = signer,
            allowStopped = allowStopped).toString(Charsets.UTF_8)

    /**
     * A connection for a fresh signed request — a nonce of its own, never sent twice — with its
     * headers set and nothing sent yet.
     */
    private fun signedConnection(method: String, path: String, body: ByteArray, readTimeoutMs: Int, signing: TaoSigning = signing(method, path)): HttpURLConnection {
        // The URL goes out as it is built here, so its query is the one signed.
        val headers = signedHeaders(method, path, body, signing)
        return openConnection(URI.create(baseUrl + path)).apply {
            requestMethod = method
            instanceFollowRedirects = false
            // No response cache, even if one were ever installed for the process (docs/client.md "API requests").
            useCaches = false
            connectTimeout = CONNECT_TIMEOUT_MS
            readTimeout = readTimeoutMs
            headers.forEach { (name, value) -> setRequestProperty(name, value) }
            setRequestProperty("Accept", "application/json")
        }
    }

    /**
     * `upload` is a file's body, sent as its own type with the file idle timeout; it stays its
     * caller's array, which this does not wipe. A request the broker refuses for its clock or its
     * canon, or its signer (docs/client.md "Device request keys"), is signed afresh and sent once more
     * ([taoRetryFor]); any other refusal is told to [onDeviceWiped] or [onAccountFrozen] first when it
     * is theirs. `signer` forces who signs (canon v3), and then the signer is never changed here.
     */
    private suspend fun requestBytes(method: String, path: String, body: String? = null, iconHash: String? = null, maxJsonBytes: Long? = null,
                                     readTimeoutMs: Int = READ_TIMEOUT_MS, upload: TaoFileUploadRequest? = null, signer: String? = null,
                                     allowStopped: Boolean = false): ByteArray = withContext(Dispatchers.IO) {
        val bodyBytes = upload?.body ?: body?.toByteArray(Charsets.UTF_8) ?: ByteArray(0)
        try {
            val retries = HashSet<String>()
            var answer: ByteArray? = null
            while (answer == null) {
                val signing = signing(method, path, signer)
                try {
                    if (stopped && !allowStopped) throw TaoNetworkStoppedException()
                    answer = sendOnce(method, path, body != null, bodyBytes, iconHash, maxJsonBytes, readTimeoutMs, upload, signing)
                } catch (error: TaoServerException) {
                    if (mayRetry(error, signing, method, path, forced = signer != null, used = retries)) continue
                    tell(error)
                    throw error
                }
            }
            answer
        } finally {
            if (upload == null) bodyBytes.fill(0)
        }
    }

    /** One signed try of [requestBytes]: its answer, or the [TaoServerException] of a status outside 2xx, not yet told. */
    private suspend fun sendOnce(method: String, path: String, hasBody: Boolean, bodyBytes: ByteArray, iconHash: String?, maxJsonBytes: Long?,
                                 readTimeoutMs: Int, upload: TaoFileUploadRequest?, signing: TaoSigning): ByteArray {
        val connection = signedConnection(method, path, bodyBytes, if (upload != null) TAO_FILE_IDLE_TIMEOUT_MS else readTimeoutMs, signing)
        try {
            if (upload != null) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", upload.contentType)
                // Streamed as it is written: buffering a file upload would hold its body twice.
                connection.setFixedLengthStreamingMode(bodyBytes.size)
                taoWriteBody(connection, bodyBytes)
            } else if (hasBody) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.setFixedLengthStreamingMode(bodyBytes.size)
                connection.outputStream.use { it.write(bodyBytes) }
            }
            val status = connection.responseCode
            if (status !in 200..299) throw taoServerError(connection, status)
            if (iconHash != null) {
                check(status == 200 && connection.contentType in setOf("image/png", "image/jpeg", "image/webp"))
                val data = connection.inputStream.use { stream ->
                    val buffer = ByteArray(65537)
                    var count = 0
                    while (count < buffer.size) {
                        val read = stream.read(buffer, count, buffer.size - count)
                        if (read < 0) break
                        count += read
                    }
                    check(count <= 65536) { "Mini App icon exceeds 64 KiB" }
                    buffer.copyOf(count)
                }
                val hash = java.security.MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
                check(hash == iconHash) { "Mini App icon changed; refresh the list" }
                return data
            }
            val bytes = connection.inputStream?.use {
                if (maxJsonBytes != null) TaoResponseBytes.read(it, Math.toIntExact(maxJsonBytes)) else it.readBytes()
            } ?: ByteArray(0)
            if (path == SERVER_INFO_PATH) noteServerInfo(bytes)
            return bytes
        } finally {
            connection.disconnect()
        }
    }

    private fun JSONObject.toRemoteEnvelope(serverSequenceOverride: Long? = null) = RemoteEnvelope(
        messageId = getString("message_id"),
        senderAccountId = getString("sender_account_id"),
        senderDeviceId = getString("sender_device_id"),
        recipientAccountId = getString("recipient_account_id"),
        sentAt = getLong("sent_at"),
        nonce = getString("nonce"),
        ciphertext = getString("ciphertext"),
        envelopeSignature = getString("envelope_signature"),
        serverSequence = serverSequenceOverride
            ?: if (isNull("server_sequence")) null else getLong("server_sequence"),
        delegatedBy = if (isNull("delegated_by")) null else getString("delegated_by"),
        chatId = if (isNull("chat_id")) null else getString("chat_id"),
        version = if (isNull("version")) null else getString("version")
    )

    companion object {
        private const val SERVER_INFO_PATH = "/v1/server-info"
        private const val CONNECT_TIMEOUT_MS = 15_000
        private const val READ_TIMEOUT_MS = 30_000
        /** The broker gives its AI provider 120 s (docs/protocol.md); the answer may take that long. */
        private const val AI_READ_TIMEOUT_MS = 130_000
        /** The hosts a debug build may reach over plain HTTP: the development machine, from an emulator or itself. */
        private val DEBUG_CLEARTEXT_HOSTS = setOf("10.0.2.2", "127.0.0.1", "localhost")
        private const val UNSIGNED_RESPONSE_LIMIT = 4 * 1024 * 1024
        /** A profile picture is at most 4 MB (docs/client-ui.md §4.16.1). */
        private const val AVATAR_LIMIT = 4 * 1024 * 1024

        fun normalizeBaseUrl(value: String): String {
            val uri = URI.create(value.trim().trimEnd('/'))
            require(uri.scheme == "https" || (BuildConfig.DEBUG && uri.scheme == "http" && uri.host in DEBUG_CLEARTEXT_HOSTS)) {
                "TaoS server URLs must use HTTPS."
            }
            require(uri.host != null) { "Enter a valid TaoS server URL." }
            return uri.toString()
        }

        /** `POST /v1/accounts`: unsigned, the registration proves itself (docs/protocol.md "Accounts"). */
        suspend fun registerAccount(serverUrl: String, registrationJson: String) {
            try {
                unsignedRequest(serverUrl, "POST", "/v1/accounts", registrationJson)
            } catch (error: TaoServerException) {
                if (error.status != 409) throw error
            }
        }

        /**
         * `GET /v1/server-info` at `serverUrl`, unsigned: what a client asks a new address before it
         * follows a changed `public_url` there (docs/client.md "The server's address", step 1).
         */
        suspend fun publicServerInfo(serverUrl: String): JSONObject = JSONObject(unsignedRequest(serverUrl, "GET", "/v1/server-info", null))

        /** `GET /v1/invites/{code}`: public, answered `200` whether or not the code is good. */
        suspend fun lookUpInvite(serverUrl: String, code: String): TaoInviteLookup {
            if (!TaoInviteLink.isCode(code)) return TaoInviteLookup(valid = false, serverName = null)
            return TaoInviteLookup.from(JSONObject(unsignedRequest(serverUrl, "GET", "/v1/invites/${encodePathSegment(code)}", null)))
        }

        /** `GET /v1/contact-bundles/{code}`: unsigned, so a link opens before anything else is set up. */
        suspend fun contactBundle(serverUrl: String, code: String, keyChains: TaoKeyChains): RemoteBundle {
            val json = JSONObject(unsignedRequest(serverUrl, "GET", "/v1/contact-bundles/${encodePathSegment(code)}", null))
            val contacts = json.optJSONArray("contacts") ?: JSONArray()
            return RemoteBundle(
                title = json.optString("title").takeIf { json.has("title") && !json.isNull("title") && it.isNotBlank() },
                contacts = (0 until contacts.length()).map { remoteContact(contacts.getJSONObject(it), keyChains = keyChains) }
            )
        }

        /**
         * The joining device's unsigned routes at `serverUrl` (docs/protocol.md "Account transfer v2"): `POST
         * /v1/transfers/{t}/join` and `GET /v1/transfers/{t}/payload?token=`.
         */
        fun transferJoinApi(
            serverUrl: String,
            openConnection: (URI) -> HttpURLConnection = { it.toURL().openConnection() as HttpURLConnection },
        ): TaoTransferJoinApi = object : TaoTransferJoinApi {
            override suspend fun join(transferId: String, bodyJson: String) {
                unsignedRequest(serverUrl, "POST", "/v1/transfers/${encodePathSegment(transferId)}/join", bodyJson, openConnection)
            }
            override suspend fun fetch(transferId: String, token: String): JSONObject = JSONObject(unsignedRequest(serverUrl, "GET",
                "/v1/transfers/${encodePathSegment(transferId)}/payload?token=${encodePathSegment(token)}", null, openConnection))
        }

        private suspend fun unsignedRequest(serverUrl: String, method: String, path: String, body: String?,
                                            openConnection: (URI) -> HttpURLConnection = { it.toURL().openConnection() as HttpURLConnection }): String = withContext(Dispatchers.IO) {
            val connection = openConnection(URI.create(normalizeBaseUrl(serverUrl) + path))
            try {
                connection.requestMethod = method
                connection.instanceFollowRedirects = false
                connection.useCaches = false
                connection.connectTimeout = CONNECT_TIMEOUT_MS
                connection.readTimeout = READ_TIMEOUT_MS
                connection.setRequestProperty("Accept", "application/json")
                if (body != null) {
                    connection.doOutput = true
                    connection.setRequestProperty("Content-Type", "application/json")
                    connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                }
                val status = connection.responseCode
                if (status !in 200..299) {
                    val details = connection.errorStream?.use { TaoResponseBytes.read(it, TaoResponseBytes.SMALL_RESPONSE_LIMIT) }
                        ?.toString(Charsets.UTF_8).orEmpty()
                    val code = try { JSONObject(details).optString("error").takeIf(String::isNotBlank) } catch (_: Exception) { null }
                    throw TaoServerException(status, "Tao server returned HTTP $status: $details", code)
                }
                // A bundle carries its people's pictures inline.
                connection.inputStream.use { TaoResponseBytes.read(it, UNSIGNED_RESPONSE_LIMIT) }.toString(Charsets.UTF_8)
            } finally {
                connection.disconnect()
            }
        }

        /**
         * A contact as the server describes one. Its name is the one this account gave it, else its
         * own, else "Contact" and the start of its id — as the Apple clients show it. A roster override
         * that is only a stand-in gives way to the contact's own name ([taoRosterName]).
         */
        internal fun remoteContact(json: JSONObject, rosterName: Boolean = false, keyChains: TaoKeyChains? = null): RemoteContact {
            val accountId = json.getString("account_id")
            // docs/client.md "Key rotation": a chain that holds is kept for the envelope check and the pin.
            keyChains?.register(accountId, json.optJSONArray("key_chain")?.toString())
            fun name(key: String) = if (json.has(key) && !json.isNull(key)) json.optString(key).trim().takeIf(String::isNotEmpty) else null
            val displayName = (if (rosterName) taoRosterName(accountId, name("display_name"), name("roster_display_name"), name("profile_display_name"))
                else name("display_name")) ?: "Contact ${accountId.take(8)}"
            return RemoteContact(
                accountId = accountId,
                displayName = displayName,
                encryptionPublicKey = json.getString("encryption_public_key"),
                signingPublicKey = json.getString("signing_public_key"),
                kind = json.optString("kind").takeIf(String::isNotEmpty) ?: "person",
                avatar = json.optJSONObject("avatar")?.let { runCatching { TaoAttachment.fromJson(it) }.getOrNull() },
                avatarVideo = TaoAvatarVideo.fromJson(json.optJSONObject("avatar_video")),
                keyBundle = TaoKeyBundle.fromJson(json.optJSONObject("key_bundle")),
                trust = TaoTrust.of(json.optString("trust")),
                frozen = json.optBoolean("frozen", false),
                notificationSound = TaoNotificationSounds.parse(if (json.isNull("notification_sound")) null else json.optString("notification_sound")),
                technical = json.optBoolean("technical", false),
                acceptsCalls = json.opt("accepts_calls") as? Boolean
            )
        }

        fun encodePathSegment(value: String): String =
            java.net.URLEncoder.encode(value, Charsets.UTF_8.name()).replace("+", "%20")

        fun jsonObject(vararg values: Pair<String, String>) = JSONObject().apply {
            values.forEach { (key, value) -> put(key, value) }
        }
    }
}
