package team.oranges.tao

import org.json.JSONObject
import java.security.GeneralSecurityException
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * docs/protocol.md "Call data packets": small JSON objects next to the audio on topic `tao.call`, sealed with a
 * key both parties derive from the call key, so LiveKit relays them without being able to read them.
 */
internal object TaoCallData {
    const val TOPIC = "tao.call"
    const val VERSION: Byte = 0x01
    const val LABEL = "tao-silence:call-data:v1"
    /** A sealed packet is at most 4 KiB. */
    const val MAX_PACKET_BYTES = 4096
    private const val NONCE_BYTES = 12
    private const val TAG_BYTES = 16

    /** HKDF-SHA256 of the call key, salted with the call id: one block is all 32 bytes need. */
    fun dataKey(callKey: String, callId: String): ByteArray {
        val secret = hmac(callId.toByteArray(), Base64.getUrlDecoder().decode(callKey))
        return try { hmac(secret, LABEL.toByteArray() + 1.toByte()) } finally { secret.fill(0) }
    }

    /** The sender's room identity is authenticated, so a packet cannot pass as another participant's. */
    private fun additionalData(callId: String, senderIdentity: String) = "$LABEL\n$callId\n$senderIdentity".toByteArray()

    /** `0x01 || nonce || AES-256-GCM(plaintext) || tag`. `nonce` is for the test vector only. */
    fun seal(plaintext: ByteArray, callKey: String, callId: String, senderIdentity: String, nonce: ByteArray? = null): ByteArray {
        val used = nonce ?: ByteArray(NONCE_BYTES).also(SecureRandom()::nextBytes)
        val sealed = cipher(Cipher.ENCRYPT_MODE, callKey, callId, senderIdentity, used).doFinal(plaintext)
        return byteArrayOf(VERSION) + used + sealed
    }

    /**
     * The plaintext of a packet from `senderIdentity`, or null: another version, another call, another
     * sender, a wrong key or a damaged packet all fail the same way.
     */
    fun open(packet: ByteArray, callKey: String, callId: String, senderIdentity: String): ByteArray? {
        if (packet.size !in (1 + NONCE_BYTES + TAG_BYTES)..MAX_PACKET_BYTES || packet[0] != VERSION) return null
        return try {
            cipher(Cipher.DECRYPT_MODE, callKey, callId, senderIdentity, packet.copyOfRange(1, 1 + NONCE_BYTES))
                .doFinal(packet, 1 + NONCE_BYTES, packet.size - 1 - NONCE_BYTES)
        } catch (_: GeneralSecurityException) { null } catch (_: IllegalArgumentException) { null }
    }

    private fun cipher(mode: Int, callKey: String, callId: String, senderIdentity: String, nonce: ByteArray): Cipher {
        val key = dataKey(callKey, callId)
        return try {
            Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, nonce))
                updateAAD(additionalData(callId, senderIdentity))
            }
        } finally { key.fill(0) }
    }

    private fun hmac(key: ByteArray, data: ByteArray): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); doFinal(data) }
}

/** One opened packet. Unknown types and fields are ignored; a field of the wrong type reads as absent. */
internal data class TaoCallDataEvent(
    val seq: Long,
    val type: String,
    val state: String? = null,
    val turn: Int? = null,
    val role: String? = null,
    val text: String? = null,
    val interrupted: Boolean? = null
) {
    companion object {
        fun fromJson(plaintext: ByteArray): TaoCallDataEvent? {
            val json = try { JSONObject(plaintext.decodeToString()) } catch (_: Exception) { return null }
            return TaoCallDataEvent(
                seq = whole(json, "seq") ?: return null,
                type = json.opt("type") as? String ?: return null,
                state = json.opt("state") as? String,
                turn = whole(json, "turn")?.takeIf { it in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt(),
                role = json.opt("role") as? String,
                text = json.opt("text") as? String,
                interrupted = json.opt("interrupted") as? Boolean
            )
        }

        private fun whole(json: JSONObject, key: String): Long? = when (val value = json.opt(key)) {
            is Int -> value.toLong()
            is Long -> value
            else -> null
        }

        /** What this side sends: only `interrupt`. */
        fun interrupt(seq: Long, turn: Int): ByteArray =
            JSONObject().put("seq", seq).put("type", "interrupt").put("turn", turn).toString().toByteArray()
    }
}

/**
 * Takes packets only from the call's peer (an identity `peer_account_id:…`), and from each sender only a `seq`
 * above the last one it took.
 */
internal class TaoCallDataReceiver(private val callKey: String, val callId: String, private val peerAccountId: String) {
    private val lastSequence = HashMap<String, Long>()

    fun open(packet: ByteArray, senderIdentity: String): TaoCallDataEvent? {
        if (!senderIdentity.startsWith("$peerAccountId:")) return null
        val event = TaoCallData.open(packet, callKey, callId, senderIdentity)?.let(TaoCallDataEvent::fromJson) ?: return null
        if (event.seq <= (lastSequence[senderIdentity] ?: 0)) return null
        lastSequence[senderIdentity] = event.seq
        return event
    }
}

internal enum class TaoCallAgentState { LISTENING, THINKING, SPEAKING }

/**
 * The peer is a call agent (a bot that talks): what it said it is doing, and the last lines heard and spoken. A
 * call with a person never has one.
 */
internal data class TaoCallAgent(
    val state: TaoCallAgentState = TaoCallAgentState.LISTENING,
    /** The caller's utterances, from 1; the greeting is turn 0. */
    val turn: Int = 0,
    /** The last `user` caption: what the agent heard. */
    val heard: String? = null,
    /** The agent's sentence being spoken, or the part heard of the one cut off. */
    val saying: String? = null,
    val wasInterrupted: Boolean = false
) {
    /** The person may cut it off while it thinks or speaks. */
    val canInterrupt: Boolean get() = state != TaoCallAgentState.LISTENING

    private fun apply(event: TaoCallDataEvent): TaoCallAgent = when (event.type) {
        "state" -> copy(state = TaoCallAgentState.entries.find { it.name.lowercase() == event.state } ?: state, turn = event.turn ?: turn)
        "caption" -> {
            val text = event.text.orEmpty().trim().take(CAPTION_LIMIT)
            when {
                text.isEmpty() -> this
                // A new utterance: what the agent said before it is over.
                event.role == "user" -> copy(heard = text, saying = null, wasInterrupted = false, turn = maxOf(turn, event.turn ?: turn))
                event.role == "agent" -> copy(saying = text, wasInterrupted = event.interrupted == true)
                else -> this
            }
        }
        else -> this
    }

    companion object {
        const val CAPTION_LIMIT = 500

        /** The peer is an agent from its first valid `hello` or `state`; anything else before that changes nothing. */
        fun applying(event: TaoCallDataEvent, agent: TaoCallAgent?): TaoCallAgent? =
            (agent ?: TaoCallAgent().takeIf { event.type == "hello" || event.type == "state" })?.apply(event)
    }
}
