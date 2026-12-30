package team.oranges.tao

import android.content.Context
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.json.JSONObject
import team.oranges.tao.core.TaoTransferJoin
import team.oranges.tao.core.TaoTransferOffer

/**
 * docs/protocol.md "Account transfer v2": a transfer through the broker's rendezvous. The code is an
 * invitation with no keys (`taos://link-device`); the new device joins with a one-time key, both show the
 * same six-digit code, and the account's payload goes through the broker sealed to the new device's key.
 * The crypto is tao-core's ([TaoTransferOffer], [TaoTransferJoin]); the rounds through the broker are here.
 */
internal const val TAO_TRANSFER_V2 = "transfer-v2"

/** How often each side asks the broker while a rendezvous is open (docs/protocol.md: about every 2 s). */
internal const val TAO_TRANSFER_POLL_MS = 2_000L

/**
 * Which transfer this device offers on a broker with `capabilities`: v2 only
 * where the broker lists `transfer-v2`, the v1 QR only where it does not. Null — nothing is known.
 */
internal fun taoOffersTransferV2(capabilities: Set<String>?): Boolean? = capabilities?.let { TAO_TRANSFER_V2 in it }

/** "123456" as the devices show it: "123 456". */
internal fun taoTransferCodeShown(code: String): String = if (code.length == 6) "${code.take(3)} ${code.drop(3)}" else code

/** Why a v2 transfer stopped, as each side says it (docs/protocol.md "Account transfer v2"). */
internal enum class TaoTransferV2Failure {
    NOT_LINK, TAKEN, EXPIRED, CANCELLED, NOT_OPENED, BAD_PROOF;

    fun message(context: Context): String = context.getString(when (this) {
        NOT_LINK -> R.string.transfer_v2_not_a_link
        TAKEN -> R.string.transfer_v2_taken
        EXPIRED -> R.string.transfer_v2_expired
        CANCELLED -> R.string.transfer_v2_cancelled
        NOT_OPENED -> R.string.transfer_v2_unreadable
        BAD_PROOF -> R.string.transfer_v2_wrong_answer
    })

    companion object {
        /** The broker's refusal of a rendezvous route, or null when it is not one of the rendezvous's own. */
        fun of(error: Throwable): TaoTransferV2Failure? = (error as? TaoServerException)?.let {
            when (it.code) {
                "transfer_taken" -> TAKEN
                "transfer_expired", "transfer_not_found" -> EXPIRED
                "transfer_cancelled" -> CANCELLED
                "transfer_delivered", "transfer_token_invalid" -> NOT_OPENED
                else -> null
            }
        }
    }
}

internal class TaoTransferV2Exception(val failure: TaoTransferV2Failure) : Exception(failure.name)

/** `GET /v1/transfers/{t}` as the device that offered it reads it. */
internal data class TaoTransferStatus(
    val state: String,
    val label: String? = null,
    val publicKey: String? = null,
    val proof: String? = null,
) {
    companion object {
        fun fromJson(json: JSONObject): TaoTransferStatus {
            val joiner = json.optJSONObject("joiner")
            fun JSONObject.text(name: String) = if (has(name) && !isNull(name)) optString(name).takeIf(String::isNotEmpty) else null
            return TaoTransferStatus(json.optString("state"), joiner?.text("label"), joiner?.text("public_key"), joiner?.text("proof"))
        }
    }
}

/** The signed routes of the device that offers (A). */
internal interface TaoTransferOfferApi {
    suspend fun status(transferId: String): TaoTransferStatus
    suspend fun putPayload(transferId: String, sealed: String)
    suspend fun cancel(transferId: String)
}

/** The unsigned routes of the device that joins (N). */
internal interface TaoTransferJoinApi {
    suspend fun join(transferId: String, bodyJson: String)
    /** The payload fetch's answer: `{"state": "joined"}` while A has not sealed, then `{"state": "sealed", "sealed": …}`. */
    suspend fun fetch(transferId: String, token: String): JSONObject
}

/**
 * A's side of one rendezvous: shows [link], waits for the join, asks with the code ([Phase.Asking]), seals
 * the payload [payload] makes on Add, and waits until the new device has it. [run] polls until it ends.
 */
internal class TaoTransferOfferV2(
    val transferId: String,
    val link: String,
    /** The broker's end of the rendezvous, Unix ms. */
    val expiresAt: Long,
    private val offer: TaoTransferOffer,
    private val api: TaoTransferOfferApi,
    /** The `taos://transfer-account` link of the payload, made on Add (its `created_at` then). */
    private val payload: suspend () -> String,
    private val pollMillis: Long = TAO_TRANSFER_POLL_MS,
    /** By the account's server's clock: [expiresAt] is the server's. */
    private val now: () -> Long,
) {
    sealed interface Phase {
        data object Waiting : Phase
        data class Asking(val label: String, val code: String, val joinPublicKey: String) : Phase
        data class Sending(val label: String) : Phase
        data class Delivered(val label: String) : Phase
        /** It stopped: [failure] says why, or null when this side closed it. */
        data class Ended(val failure: TaoTransferV2Failure?) : Phase
    }

    private val mutablePhase = MutableStateFlow<Phase>(Phase.Waiting)
    val phase: StateFlow<Phase> = mutablePhase

    val finished: Boolean get() = mutablePhase.value.let { it is Phase.Delivered || it is Phase.Ended }

    private suspend fun end(failure: TaoTransferV2Failure?, cancel: Boolean) {
        if (finished) return
        mutablePhase.value = Phase.Ended(failure)
        if (cancel) quietly { api.cancel(transferId) }
    }

    private suspend fun quietly(block: suspend () -> Unit) {
        try { block() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { }
    }

    /** Polls the rendezvous until it is delivered, cancelled, refused or past its ten minutes. */
    suspend fun run() {
        while (!finished) {
            if (now() >= expiresAt) return end(TaoTransferV2Failure.EXPIRED, cancel = true)
            val status = try {
                api.status(transferId)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // The rendezvous is gone or closed; anything else (the network) is asked again.
                TaoTransferV2Failure.of(error)?.let { return end(it, cancel = false) }
                null
            }
            if (status != null) when (status.state) {
                "joined" -> joined(status)?.let { return end(it, cancel = true) }
                "delivered" -> {
                    val label = status.label ?: (mutablePhase.value as? Phase.Sending)?.label.orEmpty()
                    if (!finished) mutablePhase.value = Phase.Delivered(label)
                    return
                }
                "cancelled" -> return end(TaoTransferV2Failure.CANCELLED, cancel = false)
            }
            delay(pollMillis)
        }
    }

    /** A join seen while waiting: its proof is checked with the secret; one that fails is somebody else's. */
    private fun joined(status: TaoTransferStatus): TaoTransferV2Failure? {
        if (mutablePhase.value != Phase.Waiting) return null
        val key = status.publicKey ?: return TaoTransferV2Failure.BAD_PROOF
        val label = status.label ?: return TaoTransferV2Failure.BAD_PROOF
        if (!offer.verifyJoin(transferId, key, label, status.proof.orEmpty())) return TaoTransferV2Failure.BAD_PROOF
        val code = try { offer.code(key) } catch (_: Exception) { return TaoTransferV2Failure.BAD_PROOF }
        mutablePhase.value = Phase.Asking(label, code, key)
        return null
    }

    /** The question's Add: the payload goes, sealed to the joined key. */
    suspend fun add() {
        val asking = mutablePhase.value as? Phase.Asking ?: return
        mutablePhase.value = Phase.Sending(asking.label)
        try {
            val sealed = offer.sealTransferLink(transferId, asking.joinPublicKey, payload())
            api.putPayload(transferId, sealed)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            end(TaoTransferV2Failure.of(error) ?: TaoTransferV2Failure.NOT_OPENED, cancel = true)
        }
    }

    /** Cancel, the dialog closed, or the screen left: the rendezvous is cancelled unless it is over. */
    suspend fun cancel() = end(null, cancel = true)
}

/**
 * N's side: joins the rendezvous of [join]'s link with this device's label and shows the code ([join]),
 * then waits for the sealed payload and opens it ([payload]): the base64url body any transfer import reads.
 */
internal class TaoTransferReceiveV2(
    private val join: TaoTransferJoin,
    private val api: TaoTransferJoinApi,
    private val pollMillis: Long = TAO_TRANSFER_POLL_MS,
) {
    val server: String get() = join.server()

    /** The code to show: "123456". */
    suspend fun join(label: String): String {
        try {
            api.join(join.transferId(), join.joinBodyJson(taoTransferLabel(label)))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            throw TaoTransferV2Failure.of(error)?.let(::TaoTransferV2Exception) ?: error
        }
        return join.code()
    }

    /** Waits for A's Add; the opened payload, checked to name the link's server. */
    suspend fun payload(): String {
        while (true) {
            val answer = try {
                api.fetch(join.transferId(), join.fetchToken())
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                TaoTransferV2Failure.of(error)?.let { throw TaoTransferV2Exception(it) }
                null
            }
            if (answer?.optString("state") == "sealed") {
                val sealed = answer.optString("sealed")
                return try { join.openPayload(sealed) } catch (_: Exception) { throw TaoTransferV2Exception(TaoTransferV2Failure.NOT_OPENED) }
            }
            delay(pollMillis)
        }
    }
}

/** A device's name as a join carries it: 1–64 Unicode code points, none of them a control character (Cc). */
internal fun taoTransferLabel(label: String): String {
    val points = label.codePoints().filter { !Character.isISOControl(it) }.toArray()
    val trimmed = String(points, 0, points.size).trim()
    val count = trimmed.codePointCount(0, trimmed.length)
    val cut = if (count > 64) trimmed.substring(0, trimmed.offsetByCodePoints(0, 64)).trim() else trimmed
    return cut.ifEmpty { "Android" }
}

/** What the new device shows while it waits: the code and the server it came through. */
internal data class TaoTransferV2Waiting(val code: String, val serverHost: String)
