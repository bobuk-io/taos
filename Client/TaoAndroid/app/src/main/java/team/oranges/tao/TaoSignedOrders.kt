package team.oranges.tao

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.TaoIdentity

/*
 * docs/client.md "Signed orders" (docs/protocol.md "Signed orders (schema 43)"): the broker's word alone
 * erases nothing here. A wipe is followed only with a wipe order, and a deleted account left only with a
 * deletion statement, signed by this account or by the server admin this device pinned; tao-core makes
 * the check (`wipe_order_problem_data`, `deletion_statement_problem_data`). Anything else stops the
 * account here and asks the person, on the keys-left-out screen (§4.22.13).
 */

/** What the keys-left-out screen says (docs/client-ui.md §4.22.8, §4.22.13). */
internal enum class TaoNoticeKind { LEFT_OUT, UNCONFIRMED_WIPE, UNCONFIRMED_DELETION }

/** A `403 device_wiped`, the wipe frame or the wipe push: who the broker names, and the signed order with its signer when there is one. */
internal data class TaoWipeSignal(val by: String, val order: JSONObject? = null, val signer: JSONObject? = null)

/** A `410` for this account: the deletion statement with its signer when there is one. */
internal data class TaoDeletionSignal(val statement: JSONObject? = null, val signer: JSONObject? = null)

/** The `410` of a request this account signed, with what it carries; null for any other answer. */
internal fun taoDeletionSignal(error: Throwable?): TaoDeletionSignal? =
    (error as? TaoServerException)?.takeIf { it.status == 410 }?.let { TaoDeletionSignal(it.statement, it.signer) }

/** What a checked signal means: follow it (`by` from the order itself), or ask the person (`by` as the broker said it). */
internal sealed interface TaoOrderVerdict {
    data class Follow(val by: String) : TaoOrderVerdict
    data class Unconfirmed(val by: String) : TaoOrderVerdict
}

/** One check: why `orderJson` with `signerJson` does not hold for `holderJson`, or null when it does. */
internal fun interface TaoOrderCheck {
    fun problem(orderJson: String, signerJson: String, holderJson: String): String?
}

internal object TaoSignedOrders {
    const val CAPABILITY = "signed-orders"
    /** A `key_rotated` without proof is said at most this often (docs/client.md "Signed orders"). */
    const val UNPROVEN_NOTE_MS = 60_000L
    /** While an order waits unconfirmed, the broker is asked again this often (and at launch). */
    const val RECHECK_MS = 24L * 60 * 60 * 1000

    val coreWipeCheck = TaoOrderCheck { order, signer, holder -> team.oranges.tao.core.wipeOrderProblemData(order, signer, holder) }
    val coreDeletionCheck = TaoOrderCheck { statement, signer, holder -> team.oranges.tao.core.deletionStatementProblemData(statement, signer, holder) }

    /**
     * This device's own chain up to its generation, as the checks take it: the records of `chainJson` (the
     * account's chain as this process knows it) up to `generation` when the one at that generation is the key
     * this device holds; `[]` otherwise — the checks then ask only that a newer chain goes on from that key.
     */
    fun ownHeldChain(chainJson: String?, generation: Int, signingKey: String): String {
        if (generation <= 0) return "[]"
        val chain = try { JSONArray(chainJson ?: return "[]") } catch (_: Exception) { return "[]" }
        val held = JSONArray()
        for (index in 0 until chain.length()) {
            val record = chain.optJSONObject(index) ?: return "[]"
            if (record.optInt("generation") > generation) break
            held.put(record)
        }
        val last = held.optJSONObject(held.length() - 1) ?: return "[]"
        return if (last.optInt("generation") == generation && last.optString("signing_public_key") == signingKey) held.toString() else "[]"
    }

    /** The holder of docs/protocol.md "Signed orders", "What the device checks". */
    fun holderJson(accountId: String, deviceId: String, signingKey: String, generation: Int, ownChainJson: String?,
                   pinnedAdmin: String?, adminChainJson: String?): String =
        JSONObject().put("account_id", accountId).put("device_id", deviceId).put("signing_public_key", signingKey)
            .put("key_generation", generation).put("held_chain", JSONArray(ownHeldChain(ownChainJson, generation, signingKey)))
            .put("pinned_admin", pinnedAdmin ?: JSONObject.NULL)
            .put("admin_held_chain", adminChainJson?.let { runCatching { JSONArray(it) }.getOrNull() } ?: JSONArray())
            .toString()

    /** A signed order that passes the check is followed with its own `ordered_by`; anything else waits for the person. */
    fun wipeVerdict(signal: TaoWipeSignal, holderJson: String, check: TaoOrderCheck = coreWipeCheck): TaoOrderVerdict {
        val order = signal.order ?: return TaoOrderVerdict.Unconfirmed(signal.by)
        val problem = try { check.problem(order.toString(), (signal.signer ?: JSONObject()).toString(), holderJson) }
            catch (_: Exception) { "the order could not be checked" } catch (_: LinkageError) { "the order could not be checked" }
        return if (problem == null) TaoOrderVerdict.Follow(order.optString("ordered_by").takeIf { it == TaoWipeMarker.BY_ACCOUNT } ?: TaoWipeMarker.BY_ADMIN)
            else TaoOrderVerdict.Unconfirmed(signal.by)
    }

    /** Whether the deletion is signed as docs/protocol.md "Signed orders" asks, so the account leaves this device. */
    fun deletionFollows(signal: TaoDeletionSignal, holderJson: String, check: TaoOrderCheck = coreDeletionCheck): Boolean {
        val statement = signal.statement ?: return false
        return try { check.problem(statement.toString(), (signal.signer ?: JSONObject()).toString(), holderJson) == null }
            catch (_: Exception) { false } catch (_: LinkageError) { false }
    }

    /** `chain_extends`: `offered` is `held` with records added at the end. */
    fun chainExtends(heldJson: String, offeredJson: String): Boolean =
        try { team.oranges.tao.core.chainExtendsData(heldJson, offeredJson) } catch (_: LinkageError) { false }

    /** Whether `key_rotated`'s chain proves a rotation past the keys this device holds (docs/client.md "Signed orders"). */
    fun keyRotatedProven(accountId: String, signingKey: String, generation: Int, heldChainJson: String, keyChain: JSONArray?): Boolean {
        if (keyChain == null || keyChain.length() == 0) return false
        return try { team.oranges.tao.core.keyRotatedProvenData(accountId, signingKey, generation.toUInt(), heldChainJson, keyChain.toString()) }
            catch (_: Exception) { false } catch (_: LinkageError) { false }
    }

    fun orderBody(orderJson: String): String = JSONObject().put("order", JSONObject(orderJson)).toString()
    fun statementBody(statementJson: String): String = JSONObject().put("statement", JSONObject(statementJson)).toString()

    /** `{"order": …}`: the wipe of `deviceId` of `accountId`, signed by `identity` now (or at `orderedAt`). */
    fun wipeOrderBody(identity: TaoIdentity, accountId: String, deviceId: String, orderedBy: String, orderedAt: Long): String =
        orderBody(identity.wipeOrderJson(accountId, deviceId, orderedBy, orderedAt))

    /** `{"statement": …}`: the deletion of `accountId`, signed by `identity`. */
    fun statementBodyFor(identity: TaoIdentity, accountId: String, deletedBy: String, issuedAt: Long): String =
        statementBody(identity.deletionStatementJson(accountId, deletedBy, issuedAt))
}

/**
 * What this device keeps for signed orders, in `SharedPreferences("tao_order")`: the unconfirmed order of
 * an account (its kind, `by`, since when) and the server admin it pinned — kept here too, so the wipe push
 * is checked in a process that opened no account yet.
 */
internal class TaoOrderStore(space: TaoAccountScope) {
    private val preferences = space.preferences(PREFERENCES)

    fun unconfirmed(accountId: String): TaoKeysLeftOutNotice? =
        preferences.getString(UNCONFIRMED + accountId, null)?.let(TaoKeysLeftOutNotice::decode)

    fun saveUnconfirmed(accountId: String, notice: TaoKeysLeftOutNotice) {
        preferences.edit().putString(UNCONFIRMED + accountId, notice.encode()).commit()
    }

    fun clearUnconfirmed(accountId: String) {
        preferences.edit().remove(UNCONFIRMED + accountId).commit()
    }

    fun pinnedAdmin(accountId: String): String? = preferences.getString(PINNED_ADMIN + accountId, null)

    fun savePinnedAdmin(accountId: String, admin: String?) {
        if (admin == null || pinnedAdmin(accountId) == admin) return
        preferences.edit().putString(PINNED_ADMIN + accountId, admin).apply()
    }

    companion object {
        const val PREFERENCES = "tao_order"
        private const val UNCONFIRMED = "unconfirmed."
        private const val PINNED_ADMIN = "pinned_admin."
    }
}

/** One admin wipe waiting for the admin's signature (`GET /v1/server-admin/wipe-orders`). */
internal data class TaoUnsignedWipe(val accountId: String, val displayName: String?, val deviceId: String, val label: String?, val orderedAt: Long) {
    /** Asked about once a launch: the same order keeps its key. */
    val key: String get() = "wipe:$accountId/$deviceId/$orderedAt"
}

/** One admin deletion waiting for the admin's signature. */
internal data class TaoUnsignedDeletion(val accountId: String, val displayName: String?, val deletedAt: Long) {
    val key: String get() = "delete:$accountId/$deletedAt"
}

/** What `GET /v1/server-admin/wipe-orders` answers (docs/protocol.md "Signed orders", ordering by the admin). */
internal data class TaoUnsignedOrders(val wipes: List<TaoUnsignedWipe>, val deletions: List<TaoUnsignedDeletion>) {
    companion object {
        fun fromJson(json: JSONObject): TaoUnsignedOrders {
            fun objects(name: String) = json.optJSONArray(name).let { array -> (0 until (array?.length() ?: 0)).mapNotNull { array?.optJSONObject(it) } }
            fun JSONObject.text(name: String) = if (isNull(name)) null else optString(name).takeIf(String::isNotBlank)
            val wipes = objects("unsigned").mapNotNull { item ->
                val account = item.text("account_id") ?: return@mapNotNull null
                val device = item.text("device_id") ?: return@mapNotNull null
                val at = item.optLong("ordered_at").takeIf { it > 0 } ?: return@mapNotNull null
                TaoUnsignedWipe(account, item.text("display_name"), device, item.text("label"), at)
            }
            val deletions = objects("unsigned_deletions").mapNotNull { item ->
                val account = item.text("account_id") ?: return@mapNotNull null
                val at = item.optLong("deleted_at").takeIf { it > 0 } ?: return@mapNotNull null
                TaoUnsignedDeletion(account, item.text("display_name"), at)
            }
            return TaoUnsignedOrders(wipes, deletions)
        }
    }
}

/** The admin's question (docs/client-ui.md §4.22.14): one unsigned order or deletion at a time. */
internal sealed interface TaoOrderQuestion {
    data class Wipe(val order: TaoUnsignedWipe) : TaoOrderQuestion
    data class Deletion(val deletion: TaoUnsignedDeletion) : TaoOrderQuestion
}
