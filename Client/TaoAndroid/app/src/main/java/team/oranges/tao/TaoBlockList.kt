package team.oranges.tao

import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * The account's block list on this device (docs/client.md "Blocking and reporting"), as the broker last
 * gave it (`GET /v1/blocks`) or as Block and Unblock changed it: one file, `block-list.tsl`, holding one
 * value sealed under the store key for `block-list` (docs/client.md "Local store encryption"), with the
 * account it belongs to inside — another account's list reads as none. Kept so every incoming path
 * drops a blocked signer from the first moment of a launch, and so a failed `GET /v1/blocks` keeps it.
 */
internal object TaoBlockList {
    const val PURPOSE = "block-list"
    const val FILE_NAME = "block-list.tsl"

    fun file(directory: File) = File(directory, FILE_NAME)

    fun encode(accountId: String, blocked: Set<String>): String =
        JSONObject().put("account_id", accountId).put("blocked", JSONArray(blocked.sorted())).toString()

    /** The ids of `json` when it is `accountId`'s list; null for another account's or one that does not read. */
    fun decode(json: String, accountId: String): Set<String>? = try {
        val list = JSONObject(json)
        if (list.optString("account_id") != accountId) null
        else list.optJSONArray("blocked")?.let { ids -> (0 until ids.length()).mapNotNull { ids.optString(it).takeIf(String::isNotEmpty) }.toSet() }
    } catch (_: org.json.JSONException) {
        null
    }

    /** What is kept for `accountId`: null when nothing is (no file, another account's, a value that does not open). */
    fun load(file: File, sealer: TaoLocalSealer, accountId: String): Set<String>? {
        if (!file.exists() && !File(file.path + ".bak").exists()) return null
        return try {
            decode(String(sealer.open(PURPOSE, AtomicFile(file).readFully()), Charsets.UTF_8), accountId)
        } catch (_: TaoLocalStoreUnreadable) {
            null
        } catch (_: java.io.IOException) {
            null
        }
    }

    fun save(file: File, sealer: TaoLocalSealer, accountId: String, blocked: Set<String>) {
        file.parentFile?.mkdirs()
        val atomic = AtomicFile(file)
        val output = atomic.startWrite()
        try {
            output.write(sealer.seal(PURPOSE, encode(accountId, blocked).toByteArray(Charsets.UTF_8)))
            atomic.finishWrite(output)
        } catch (error: Exception) {
            atomic.failWrite(output)
            throw error
        }
    }

    fun clear(file: File) {
        AtomicFile(file).delete()
    }

    /** Whether `signer` is someone this account blocked — never the account itself. */
    fun isBlocked(signer: String?, ownAccountId: String?, blocked: Set<String>): Boolean =
        signer != null && signer != ownAccountId && signer in blocked

    /**
     * An envelope signed by a blocked account that is acknowledged and dropped before it is opened, never
     * shown and never notified: every direct one (no `chat_id`) — messages, reactions, edits, deletions,
     * receipts. In We and in groups a blocked member's copies are kept, so threads hold; their messages
     * show collapsed ([collapses]).
     */
    fun drops(envelope: RemoteEnvelope, ownAccountId: String?, blocked: Set<String>): Boolean =
        envelope.chatId.isNullOrEmpty() && isBlocked(TaoEnvelopeVerification.signer(envelope), ownAccountId, blocked)

    /**
     * Who gets no copy of an update in We or a group: a reaction is not sealed for a blocked member, and a
     * member the broker then reports missing counts as sent to. Edits, deletions and messages go to everyone.
     */
    fun skipsOf(kind: String?, ownAccountId: String?, blocked: Set<String>): Set<String> =
        if (kind != TaoWire.REACTION) emptySet() else blocked.filterTo(HashSet()) { it != ownAccountId }

    /** A message of We or a group whose author is blocked: "Message from a blocked person" until tapped, and never notified. */
    fun collapses(message: TaoMessage, ownAccountId: String?, blocked: Set<String>): Boolean =
        !message.outgoing && taoIsSharedChat(message.contactId) && isBlocked(message.authorId, ownAccountId, blocked)
}
