package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.TaoIdentity
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong

/**
 * One account's server for whole passes of the inbox: a roster, messages waiting, muted chats and the
 * read state, on a clock of its own. What the account sent and set is in [TaoFakeBroker.requests].
 */
internal class TaoFakeAccountServer(private val account: TaoIdentity, private val peers: List<Pair<String, TaoIdentity>>) : AutoCloseable {
    val broker = TaoFakeBroker()
    val url get() = broker.url
    private val me = account.publicIdentity()
    /** How far this server's clock is ahead of the phone's. */
    @Volatile var clockAheadSeconds = 0L
    @Volatile var capabilities = listOf("read-state", TAO_CHAT_MUTE, TAO_PUSH_TAGS)
    @Volatile var mutes = TaoMutes(true, 0)
    /** An answer for a request before anything else is asked. */
    @Volatile var instead: (TaoFakeBroker.Request) -> TaoFakeBroker.Answer? = { null }
    private val waiting = CopyOnWriteArrayList<JSONObject>()
    private val sequence = AtomicLong(100)
    val now get() = System.currentTimeMillis() + clockAheadSeconds * 1000

    init { broker.answer = ::answer }

    fun requests(method: String, path: String) = broker.requests.filter { it.method == method && it.path.startsWith(path) }
    /** What this server took from the account for its peers, opened by them; one envelope tried again is the same one. */
    fun payloads(): List<JSONObject> = taken.values.mapNotNull { envelope ->
        val peer = peers.map { it.second }.firstOrNull { it.publicIdentity().accountId == envelope.getString("recipient_account_id") } ?: return@mapNotNull null
        fun text(key: String) = if (envelope.isNull(key)) null else envelope.getString(key)
        JSONObject(peer.decryptEnvelope(with(TaoEnvelopeVerification) {
            RemoteEnvelope(envelope.getString("message_id"), envelope.getString("sender_account_id"), envelope.getString("sender_device_id"),
                envelope.getString("recipient_account_id"), envelope.getLong("sent_at"), envelope.getString("nonce"), envelope.getString("ciphertext"),
                envelope.getString("envelope_signature"), null, null, chatId = text("chat_id"), version = text("version")).toCore()
        }))
    }
    /** The texts among them: receipts and reactions are not messages. */
    fun sent() = payloads().filter { it.optString("kind") == TaoWire.MESSAGE }
    private val taken = java.util.concurrent.ConcurrentHashMap<String, JSONObject>()

    fun mute(chatId: String, mute: TaoMute?) { mutes = mutes.with(chatId, mute).copy(revision = mutes.revision + 1) }

    /** A message `peer` wrote, waiting in the inbox; returns its id. */
    fun arrives(peer: TaoIdentity, text: String): String {
        val id = UUID.randomUUID().toString()
        val sealed = peer.createMessageEnvelopeAt("peer-device", me.accountId, me.encryptionPublicKey, TaoWire.messagePayload(text, id).toString(), null, null, now)
        waiting += JSONObject().put("version", sealed.version).put("message_id", sealed.messageId).put("sender_account_id", sealed.senderAccountId)
            .put("sender_device_id", sealed.senderDeviceId).put("recipient_account_id", sealed.recipientAccountId).put("sent_at", sealed.sentAt)
            .put("nonce", sealed.nonce).put("ciphertext", sealed.ciphertext).put("envelope_signature", sealed.envelopeSignature)
            .put("server_sequence", sequence.incrementAndGet())
        return id
    }

    private fun ok(json: JSONObject = JSONObject()) = TaoFakeBroker.Answer(200, json.toString())

    fun answer(request: TaoFakeBroker.Request): TaoFakeBroker.Answer = instead(request) ?: when {
        request.path == "/v1/server-info" -> ok(JSONObject().put("capabilities", JSONArray(capabilities)).put("server_time", now / 1000))
        request.path == "/v1/we" || request.path.startsWith("/v1/groups") -> TaoFakeBroker.Answer(404, "{}")
        request.path.startsWith("/v1/history") -> ok(JSONObject("""{"items":[],"messages":[]}"""))
        request.path == "/v1/roster" -> ok(JSONObject().put("contacts", JSONArray(peers.map { (name, peer) ->
            val public = peer.publicIdentity()
            JSONObject().put("account_id", public.accountId).put("display_name", name).put("kind", "person")
                .put("encryption_public_key", public.encryptionPublicKey).put("signing_public_key", public.signingPublicKey)
        })))
        request.path.endsWith("/ack") -> {
            val taken = JSONObject(String(request.body)).getJSONArray("message_ids").let { ids -> (0 until ids.length()).map(ids::getString) }
            waiting.removeAll { it.getString("message_id") in taken }
            ok()
        }
        request.path.startsWith("/v1/inbox/") -> ok(JSONObject().put("messages", JSONArray(waiting.map { JSONObject().put("envelope", it) }))
            .apply { if (mutes.revision > 0) put("mutes_revision", mutes.revision) })
        request.path == "/v1/mutes" -> ok(mutes.toJson())
        request.path.endsWith("/mute") -> {
            val chat = request.path.split('/')[3]
            val body = request.body.takeIf { it.isNotEmpty() }?.let { JSONObject(String(it)) }
            mute(chat, if (request.method == "DELETE") null else TaoMute(body!!.optLong("until_ms").takeIf { it > 0 }))
            ok(JSONObject().put("revision", mutes.revision).put("mute", mutes.byChat[chat]?.toJson(chat) ?: JSONObject.NULL))
        }
        request.path == "/v1/read-state" -> ok(JSONObject("""{"revision":0,"chats":[]}"""))
        request.path == "/v1/messages" -> ok(JSONObject(String(request.body)).let { taken[it.getString("message_id")] = it; JSONObject() }.put("server_sequence", sequence.incrementAndGet()))
        else -> ok()
    }

    override fun close() = broker.close()
}

/**
 * The app itself runs in this process, and its jobs — the inbox worker's first turn, right after the install — would open
 * a test's account beside the test. They go, and the app has started with no account of its own.
 */
internal fun taoQuietApplication(context: android.content.Context) = kotlinx.coroutines.runBlocking {
    (context.applicationContext as TaoApplication).accounts.leaveShareTargets()
    androidx.work.WorkManager.getInstance(context).cancelAllWork().result.get()
    (context as TaoApplication).accounts.run { load(); shown.initialize() }
}
