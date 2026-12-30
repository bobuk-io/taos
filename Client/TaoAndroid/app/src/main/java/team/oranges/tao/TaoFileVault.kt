package team.oranges.tao

import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

/**
 * A broker's answer outside 2xx: its status, its `error` code, for `403 device_wiped` who ordered the wipe
 * (`by`), for `403 account_frozen` the account it names (`accountId`, docs/protocol.md "Frozen accounts"), and for
 * `400 clock_skew` the broker's time (`serverTime`).
 */
internal class TaoServerException(val status: Int, message: String, val code: String? = null, val by: String? = null,
                                  val accountId: String? = null,
                                  /** `400 clock_skew`: the broker's clock, Unix seconds (docs/protocol.md "The device's clock"). */
                                  val serverTime: Long? = null,
                                  /**
                                   * docs/protocol.md "Signed orders": the wipe order of `403 device_wiped`, the statement of `410`, and the
                                   * `signer` beside either; the account's `key_chain` of `401 key_rotated`. Null when the broker sent none.
                                   */
                                  val order: org.json.JSONObject? = null,
                                  val signer: org.json.JSONObject? = null,
                                  val statement: org.json.JSONObject? = null,
                                  val keyChain: org.json.JSONArray? = null,
                                  /** `401 key_rotated`: the account's current generation (docs/protocol.md "Key rotation"). */
                                  val keyGeneration: Long? = null) : IllegalStateException(message)
internal data class TaoFileVaultConfig(val accountId: String, val label: String) {
    companion object {
        fun advertised(info: JSONObject): TaoFileVaultConfig? {
            val capabilities = info.optJSONArray("capabilities") ?: return null
            if ((0 until capabilities.length()).none { capabilities.optString(it) == "file-vault" }) return null
            val vault = info.optJSONObject("file_vault") ?: return null
            val id = vault.optString("account_id").takeIf { it.isNotBlank() } ?: return null
            return TaoFileVaultConfig(id, vault.optString("label", "server"))
        }
    }
}

/**
 * A ledger's file holds one sealed value (docs/client.md "Local store encryption"), sealed for
 * `file-vault/<its name>`: grants carry file keys. One the store key no longer opens is dropped —
 * the queue starts over empty — and one left as plain JSON by an older version is sealed, read
 * back, and only then deleted.
 */
private fun readVaultJson(file: File, sealer: TaoLocalSealer): JSONObject {
    val purpose = taoVaultPurpose(file)
    if (file.exists() || File(file.path + ".bak").exists()) {
        return try {
            JSONObject(sealer.open(purpose, AtomicFile(file).readFully()).toString(Charsets.UTF_8))
        } catch (_: TaoLocalStoreUnreadable) {
            AtomicFile(file).delete()
            JSONObject()
        }
    }
    val legacy = taoVaultLegacyFile(file)
    if (!legacy.exists() && !File(legacy.path + ".bak").exists()) return JSONObject()
    val state = AtomicFile(legacy).openRead().use { JSONObject(it.readBytes().toString(Charsets.UTF_8)) }
    writeVaultJson(file, state, sealer)
    check(sealer.open(purpose, AtomicFile(file).readFully()).toString(Charsets.UTF_8) == state.toString()) { "The sealed ledger did not read back." }
    AtomicFile(legacy).delete()
    return state
}
private fun writeVaultJson(file: File, state: JSONObject, sealer: TaoLocalSealer) {
    file.parentFile!!.mkdirs()
    val atomic = AtomicFile(file)
    val output = atomic.startWrite()
    try { output.write(sealer.seal(taoVaultPurpose(file), state.toString().toByteArray(Charsets.UTF_8))); atomic.finishWrite(output) }
    catch (error: Exception) { atomic.failWrite(output); throw error }
}
private fun taoVaultPurpose(file: File) = "file-vault/" + file.name.removeSuffix("." + TaoLocalSealer.FILE_EXTENSION)
/**
 * A ledger moved to another name — the broker's address changed (docs/client.md "The server's
 * address", step 3): its seal names the file, so it is opened under the old name and sealed anew
 * under the new one, then the old one goes.
 */
internal fun taoMoveVaultLedger(from: File, to: File, sealer: TaoLocalSealer) {
    if (from == to || (!from.exists() && !File(from.path + ".bak").exists() && !taoVaultLegacyFile(from).exists())) return
    writeVaultJson(to, readVaultJson(from, sealer), sealer)
    AtomicFile(from).delete()
    AtomicFile(taoVaultLegacyFile(from)).delete()
}
/** Where a ledger was kept in plain JSON before version 16. */
internal fun taoVaultLegacyFile(file: File) = File(file.parentFile, file.name.removeSuffix("." + TaoLocalSealer.FILE_EXTENSION) + ".json")
private fun JSONObject.values(): List<JSONObject> = keys().asSequence().toList().map { getJSONObject(it) }
private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }

/** Metadata/file keys only. The network gate serializes this per-vault queue. */
internal class TaoFileVaultJournal(private val file: File, private val sealer: TaoLocalSealer) {
    private val state = readVaultJson(file, sealer)
    private val pending = state.optJSONObject("pending") ?: JSONObject().also { state.put("pending", it) }
    private val completed = state.optJSONObject("completed") ?: JSONObject().also { state.put("completed", it) }
    private val skipped = state.optJSONObject("skipped") ?: JSONObject().also { state.put("skipped", it) }
    val completedCount get() = completed.length()
    val pendingIds get() = pending.keys().asSequence().toList().sorted()
    fun enqueue(messages: List<TaoMessage>, ownAccountId: String) = enqueuePayloads(candidates(messages, ownAccountId))
    fun enqueuePayloads(payloads: List<JSONObject>) {
        var changed = false
        for (grant in payloads) {
            val attachment = TaoAttachment.fromJson(grant.getJSONObject("attachment"))
            val id = attachment.blob?.fileId ?: continue
            if (pending.has(id) || completed.has(id) || skipped.has(id)) continue
            pending.put(id, JSONObject().put("payload", grant)); changed = true
        }
        if (changed) save()
    }
    fun payload(id: String): String = pending.getJSONObject(id).getJSONObject("payload").toString()
    fun envelope(id: String): JSONObject? = pending.getJSONObject(id).optJSONObject("envelope")
    fun rememberEnvelope(id: String, envelope: JSONObject) { pending.getJSONObject(id).put("envelope", envelope); save() }
    fun finish(id: String, shared: Boolean) { pending.remove(id); (if (shared) completed else skipped).put(id, true); save() }
    private fun save() = writeVaultJson(file, state, sealer)
    companion object {
        /** Full history is passed ONLY by an explicit local ON action. */
        fun candidates(messages: List<TaoMessage>, ownAccountId: String): List<JSONObject> = buildList {
            for (message in messages.sortedBy { taoTimestampMillis(it.sentAt) }) {
                if (!message.outgoing || message.contactId != ownAccountId || message.status == "pending") continue
                for (attachment in message.attachments) {
                    val blob = attachment.blob ?: continue
                    blob.validate()
                    add(JSONObject().put("version", "v1").put("kind", "tao-silence-file-grant").put("quiet", true)
                        .put("attachment", attachment.toJson().put("data", "")).put("source", "saved")
                        .put("source_message_id", message.messageId).put("saved_at", taoTimestampMillis(message.sentAt)))
                }
            }
        }
    }
}

/** This device's file-vault intent ledger for `accountId` on `serverUrl`, under `root`. */
internal fun taoVaultDeviceFile(root: File, serverUrl: String, accountId: String, deviceId: String): File =
    File(root, "device-" + TaoStoreScope.key(serverUrl, "$accountId|$deviceId") + "." + TaoLocalSealer.FILE_EXTENSION)

/** The queue of files this device shares with the vault account `vaultId`, for `accountId` on `serverUrl`. */
internal fun taoVaultJournalFile(root: File, serverUrl: String, accountId: String, deviceId: String, vaultId: String): File =
    File(root, TaoStoreScope.key(serverUrl, "$accountId|$deviceId|$vaultId") + "." + TaoLocalSealer.FILE_EXTENSION)

/** Cross-refresh intent ledger; mutations are short IO-only transactions, never HTTP under the lock. */
internal class TaoFileVaultDeviceState(private val file: File, private val sealer: TaoLocalSealer) {
    companion object { private val lock = Any() }
    fun snapshot(): JSONObject = synchronized(lock) { readVaultJson(file, sealer) }
    private fun mutate(block: (JSONObject) -> Boolean) = synchronized(lock) {
        val state = readVaultJson(file, sealer)
        if (block(state)) writeVaultJson(file, state, sealer)
    }
    fun noteLocal(payloads: List<JSONObject>) = mutate { state ->
        if (payloads.isEmpty()) false else {
            val pending = state.optJSONObject("local") ?: JSONObject().also { state.put("local", it) }
            payloads.forEach { pending.put(it.getJSONObject("attachment").getJSONObject("blob").getString("file_id"), it) }
            true
        }
    }
    fun desire(enabled: Boolean, vaultId: String, backfill: List<JSONObject>) = mutate { state ->
        state.put("desired", JSONObject().put("enabled", enabled).put("revision", UUID.randomUUID().toString())
            .put("vault", vaultId).put("backfill", JSONArray(if (enabled) backfill else emptyList<JSONObject>())))
        if (!enabled) { state.remove("local"); state.remove("ready"); state.remove("backfill_vault") }
        true
    }
    fun confirm(revision: String, vaultId: String) = mutate { state ->
        val desired = state.optJSONObject("desired")
        if (desired?.optString("revision") != revision) false else {
            if (desired.getBoolean("enabled") && desired.getString("vault") == vaultId) {
                state.put("ready", desired.getJSONArray("backfill")); state.put("backfill_vault", vaultId)
            }
            state.remove("desired"); true
        }
    }
    fun stage(journal: TaoFileVaultJournal?, enabled: Boolean, vaultId: String?) = mutate { state ->
        val local = state.optJSONObject("local")?.values().orEmpty()
        val backfill = state.optJSONArray("ready")?.objects().orEmpty()
        if (enabled && journal != null) journal.enqueuePayloads(local + if (state.optString("backfill_vault") == vaultId) backfill else emptyList())
        if (local.isNotEmpty() || backfill.isNotEmpty()) {
            // Persist queue first; replay of a consumed file ID remains idempotent.
            state.remove("local"); state.remove("ready"); state.remove("backfill_vault"); true
        } else false
    }
}
