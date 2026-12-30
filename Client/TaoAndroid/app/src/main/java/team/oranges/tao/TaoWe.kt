package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.GroupDocument
import team.oranges.tao.core.GroupDocumentDecision
import team.oranges.tao.core.GroupRevisionRecord

/**
 * We, the server's shared chat (docs/protocol.md "We, the server's shared chat"; docs/client.md
 * "We"): one chat for the people the server admin listed. It is a chat, not a contact: the engine
 * holds it as a pseudo-contact whose id can never be an account's, which no roster, IAM, receipt or
 * Contact Info ever reaches.
 */
internal object TaoWe {
    /** The chat's id here and on the wire (`chat_id`, the payload's `chat`); account ids are base62 SHA-256 digests. */
    const val CHAT_ID = "we"
    /** The pseudo-contact's kind: neither `person` nor `bot`. */
    const val KIND = "we"
    /** The fixed name, the same in every language. */
    const val NAME = "We"
    /** One `POST /v1/we/messages` carries at most this many copies; a bigger We takes several. */
    const val COPIES_PER_REQUEST = 1_000

    fun contact() = TaoContact(CHAT_ID, NAME, "", "", KIND)

    /** Where a copy goes once opened: a direct chat, We, the group the envelope names, or nowhere. */
    enum class Route { DIRECT, WE, GROUP, DROP }

    /**
     * A copy is in We only when the broker's `chat_id` and the decrypted payload both say `we`, and in
     * a group only when both name the same group (`grp_…`); one that names a chat on only one side — or
     * a chat this client does not know — is dropped, so neither the broker nor a member can move a
     * message, or a change to one, between chats. The shared code's `chat_route` (docs/group-chats.md
     * §6.1), whose cases TaoGroupsCoreTest checks this against; an empty mark is no mark.
     */
    fun route(envelopeChatId: String?, payload: TaoPayload): Route {
        val inner = when (payload) {
            is TaoPayload.Message -> payload.chat
            is TaoPayload.Update -> payload.chat
            else -> null
        }?.takeIf(String::isNotEmpty)
        val outer = envelopeChatId?.takeIf(String::isNotEmpty)
        return when {
            outer == null && inner == null -> Route.DIRECT
            outer != inner -> Route.DROP
            outer == CHAT_ID -> Route.WE
            TaoGroups.isGroupId(outer) -> Route.GROUP
            else -> Route.DROP
        }
    }
}

internal data class TaoWeMember(
    val accountId: String,
    val displayName: String?,
    val encryptionPublicKey: String,
    val signingPublicKey: String,
    /** docs/protocol.md "Key bundle v2"; null on older brokers and for an account without one. */
    val keyBundle: TaoKeyBundle? = null,
    /** docs/protocol.md "Frozen accounts": listed while switched off, and sealed no copy (the broker would refuse it). */
    val frozen: Boolean = false
) {
    /** The keys as an offer to the shared pin store (docs/group-chats.md §4.2), as a group member's are. */
    fun offered(): TaoContact = TaoContact(accountId, displayName ?: taoShortAccount(accountId), encryptionPublicKey, signingPublicKey,
        "person", keyBundle = keyBundle)
}

/** The capability of brokers with We's signed member list (docs/protocol.md "We's signed member list"). */
internal const val TAO_WE_SIGNED = "we-signed"

/**
 * `GET /v1/we`: whether this account is in We and, only then, who is (this account included). Kept
 * here also: the list the admin signed that this device checked and applied (docs/client.md "We's
 * signed member list") — once there is one, copies go only to the people it names — and whether the
 * broker named a list this device could not apply with none applied, which stops We's sending.
 */
internal data class TaoWeState(
    val member: Boolean,
    val members: List<TaoWeMember>,
    val document: GroupDocument? = null,
    val refused: Boolean = false
) {
    /**
     * The members a copy is sealed for: those the applied signed list names, none while a list was refused. Before
     * any list is applied, all of them — unless the broker lists `we-signed` (`signedRequired`): then nobody, since
     * the membership is unknown until a signed list is applied (docs/client.md "We's signed member list").
     */
    fun sealable(signedRequired: Boolean = false): List<TaoWeMember> = when {
        document != null -> document.members.toHashSet().let { signed -> members.filter { it.accountId in signed } }
        refused || signedRequired -> emptyList()
        else -> members
    }

    /** A signed list was refused and none is applied: nothing may go to We on the broker's word. */
    val sendingStopped: Boolean get() = refused && document == null

    /** On a broker with `we-signed`, no signed list applied yet: who is in We is unknown, and a send waits for the list. */
    fun membershipUnknown(signedRequired: Boolean): Boolean = signedRequired && document == null && !refused

    companion object {
        val OUTSIDE = TaoWeState(false, emptyList())

        fun fromJson(json: JSONObject): TaoWeState {
            if (!json.optBoolean("member")) return OUTSIDE
            val rows = json.optJSONArray("members") ?: JSONArray()
            return TaoWeState(true, (0 until rows.length()).mapNotNull { rows.optJSONObject(it) }.mapNotNull { row ->
                val accountId = row.optString("account_id").takeIf(String::isNotEmpty) ?: return@mapNotNull null
                val key = row.optString("encryption_public_key").takeIf(String::isNotEmpty) ?: return@mapNotNull null
                val name = if (row.isNull("display_name")) null else row.optString("display_name").trim().takeIf(String::isNotEmpty)
                TaoWeMember(accountId, name, key, row.optString("signing_public_key"), TaoKeyBundle.fromJson(row.optJSONObject("key_bundle")),
                    frozen = row.optBoolean("frozen", false))
            })
        }
    }
}

/** One copy the broker stored: its transport id, for whom, and its place in that account's order. */
internal data class TaoWeAccepted(val messageId: String, val recipientAccountId: String, val serverSequence: Long)

/**
 * What `POST /v1/we/messages` made of one message's copies, over every request it took: the copies
 * stored, the recipients refused (no longer in We), and the members that got no copy.
 */
internal data class TaoWeSendResult(val accepted: List<TaoWeAccepted>, val rejected: Set<String>, val missing: Set<String>) {
    companion object {
        fun fromJson(json: JSONObject): TaoWeSendResult {
            val accepted = json.optJSONArray("accepted") ?: JSONArray()
            val rejected = json.optJSONArray("rejected") ?: JSONArray()
            val missing = json.optJSONArray("missing_account_ids") ?: JSONArray()
            return TaoWeSendResult(
                (0 until accepted.length()).mapNotNull { accepted.optJSONObject(it) }.map {
                    TaoWeAccepted(it.getString("message_id"), it.getString("recipient_account_id"), it.getLong("server_sequence"))
                },
                (0 until rejected.length()).mapNotNull { rejected.optJSONObject(it)?.optString("recipient_account_id") }.toSet(),
                (0 until missing.length()).mapNotNull { missing.optString(it).takeIf(String::isNotEmpty) }.toSet()
            )
        }

        /**
         * Several requests for one message: each says who it left out, so a member is missing only
         * when every request left it out.
         */
        fun merge(results: List<TaoWeSendResult>): TaoWeSendResult = TaoWeSendResult(
            results.flatMap { it.accepted },
            results.flatMapTo(HashSet()) { it.rejected },
            results.map { it.missing }.reduceOrNull { left, right -> left intersect right }.orEmpty()
        )
    }
}

/** A We message's copies as its outbox entry keeps them: an object like every other entry's envelope. */
internal fun taoWeOutboxCopies(copies: JSONArray): String = JSONObject().put("copies", copies).toString()

/** The recipients of a message's copies as they wait in the outbox. */
internal fun taoWeRecipients(copies: JSONArray): Set<String> =
    (0 until copies.length()).mapNotNullTo(HashSet()) { copies.optJSONObject(it)?.optString("recipient_account_id") }

/**
 * Who a We message still owes a copy, after the broker named `missing` members and the list was
 * read again (`fresh`): the members still on it that none of the copies went to.
 */
internal fun taoWeOwed(sentTo: Set<String>, missing: Set<String>, fresh: TaoWeState, signedRequired: Boolean = false): List<TaoWeMember> =
    if (!fresh.member) emptyList() else fresh.sealable(signedRequired).filter { it.accountId in missing && it.accountId !in sentTo }

/**
 * Who of We's members a copy is sealed for, and to which keys (docs/group-chats.md §4.2): those pinned here
 * — a contact's pin, else the shared pin store's, where the sync puts We's members as it does a group's —
 * and the list's own for a member with no pin yet. A member whose other keys are held aside gets no copy
 * until the person accepts them or compares the safety code. Our own account is sealed to as it is.
 */
internal fun taoWeSealTargets(members: List<TaoWeMember>, ownAccountId: String, keysOf: (String) -> TaoContact?): List<TaoWeMember> =
    members.mapNotNull { member ->
        if (member.accountId == ownAccountId) return@mapNotNull member
        val pin = keysOf(member.accountId)?.takeIf { it.encryptionPublicKey.isNotEmpty() } ?: return@mapNotNull member
        if (pin.pendingKeys != null) return@mapNotNull null
        if (pin.encryptionPublicKey == member.encryptionPublicKey) member
        else member.copy(encryptionPublicKey = pin.encryptionPublicKey, signingPublicKey = pin.signingPublicKey, keyBundle = pin.keyBundle)
    }

/** The names of the people who wrote in We: the list's, then a contact's, then what the account lookup said. */
internal fun taoWeAuthorNames(members: List<TaoWeMember>, contacts: List<TaoContact>, looked: Map<String, String>): Map<String, String> =
    buildMap {
        putAll(looked)
        contacts.filter { it.kind == "person" || it.kind == "bot" }.forEach { put(it.accountId, it.displayName) }
        members.forEach { member -> member.displayName?.let { put(member.accountId, it) } }
    }

// MARK: We's signed member list (docs/protocol.md "We's signed member list", docs/client.md)

/** An entry of the admin's list in Server Admin, which the admin's client signs (`GET /v1/we` `list`). */
internal data class TaoWeListEntry(val accountId: String, val displayName: String?)

/**
 * `GET /v1/we` as the broker sent it: who is in We, and — unchecked — the list the admin signed, the
 * admin's keys to check it, and for the server admin `manager` and Server Admin's list. Brokers before
 * schema 34 send none of these.
 */
internal data class TaoWeAnswer(
    val state: TaoWeState,
    val document: GroupDocument? = null,
    val admin: TaoGroupMember? = null,
    val manager: Boolean = false,
    val list: List<TaoWeListEntry>? = null,
    /** The broker's `after_sequence` of [document]. */
    val afterSequence: Long = 0L,
    /** docs/protocol.md "Handing over to a new admin": this account signed [document] as an earlier server admin, and hands it over. */
    val handOver: Boolean = false
) {
    companion object {
        fun fromJson(json: JSONObject): TaoWeAnswer = TaoWeAnswer(
            TaoWeState.fromJson(json),
            taoGroupDocument(json.optJSONObject("document")),
            TaoGroupMember.fromJson(json.optJSONObject("admin")),
            json.optBoolean("manager", false),
            json.optJSONArray("list")?.let { rows ->
                (0 until rows.length()).mapNotNull { rows.optJSONObject(it) }.mapNotNull { row ->
                    val accountId = row.optString("account_id").takeIf(String::isNotEmpty) ?: return@mapNotNull null
                    TaoWeListEntry(accountId, if (row.isNull("display_name")) null else row.optString("display_name").trim().takeIf(String::isNotEmpty))
                }
            },
            json.optLong("after_sequence", 0L),
            json.optBoolean("hand_over", false)
        )
    }
}

/**
 * What this device made of the signed list `GET /v1/we` named: the list to keep, whether sending stops, the decision (null without a
 * list), and — when the chain proved it — the checked chain.
 */
internal data class TaoWeChecked(val document: GroupDocument?, val refused: Boolean, val decision: GroupDocumentDecision?,
                                 val chain: List<GroupRevisionRecord>? = null)

/**
 * The We document `answer` names, checked against the one applied here by the group rules 1–4 (the
 * admin's key bound to its account id, the server admin pinned with groups, revisions only growing,
 * `previous` chaining): applied when it holds, the applied one kept otherwise. No list keeps what is
 * applied; one refused with nothing applied stops We's sending. Pure: the caller stores the result.
 */
internal fun taoCheckWe(
    core: TaoGroupCore,
    answer: TaoWeAnswer,
    applied: GroupDocument?,
    serverAdmin: String?,
    keyOf: (String) -> TaoSignerKey?,
    /** `GET /v1/we/revisions`, read only when the document cannot be checked alone (a hand-over, docs/protocol.md "Handing over to a new admin"). */
    chain: () -> List<GroupRevisionRecord>? = { null },
    /** Whether an admin is the pinned server admin or one it moved from (rule 3 after hand-overs). */
    knows: (String) -> Boolean = { serverAdmin == null || it == serverAdmin }
): TaoWeChecked {
    val document = answer.document ?: return TaoWeChecked(applied, false, null)
    val key = keyOf(document.adminAccountId)
    if (document.groupId != TaoWe.CHAT_ID || key == null) return TaoWeChecked(applied, applied == null, GroupDocumentDecision.INVALID)
    val previousKey = applied?.adminAccountId?.takeIf { it != document.adminAccountId }?.let(keyOf)
    return when (val decision = core.decision(document, key.signingPublicKey, key.chain, applied, serverAdmin,
        previousKey?.signingPublicKey, previousKey?.chain.orEmpty())) {
        GroupDocumentDecision.APPLY, GroupDocumentDecision.HAND_OVER -> TaoWeChecked(document, false, decision)
        GroupDocumentDecision.SAME -> TaoWeChecked(applied, false, decision)
        GroupDocumentDecision.OTHER_GROUP_ADMIN, GroupDocumentDecision.INVALID -> {
            val revisions = chain()
            if (revisions != null && taoChainProves(core, TaoWe.CHAT_ID, document, revisions, applied, keyOf) &&
                (applied != null || knows(document.adminAccountId) || revisions.any { knows(it.document.adminAccountId) })) {
                TaoWeChecked(document, false, GroupDocumentDecision.HAND_OVER, taoCheckedChain(core, TaoWe.CHAT_ID, document, revisions, keyOf))
            } else TaoWeChecked(applied, applied == null, decision)
        }
        else -> TaoWeChecked(applied, applied == null, decision)
    }
}

/** What the admin's device does with Server Admin's list. */
internal sealed interface TaoWePlan {
    /** The lists agree, or the chain is another admin's. */
    data object None : TaoWePlan
    /** Only removals: signed without asking. */
    data class Sign(val document: GroupDocument) : TaoWePlan
    /** Additions: the admin is asked first. */
    data class Ask(val question: TaoWeSigningQuestion) : TaoWePlan
}

/** The admin's question before its device signs people into We: who is added (with short ids: a name is the broker's word), who is taken off, and the unsigned revision. */
internal data class TaoWeSigningQuestion(val added: List<TaoWeListEntry>, val removed: List<String>, val document: GroupDocument) {
    val id: String get() = "${document.revision}:${document.members.joinToString(",")}"

    /** "Anna (a1b2c3…d4e5f6), Boris (…)". */
    fun addedNames(): String = added.joinToString(", ") { entry ->
        entry.displayName?.let { "$it (${taoShortAccount(entry.accountId)})" } ?: taoShortAccount(entry.accountId)
    }
}

/** Server Admin's `list` against the latest list applied here: nothing when they agree, else the next revision (`issuedAt` never before the applied one's). */
internal fun taoWeSigningPlan(core: TaoGroupCore, list: List<TaoWeListEntry>, applied: GroupDocument?, admin: String, now: Long = System.currentTimeMillis()): TaoWePlan {
    if (applied != null && applied.adminAccountId != admin) return TaoWePlan.None
    val wanted = list.mapTo(HashSet()) { it.accountId }
    val have = applied?.members.orEmpty().toHashSet()
    if ((applied == null && wanted.isEmpty()) || (applied != null && wanted == have)) return TaoWePlan.None
    val document = GroupDocument(TaoWe.CHAT_ID, (applied?.revision ?: 0L) + 1, applied?.let(core::documentHash).orEmpty(), admin, TaoWe.NAME,
        false, wanted.sorted(), null, maxOf(now, (applied?.issuedAt ?: 0L) + 1), "")
    val added = list.filter { it.accountId !in have }.sortedBy { (it.displayName ?: it.accountId).lowercase() }
    if (added.isEmpty()) return TaoWePlan.Sign(document)
    return TaoWePlan.Ask(TaoWeSigningQuestion(added, (have - wanted).sorted(), document))
}

/** A Server Admin command that may change the admin's list: the admin's device reads We again after it. */
internal fun taoWeListCommand(event: JSONObject): Boolean =
    event.optString("type") in setOf("we.add", "we.remove", "we.set", "circle.set", "account.delete")
