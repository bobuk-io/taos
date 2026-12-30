package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import team.oranges.tao.core.ChatRevision
import team.oranges.tao.core.ChatRevisionVerdict
import team.oranges.tao.core.ChatRoute
import team.oranges.tao.core.GroupDocument
import team.oranges.tao.core.GroupDocumentDecision
import team.oranges.tao.core.GroupHistoryEntry
import team.oranges.tao.core.GroupLeave
import team.oranges.tao.core.GroupLeaveRecord
import team.oranges.tao.core.GroupMembership
import team.oranges.tao.core.GroupMessageRef
import team.oranges.tao.core.GroupRevisionRecord
import team.oranges.tao.core.GroupTimelineItem

/**
 * Groups (docs/group-chats.md, docs/protocol.md "Groups", docs/client.md "Groups"): a chat whose member
 * list the server admin signs. It rides We's transport — a sealed copy per member — and, like We, is a
 * chat and not a contact: the engine holds it as a pseudo-contact whose id (`grp_` and 22 base62
 * characters) can never be an account's, nor `we`.
 */
internal object TaoGroups {
    /** The pseudo-contact's kind. */
    const val KIND = "group"
    /** `GET /v1/server-info` lists it on a broker with groups. */
    const val CAPABILITY = "groups"
    /** One `POST /v1/groups/{id}/messages` carries at most this many copies; a bigger group takes several. */
    const val COPIES_PER_REQUEST = 1_000
    /** How often a send reads the group again for members it missed before it settles for what went out. */
    const val SEND_ROUNDS = 3
    private val ID = Regex("grp_[0-9A-Za-z]{22}")

    /** `grp_` and 22 base62 characters, as the shared code's `is_group_id`. */
    fun isGroupId(value: String?): Boolean = value != null && ID.matches(value)

    fun contact(groupId: String, title: String) = TaoContact(groupId, title, "", "", KIND)
}

/** A group or We: chats with a copy per member, authors named on each message, no receipts or streams. */
internal fun taoIsSharedChat(chatId: String): Boolean = chatId == TaoWe.CHAT_ID || TaoGroups.isGroupId(chatId)

/**
 * The shared group code of tao-core (docs/group-chats.md §6.1) as the Android client calls it. Only
 * group copies and the group screens reach it: the other unit tests, which run without the native
 * library, never do, and the *CoreTest ones run it for real.
 */
internal interface TaoGroupCore {
    /** A document naming another admin than `applied`'s is a hand-over only under `applied`'s admin's key (`previousAdminKey`). */
    fun decision(document: GroupDocument, adminSigningKey: String, adminChain: String, applied: GroupDocument?, serverAdmin: String?,
                 previousAdminKey: String? = null, previousAdminChain: String = ""): GroupDocumentDecision
    fun verifyDocument(document: GroupDocument, adminSigningKey: String, adminChain: String): Boolean
    /** docs/protocol.md "Handing over to a new admin": `document` hands `previous` over, signed by `previous`'s admin. */
    fun verifyHandOver(document: GroupDocument, previous: GroupDocument, previousAdminKey: String, chain: String): Boolean
    fun isHandOver(document: GroupDocument, previous: GroupDocument): Boolean
    /** docs/protocol.md "We's signed member list": the author of a We copy was in We by the signed lists. */
    fun weMemberAt(accountId: String, serverSequence: Long, revisions: List<GroupRevisionRecord>): Boolean
    /** docs/protocol.md "The chat's revision in a payload": what a copy's `chat_revision` makes of its author. */
    fun chatRevisionVerdict(author: String, named: ChatRevision?, revisions: List<GroupRevisionRecord>, leaves: List<GroupLeaveRecord>,
                            sentAt: Long, requiredFrom: Long): ChatRevisionVerdict
    fun verifyLeave(groupId: String, leave: GroupLeave, signingKey: String, chain: String): Boolean
    /** docs/protocol.md "Retired keys": a leave this device has not applied yet holds only under the leaver's current key. */
    fun verifyLeaveCurrent(groupId: String, leave: GroupLeave, signingKey: String, chain: String): Boolean
    fun membership(document: GroupDocument, leaves: List<GroupLeave>, deleted: List<String>): GroupMembership
    fun memberAt(accountId: String, serverSequence: Long, revisions: List<GroupRevisionRecord>, leaves: List<GroupLeaveRecord>): Boolean
    fun sealsForBot(kind: String, addressedTo: List<String>, bot: String?, target: GroupMessageRef?): Boolean
    fun recipients(membership: GroupMembership, ownAccountId: String, sealForBot: Boolean): List<String>
    fun addressedTo(sender: String, mentioned: List<String>, bot: String?, threadRoot: GroupMessageRef?): List<String>
    fun botHistory(timeline: List<GroupTimelineItem>, bot: String?): List<GroupHistoryEntry>
    fun documentHash(document: GroupDocument): String
    fun newGroupId(): String
    fun isValidTitle(title: String): Boolean

    object Native : TaoGroupCore {
        override fun decision(document: GroupDocument, adminSigningKey: String, adminChain: String, applied: GroupDocument?, serverAdmin: String?,
                              previousAdminKey: String?, previousAdminChain: String) =
            team.oranges.tao.core.groupDocumentDecision(document, adminSigningKey, adminChain, applied, serverAdmin, previousAdminKey, previousAdminChain)
        override fun verifyDocument(document: GroupDocument, adminSigningKey: String, adminChain: String) =
            team.oranges.tao.core.verifyGroupDocument(document, adminSigningKey, adminChain)
        override fun verifyHandOver(document: GroupDocument, previous: GroupDocument, previousAdminKey: String, chain: String) =
            team.oranges.tao.core.verifyGroupHandOver(document, previous, previousAdminKey, chain)
        override fun isHandOver(document: GroupDocument, previous: GroupDocument) = team.oranges.tao.core.isGroupHandOver(document, previous)
        override fun weMemberAt(accountId: String, serverSequence: Long, revisions: List<GroupRevisionRecord>) =
            team.oranges.tao.core.weMemberAt(accountId, serverSequence, revisions)
        override fun chatRevisionVerdict(author: String, named: ChatRevision?, revisions: List<GroupRevisionRecord>, leaves: List<GroupLeaveRecord>,
                                         sentAt: Long, requiredFrom: Long) =
            team.oranges.tao.core.chatRevisionVerdict(author, named, revisions, leaves, sentAt, requiredFrom)
        override fun verifyLeave(groupId: String, leave: GroupLeave, signingKey: String, chain: String) =
            team.oranges.tao.core.verifyGroupLeave(groupId, leave, signingKey, chain)
        override fun verifyLeaveCurrent(groupId: String, leave: GroupLeave, signingKey: String, chain: String) =
            team.oranges.tao.core.verifyGroupLeaveCurrent(groupId, leave, signingKey, chain)
        override fun membership(document: GroupDocument, leaves: List<GroupLeave>, deleted: List<String>) =
            team.oranges.tao.core.effectiveGroupMembership(document, leaves, deleted)
        override fun memberAt(accountId: String, serverSequence: Long, revisions: List<GroupRevisionRecord>, leaves: List<GroupLeaveRecord>) =
            team.oranges.tao.core.groupMemberAt(accountId, serverSequence, revisions, leaves)
        override fun sealsForBot(kind: String, addressedTo: List<String>, bot: String?, target: GroupMessageRef?) =
            team.oranges.tao.core.groupSealsForBot(kind, addressedTo, bot, target)
        override fun recipients(membership: GroupMembership, ownAccountId: String, sealForBot: Boolean) =
            team.oranges.tao.core.groupRecipients(membership, ownAccountId, sealForBot)
        override fun addressedTo(sender: String, mentioned: List<String>, bot: String?, threadRoot: GroupMessageRef?) =
            team.oranges.tao.core.groupAddressedTo(sender, mentioned, bot, threadRoot)
        override fun botHistory(timeline: List<GroupTimelineItem>, bot: String?) = team.oranges.tao.core.groupBotHistory(timeline, bot)
        override fun documentHash(document: GroupDocument) = team.oranges.tao.core.groupDocumentHash(document)
        override fun newGroupId() = team.oranges.tao.core.newGroupId()
        override fun isValidTitle(title: String) = team.oranges.tao.core.isValidGroupTitle(title)
    }
}

// MARK: The wire (docs/protocol.md "Reading groups")

private fun JSONObject.text(key: String): String? = if (has(key) && !isNull(key)) opt(key) as? String else null

private fun JSONObject.texts(key: String): List<String> {
    val array = optJSONArray(key) ?: return emptyList()
    return (0 until array.length()).mapNotNull { array.opt(it) as? String }
}

/** A document's JSON form (docs/protocol.md "The group document"); null when a field it must have is missing. */
internal fun taoGroupDocument(json: JSONObject?): GroupDocument? {
    json ?: return null
    val groupId = json.text("group_id") ?: return null
    val admin = json.text("admin_account_id") ?: return null
    val title = json.text("title") ?: return null
    if (!json.has("revision") || !json.has("issued_at")) return null
    return GroupDocument(groupId, json.optLong("revision"), json.text("previous").orEmpty(), admin, title, json.optBoolean("archived", false),
        json.texts("members"), json.text("bot_account_id")?.takeIf(String::isNotEmpty), json.optLong("issued_at"), json.text("signature").orEmpty())
}

internal fun GroupDocument.toJson(): JSONObject = JSONObject()
    .put("group_id", groupId).put("revision", revision).put("previous", previous).put("admin_account_id", adminAccountId)
    .put("title", title).put("archived", archived).put("members", JSONArray(members))
    .put("bot_account_id", botAccountId ?: JSONObject.NULL).put("issued_at", issuedAt).put("signature", signature)

/** A leave statement's JSON form; one listed under its group may leave out `group_id`, which `groupId` supplies. */
internal fun taoGroupLeave(json: JSONObject?, groupId: String): GroupLeave? {
    json ?: return null
    val account = json.text("account_id") ?: return null
    if (!json.has("revision") || !json.has("issued_at")) return null
    return GroupLeave(json.text("group_id")?.takeIf(String::isNotEmpty) ?: groupId, account, json.optLong("revision"), json.optLong("issued_at"),
        json.text("signature").orEmpty())
}

internal fun GroupLeave.toJson(): JSONObject = JSONObject().put("group_id", groupId).put("account_id", accountId).put("revision", revision)
    .put("issued_at", issuedAt).put("signature", signature)

/**
 * One account of a group's `members` hint (docs/protocol.md "Reading groups"): its name and keys, so a
 * client needs no lookups. A hint only: who is in a group is its signed document alone.
 */
internal data class TaoGroupMember(
    val accountId: String,
    val displayName: String?,
    val kind: String,
    val signingPublicKey: String,
    val encryptionPublicKey: String,
    val keyBundle: TaoKeyBundle? = null,
    val frozen: Boolean = false,
    /** docs/protocol.md "Key rotation and device keys": the account's chain, when it reissued its keys. */
    val keyChain: String? = null
) {
    val isBot: Boolean get() = kind == "bot"

    /** The keys as an offer to the pin (docs/client.md "Key pinning and the safety code"). */
    fun offered(): TaoContact = TaoContact(accountId, displayName ?: taoShortAccount(accountId), encryptionPublicKey, signingPublicKey,
        if (isBot) "bot" else "person", keyBundle = keyBundle)

    fun toJson(): JSONObject = JSONObject().put("account_id", accountId).put("display_name", displayName ?: JSONObject.NULL).put("kind", kind)
        .put("signing_public_key", signingPublicKey).put("encryption_public_key", encryptionPublicKey)
        .put("key_bundle", keyBundle?.toJson() ?: JSONObject.NULL).put("frozen", frozen)
        .apply { keyChain?.let { put("key_chain", JSONArray(it)) } }

    companion object {
        fun fromJson(json: JSONObject?): TaoGroupMember? {
            json ?: return null
            val accountId = json.text("account_id")?.takeIf(String::isNotEmpty) ?: return null
            val encryption = json.text("encryption_public_key")?.takeIf(String::isNotEmpty) ?: return null
            return TaoGroupMember(accountId, json.text("display_name")?.trim()?.takeIf(String::isNotEmpty), json.text("kind") ?: "person",
                json.text("signing_public_key").orEmpty(), encryption, TaoKeyBundle.fromJson(json.optJSONObject("key_bundle")),
                json.optBoolean("frozen", false), json.optJSONArray("key_chain")?.takeIf { it.length() > 0 }?.toString())
        }
    }
}

/** One `Group` of `GET /v1/groups` or `GET /v1/groups/{id}`, as the broker sent it: nothing in it is checked yet. */
internal data class TaoGroupWire(
    val groupId: String,
    val member: Boolean,
    val document: GroupDocument,
    val leaves: List<GroupLeave>,
    val members: List<TaoGroupMember>,
    val afterSequence: Long
) {
    companion object {
        fun fromJson(json: JSONObject): TaoGroupWire? {
            val document = taoGroupDocument(json.optJSONObject("document")) ?: return null
            val groupId = json.text("group_id") ?: document.groupId
            if (groupId != document.groupId || !TaoGroups.isGroupId(groupId)) return null
            val leaves = json.optJSONArray("leaves") ?: JSONArray()
            val members = json.optJSONArray("members") ?: JSONArray()
            return TaoGroupWire(groupId, json.optBoolean("member", false), document,
                (0 until leaves.length()).mapNotNull { taoGroupLeave(leaves.optJSONObject(it), groupId) },
                (0 until members.length()).mapNotNull { TaoGroupMember.fromJson(members.optJSONObject(it)) },
                json.optLong("after_sequence", 0L))
        }
    }
}

/**
 * `GET /v1/groups`: the account's groups revision, the server admin with its keys, whether this account manages groups, its groups,
 * and (docs/protocol.md "Handing over to a new admin") the groups it signed as an earlier server admin and hands over.
 */
internal data class TaoGroupsAnswer(val revision: Long, val admin: TaoGroupMember?, val manager: Boolean, val groups: List<TaoGroupWire>,
                                    val handOver: List<String> = emptyList()) {
    companion object {
        fun fromJson(json: JSONObject): TaoGroupsAnswer {
            val groups = json.optJSONArray("groups") ?: JSONArray()
            return TaoGroupsAnswer(json.optLong("revision", 0L), TaoGroupMember.fromJson(json.optJSONObject("admin")), json.optBoolean("manager", false),
                (0 until groups.length()).mapNotNull { groups.optJSONObject(it)?.let(TaoGroupWire::fromJson) }, json.texts("hand_over"))
        }
    }
}

/** `GET /v1/groups/{id}/revisions`: every revision and leave the account may see, each with its `after_sequence`; unchecked. */
internal data class TaoGroupChain(val revisions: List<GroupRevisionRecord>, val leaves: List<GroupLeaveRecord>) {
    companion object {
        fun fromJson(json: JSONObject, groupId: String): TaoGroupChain {
            val revisions = json.optJSONArray("revisions") ?: JSONArray()
            val leaves = json.optJSONArray("leaves") ?: JSONArray()
            return TaoGroupChain(
                (0 until revisions.length()).mapNotNull { index ->
                    val row = revisions.optJSONObject(index) ?: return@mapNotNull null
                    taoGroupDocument(row)?.takeIf { it.groupId == groupId }?.let { GroupRevisionRecord(it, row.optLong("after_sequence", 0L)) }
                },
                (0 until leaves.length()).mapNotNull { index ->
                    val row = leaves.optJSONObject(index) ?: return@mapNotNull null
                    taoGroupLeave(row, groupId)?.takeIf { it.groupId == groupId }?.let { GroupLeaveRecord(it, row.optLong("after_sequence", 0L)) }
                })
        }
    }
}

/** What `POST /v1/groups/{id}/messages` made of one message's copies, over every request it took: as We's answer. */
internal typealias TaoGroupSendResult = TaoWeSendResult

// MARK: What this device keeps of a group (docs/group-chats.md §6.2)

/**
 * One group as this device last checked it: the latest document it applied, the leaves against that
 * revision, the chain it knows (for the authors of older copies and the system lines), the names the
 * broker gave, the accounts it no longer has, and what this account is to the group.
 */
internal data class TaoGroupRecord(
    val document: GroupDocument,
    /** The broker's `after_sequence` of [document]. */
    val afterSequence: Long,
    /** The broker said this account is among the members now. */
    val member: Boolean,
    /** Checked leave statements against [document]'s revision. */
    val leaves: List<GroupLeave> = emptyList(),
    /** The checked chain, oldest first: every revision this device knows, with its `after_sequence`. */
    val revisions: List<GroupRevisionRecord> = emptyList(),
    /** The checked leave statements of the chain, with their `after_sequence`. */
    val leaveRecords: List<GroupLeaveRecord> = emptyList(),
    /** Account id → name, from the broker's hint: the members, the bot and the admin. */
    val names: Map<String, String> = emptyMap(),
    /** Accounts the document names that the broker no longer has (deleted): out of the members. */
    val gone: Set<String> = emptySet(),
    /** Members the server admin switched off: no copy goes to them (the broker would refuse it). */
    val frozen: Set<String> = emptySet(),
    /** Rule 3 (docs/group-chats.md §4.1): another admin than the server's pinned one manages it; nothing goes until Accept Admin. */
    val foreignAdmin: Boolean = false,
    /** This account left it by its own statement: the chat is gone from this device. */
    val left: Boolean = false
) {
    val groupId: String get() = document.groupId
    val title: String get() = document.title
    val archived: Boolean get() = document.archived
    val adminAccountId: String get() = document.adminAccountId
    val botAccountId: String? get() = document.botAccountId?.takeIf(String::isNotEmpty)

    /** Whether this account may write here: a member, of a group that is not archived, under an admin it accepted. */
    val writable: Boolean get() = member && !left && !archived && !foreignAdmin

    fun name(accountId: String): String = names[accountId] ?: taoShortAccount(accountId)

    fun toJson(): JSONObject = JSONObject()
        .put("document", document.toJson())
        .put("after_sequence", afterSequence)
        .put("member", member)
        .put("leaves", JSONArray(leaves.map { it.toJson() }))
        .put("revisions", JSONArray(revisions.map { it.document.toJson().put("after_sequence", it.afterSequence) }))
        .put("leave_records", JSONArray(leaveRecords.map { it.statement.toJson().put("after_sequence", it.afterSequence) }))
        .put("names", JSONObject(names))
        .put("gone", JSONArray(gone.sorted()))
        .put("frozen", JSONArray(frozen.sorted()))
        .put("foreign_admin", foreignAdmin)
        .put("left", left)

    companion object {
        fun fromJson(json: JSONObject): TaoGroupRecord? {
            val document = taoGroupDocument(json.optJSONObject("document")) ?: return null
            val chain = TaoGroupChain.fromJson(JSONObject().put("revisions", json.optJSONArray("revisions") ?: JSONArray())
                .put("leaves", json.optJSONArray("leave_records") ?: JSONArray()), document.groupId)
            val leaves = json.optJSONArray("leaves") ?: JSONArray()
            val names = json.optJSONObject("names") ?: JSONObject()
            fun set(key: String) = (json.optJSONArray(key) ?: JSONArray()).let { array -> (0 until array.length()).mapNotNullTo(HashSet()) { array.opt(it) as? String } }
            return TaoGroupRecord(document, json.optLong("after_sequence"), json.optBoolean("member"),
                (0 until leaves.length()).mapNotNull { taoGroupLeave(leaves.optJSONObject(it), document.groupId) },
                chain.revisions, chain.leaves,
                names.keys().asSequence().associateWith { names.optString(it) },
                set("gone"), set("frozen"), json.optBoolean("foreign_admin"), json.optBoolean("left"))
        }
    }
}

/** What the account keeps about groups beside each group: the server admin it pinned (rule 3), its groups revision, its role, the admin's keys. */
internal data class TaoGroupMeta(
    val serverAdmin: String? = null,
    val revision: Long = 0L,
    val manager: Boolean = false,
    val admin: TaoGroupMember? = null,
    /** docs/client.md "We's signed member list": the We document checked and applied here. */
    val weDocument: GroupDocument? = null,
    /** docs/protocol.md "Handing over to a new admin": earlier server admins the pin moved from by a hand-over; their groups are no other admin's. */
    val formerServerAdmins: Set<String> = emptySet(),
    /** The signed lists of We checked up to [weDocument], each with its `after_sequence` (`GET /v1/we/revisions`). */
    val weRevisions: List<GroupRevisionRecord> = emptyList(),
    /** The server admin `GET /v1/we` named: We is frozen while another admin signed its list. */
    val weServerAdmin: String? = null,
    /** The groups `GET /v1/groups` says this account still has to hand over. */
    val handOver: List<String> = emptyList()
) {
    /** The pin passed to the decision for a document of `admin`: an earlier admin's own document is judged as the pinned one's. */
    fun pinFor(admin: String): String? = if (admin in formerServerAdmins) admin else serverAdmin

    /** The pinned server admin, one it moved from by a hand-over, or anyone before there is a pin. */
    fun knows(admin: String): Boolean = serverAdmin == null || serverAdmin == admin || admin in formerServerAdmins

    /** The pin moved along the hand-overs of a checked chain: a hand-over from the pinned admin pins the new one. */
    fun following(revisions: List<GroupRevisionRecord>): TaoGroupMeta {
        var pin = serverAdmin
        val former = formerServerAdmins.toMutableSet()
        revisions.sortedBy { it.document.revision }.zipWithNext().forEach { (before, after) ->
            if (after.document.revision == before.document.revision + 1 && after.document.adminAccountId != before.document.adminAccountId &&
                pin == before.document.adminAccountId) {
                former += before.document.adminAccountId
                pin = after.document.adminAccountId
                former -= after.document.adminAccountId
            }
        }
        return copy(serverAdmin = pin, formerServerAdmins = former)
    }

    /** We is frozen: the server admin `GET /v1/we` names did not sign the applied list. */
    val weFrozen: Boolean get() = weServerAdmin != null && weDocument != null && weDocument.adminAccountId != weServerAdmin

    fun toJson(): JSONObject = JSONObject().put("server_admin", serverAdmin ?: JSONObject.NULL).put("revision", revision).put("manager", manager)
        .put("admin", admin?.toJson() ?: JSONObject.NULL).put("we_document", weDocument?.toJson() ?: JSONObject.NULL)
        .put("former_server_admins", JSONArray(formerServerAdmins.sorted()))
        .put("we_revisions", JSONArray(weRevisions.map { it.document.toJson().put("after_sequence", it.afterSequence) }))
        .put("we_server_admin", weServerAdmin ?: JSONObject.NULL)
        .put("hand_over", JSONArray(handOver))

    companion object {
        fun fromJson(json: JSONObject?): TaoGroupMeta = if (json == null) TaoGroupMeta() else TaoGroupMeta(
            json.text("server_admin"), json.optLong("revision"), json.optBoolean("manager"), TaoGroupMember.fromJson(json.optJSONObject("admin")),
            taoGroupDocument(json.optJSONObject("we_document"))?.takeIf { it.groupId == TaoWe.CHAT_ID },
            json.texts("former_server_admins").toSet(),
            TaoGroupChain.fromJson(JSONObject().put("revisions", json.optJSONArray("we_revisions") ?: JSONArray()), TaoWe.CHAT_ID).revisions,
            json.text("we_server_admin"),
            json.texts("hand_over"))
    }
}

/** What changed in the [TaoGroupBook] since the store last heard. */
internal data class TaoGroupChanges(
    val groups: List<TaoGroupRecord> = emptyList(),
    val removedGroups: List<String> = emptyList(),
    val pins: List<TaoContact> = emptyList(),
    val meta: TaoGroupMeta? = null,
    /** The held copies and the lines for copies not shown, all of them as they are now. */
    val shared: TaoSharedHold? = null
) {
    val isEmpty: Boolean get() = groups.isEmpty() && removedGroups.isEmpty() && pins.isEmpty() && meta == null && shared == null
}

/**
 * Every group this account knows and the keys of their members (docs/group-chats.md §4.2), on the
 * engine thread like the chats. A member's keys are pinned like a contact's, and a contact's pin is
 * the member's: [keysOf] asks the contacts first.
 */
internal class TaoGroupBook(private val ownAccountId: String, val core: TaoGroupCore = TaoGroupCore.Native) {
    private val records = LinkedHashMap<String, TaoGroupRecord>()
    private val pins = HashMap<String, TaoContact>()
    var meta: TaoGroupMeta = TaoGroupMeta()
        private set
    private val changedGroups = LinkedHashSet<String>()
    private val removedGroups = LinkedHashSet<String>()
    private val changedPins = LinkedHashSet<String>()
    private var metaChanged = false
    /** The copies held for a member list not applied yet and the lines for copies not shown (docs/protocol.md). */
    var shared: TaoSharedHold = TaoSharedHold()
        private set
    private var sharedChanged = false

    fun load(groups: List<TaoGroupRecord>, pins: List<TaoContact>, meta: TaoGroupMeta, shared: TaoSharedHold = TaoSharedHold()) {
        groups.forEach { records[it.groupId] = it }
        pins.forEach { this.pins[it.accountId] = it }
        this.meta = meta
        this.shared = shared
    }

    fun setShared(next: TaoSharedHold) {
        if (next == shared) return
        shared = next
        sharedChanged = true
    }

    val all: List<TaoGroupRecord> get() = records.values.toList()

    fun record(groupId: String): TaoGroupRecord? = records[groupId]

    fun put(record: TaoGroupRecord) {
        if (records[record.groupId] == record) return
        records[record.groupId] = record
        changedGroups += record.groupId
        removedGroups -= record.groupId
    }

    fun remove(groupId: String) {
        if (records.remove(groupId) == null) return
        changedGroups -= groupId
        removedGroups += groupId
    }

    fun setMeta(next: TaoGroupMeta) {
        if (next == meta) return
        meta = next
        metaChanged = true
    }

    /** A member's pin outside the contacts. */
    fun pin(accountId: String): TaoContact? = pins[accountId]

    fun putPin(pin: TaoContact) {
        if (pins[pin.accountId] == pin) return
        pins[pin.accountId] = pin
        changedPins += pin.accountId
    }

    /** The members whose pinned keys wait for Accept New Key, by group: their copies are held (docs/group-chats.md §4.2). */
    fun pendingPins(): List<TaoContact> = pins.values.filter { it.pendingKeys != null }

    /** The effective membership of a group's latest revision (docs/protocol.md "The group document"). */
    fun membership(record: TaoGroupRecord): GroupMembership = core.membership(record.document, record.leaves, record.gone.toList())

    /**
     * docs/group-chats.md §4.3: whether `accountId` was a member when the broker stored its copy at
     * `serverSequence` (one without a sequence is judged by now). A group with no chain here goes by
     * its latest document alone.
     */
    fun authorWasMember(groupId: String, accountId: String, serverSequence: Long?): Boolean {
        val record = records[groupId] ?: return false
        val revisions = record.revisions.ifEmpty { listOf(GroupRevisionRecord(record.document, record.afterSequence)) }
        return core.memberAt(accountId, serverSequence ?: Long.MAX_VALUE, revisions, record.leaveRecords)
    }

    /**
     * docs/client.md "We's signed member list": whether the author of a We copy stored at `serverSequence`
     * was in We by the lists this device checked. With none, the broker's word stands; a copy older than
     * every list held, when those do not reach back to the first, is not judged.
     */
    fun weAuthorWasMember(accountId: String, serverSequence: Long?): Boolean {
        val revisions = meta.weRevisions
        val oldest = revisions.minByOrNull { it.document.revision } ?: return true
        val sequence = serverSequence ?: Long.MAX_VALUE
        if (oldest.document.revision > 1 && sequence <= oldest.afterSequence) return true
        return core.weMemberAt(accountId, sequence, revisions)
    }

    /**
     * docs/protocol.md "The chat's revision in a payload": the verdict on a copy `author` wrote in a group or We that
     * names `named`, against the group's checked chain and its leaves, or We's signed lists (no leaves); null for a group
     * this device has no record of. With no list held there is nothing to judge against: a copy naming one waits, one
     * naming none goes by the old rule — the core's first rule, answered here without it.
     */
    fun chatRevisionVerdict(chatId: String, author: String, named: ChatRevision?, sentAt: Long): ChatRevisionVerdict? {
        val revisions: List<GroupRevisionRecord>
        val leaves: List<GroupLeaveRecord>
        if (chatId == TaoWe.CHAT_ID) {
            revisions = meta.weRevisions.ifEmpty { listOfNotNull(meta.weDocument?.let { GroupRevisionRecord(it, 0) }) }
            leaves = emptyList()
        } else {
            val record = records[chatId] ?: return null
            revisions = record.revisions.ifEmpty { listOf(GroupRevisionRecord(record.document, record.afterSequence)) }
            leaves = record.leaveRecords
        }
        if (revisions.isEmpty()) return if (named != null) ChatRevisionVerdict.HOLD else ChatRevisionVerdict.LEGACY
        return core.chatRevisionVerdict(author, named, revisions, leaves, sentAt, TAO_CHAT_REVISION_REQUIRED_FROM_MS)
    }

    /** What a group payload sealed now names (docs/protocol.md "The chat's revision in a payload"): the group's applied document. */
    fun chatRevision(groupId: String): ChatRevision? = records[groupId]?.document?.let { ChatRevision(it.revision, core.documentHash(it)) }

    /** The same for We: its applied signed list, none before the first. */
    fun weChatRevision(): ChatRevision? = meta.weDocument?.let { ChatRevision(it.revision, core.documentHash(it)) }

    fun drain(): TaoGroupChanges {
        val changes = TaoGroupChanges(
            groups = changedGroups.mapNotNull(records::get),
            removedGroups = removedGroups.toList(),
            pins = changedPins.mapNotNull(pins::get),
            meta = meta.takeIf { metaChanged },
            shared = shared.takeIf { sharedChanged }
        )
        changedGroups.clear(); removedGroups.clear(); changedPins.clear(); metaChanged = false; sharedChanged = false
        return changes
    }

    fun clear() {
        records.keys.forEach { removedGroups += it }
        records.clear()
    }
}

// MARK: What the screens draw (docs/group-chats.md §6.3, §6.4)

/** One member of a group as Group Info lists it: the bot first, then the people by name. */
internal data class TaoGroupMemberView(
    val accountId: String,
    val name: String,
    val isBot: Boolean,
    val isSelf: Boolean,
    /** Its key changed and waits for Accept New Key: its copies are held. */
    val keyChanged: Boolean,
    val verified: Boolean,
    /** When the person marked its safety code verified (ms), for the card's "Verified …" line. */
    val verifiedAt: Long? = null,
    /** A contact too: its card offers Message. */
    val isContact: Boolean,
    val frozen: Boolean
)

/** A group as the screens draw it. */
internal data class TaoGroupView(
    val groupId: String,
    val title: String,
    val archived: Boolean,
    /** This account is in it now (not left, not removed). */
    val member: Boolean,
    val writable: Boolean,
    /** Rule 3: another admin than the server's pinned one manages it; the banner asks to Accept Admin. */
    val foreignAdmin: Boolean,
    val adminAccountId: String,
    val adminName: String,
    /** The admin of this account's other groups, when it is not this one's. */
    val pinnedAdminName: String?,
    val botAccountId: String?,
    val members: List<TaoGroupMemberView>,
    val revision: Long,
    /** This account is its admin and the server's: it may rename, change the members and archive it. */
    val manageable: Boolean,
    /** This account has its chat (it is or was in it). */
    val hasChat: Boolean,
    /** docs/protocol.md "Handing over to a new admin": the server's admin did not sign it; nobody changes it until its admin hands it over. */
    val frozen: Boolean = false,
    /** The server's admin now, for the frozen line. */
    val serverAdminName: String? = null
) {
    val people: Int get() = members.count { !it.isBot }
    /** Leave Group… is for the members; the group's own admin does not leave it (docs/group-chats.md §6.3). */
    val canLeave: Boolean get() = member && members.none { it.isSelf && it.accountId == adminAccountId }
    /** The members whose key changed, for the banner over the timeline. */
    val changedKeys: List<TaoGroupMemberView> get() = members.filter { it.keyChanged && !it.isSelf }
}

// MARK: Checking what the broker sent (docs/group-chats.md §4.1)

/** The keys a document or statement is checked with: the signer's signing key and its chain's JSON (empty for none). */
internal data class TaoSignerKey(val signingPublicKey: String, val chain: String = "")

/** What one group from the broker came to on this device, for the Activity log. */
internal sealed interface TaoGroupOutcome {
    /** Applied, or unchanged; `chain` the checked revisions whose hand-overs the server admin pin follows. */
    data class Applied(val record: TaoGroupRecord, val chain: List<GroupRevisionRecord> = emptyList()) : TaoGroupOutcome
    /** Not applied (`decision`): rules 1, 2 and 4. The record as it was stays. */
    data class Refused(val groupId: String, val decision: GroupDocumentDecision) : TaoGroupOutcome
}

/**
 * A group as the broker sent it, checked by the rules of docs/group-chats.md §4.1 and turned into what
 * this device keeps: the document by the shared code's decision against the one applied here and the
 * server admin pinned; the chain (when `chain` is given) revision by revision under the same admin's
 * key, each leave under its leaver's; the leaves against the latest revision likewise. `keyOf` gives a
 * signer's key — the broker's hint, which the checks bind to the account id (or its chain), so it
 * cannot be another's. Pure: the caller stores the result.
 */
internal fun taoCheckGroup(
    core: TaoGroupCore,
    ownAccountId: String,
    wire: TaoGroupWire,
    chain: TaoGroupChain?,
    applied: TaoGroupRecord?,
    serverAdmin: String?,
    /** The pins as this device holds them (the earlier admins a hand-over moved the pin from); null: only `serverAdmin`. */
    meta: TaoGroupMeta? = null,
    keyOf: (String) -> TaoSignerKey?
): TaoGroupOutcome {
    val document = wire.document
    val adminKey = keyOf(document.adminAccountId) ?: return TaoGroupOutcome.Refused(wire.groupId, GroupDocumentDecision.INVALID)
    val previousKey = applied?.document?.adminAccountId?.takeIf { it != document.adminAccountId }?.let(keyOf)
    // A group this device has but refused before (a foreign admin waiting for Accept Admin) is judged against what it holds.
    val decision = core.decision(document, adminKey.signingPublicKey, adminKey.chain, applied?.document, serverAdmin,
        previousKey?.signingPublicKey, previousKey?.chain.orEmpty())
    // docs/protocol.md "Handing over to a new admin": a document of another admin than the applied one's — or one its previous admin
    // signed — holds only by its hand-over, which the chain proves for a device that did not see it come.
    val proven = when (decision) {
        GroupDocumentDecision.HAND_OVER -> true
        GroupDocumentDecision.OTHER_GROUP_ADMIN, GroupDocumentDecision.INVALID ->
            chain != null && taoChainProves(core, wire.groupId, document, chain.revisions, applied?.document, keyOf)
        else -> false
    }
    // Rule 3 after the chain's hand-overs: an admin the pinned one handed over to is no other admin.
    fun knownAdmin(admin: String): Boolean {
        val pins = (meta ?: TaoGroupMeta(serverAdmin = serverAdmin)).let { pins ->
            if (pins.serverAdmin == null) pins else pins.following(chain?.let { taoCheckedChain(core, wire.groupId, document, it.revisions, keyOf) }.orEmpty())
        }
        return pins.knows(admin)
    }
    val foreign = when {
        proven -> if (applied != null) applied.foreignAdmin && !knownAdmin(document.adminAccountId) else !knownAdmin(document.adminAccountId)
        decision == GroupDocumentDecision.APPLY || decision == GroupDocumentDecision.SAME -> applied?.foreignAdmin ?: false
        decision == GroupDocumentDecision.FOREIGN_ADMIN -> true
        else -> return TaoGroupOutcome.Refused(wire.groupId, decision)
    }
    // docs/protocol.md "Retired keys": a leave applied here before stays without a check — its leaver may have reissued
    // its keys since; a new one holds only under the leaver's current key.
    val storedLeaves = applied?.leaves.orEmpty().toHashSet().apply { applied?.leaveRecords?.forEach { add(it.statement) } }
    fun leaveHolds(leave: GroupLeave): Boolean {
        if (leave in storedLeaves) return true
        val key = keyOf(leave.accountId) ?: return false
        return core.verifyLeaveCurrent(wire.groupId, leave, key.signingPublicKey, key.chain)
    }
    val leaves = wire.leaves.filter { it.revision == document.revision && it.groupId == wire.groupId && leaveHolds(it) }
    // The chain: each revision the same admin signed, each leave its leaver's; the latest revision closes it.
    val revisions: List<GroupRevisionRecord>
    val leaveRecords: List<GroupLeaveRecord>
    if (chain != null) {
        revisions = (taoCheckedChain(core, wire.groupId, document, chain.revisions, keyOf) + applied?.revisions.orEmpty())
            .distinctBy { it.document.revision }.sortedBy { it.document.revision }
        leaveRecords = (chain.leaves.filter { it.statement.groupId == wire.groupId && leaveHolds(it.statement) } + applied?.leaveRecords.orEmpty())
            .distinctBy { it.statement.accountId to it.statement.revision }.sortedBy { it.afterSequence }
    } else {
        revisions = applied?.revisions.orEmpty()
        leaveRecords = applied?.leaveRecords.orEmpty()
    }
    val withLatest = if (revisions.any { it.document.revision == document.revision }) revisions
        else (revisions + GroupRevisionRecord(document, wire.afterSequence)).sortedBy { it.document.revision }
    val named = wire.members.associateBy { it.accountId }
    val gone = (document.members + listOfNotNull(document.botAccountId)).filterTo(HashSet()) { it !in named }
    // Left by its own statement (against this revision, or the one before the revision that let it go): the chat goes.
    val ownLeft = leaves.any { it.accountId == ownAccountId } ||
        (!wire.member && ownAccountId !in document.members && leaveRecords.any { it.statement.accountId == ownAccountId })
    return TaoGroupOutcome.Applied(TaoGroupRecord(
        document = document,
        afterSequence = wire.afterSequence,
        member = wire.member,
        leaves = leaves,
        revisions = withLatest,
        leaveRecords = leaveRecords,
        names = (applied?.names.orEmpty() + wire.members.mapNotNull { member -> member.displayName?.let { member.accountId to it } }),
        gone = gone,
        frozen = wire.members.filter { it.frozen }.mapTo(HashSet()) { it.accountId },
        foreignAdmin = foreign,
        // A leave stays a leave (the admin's own goes by a revision without it) until a revision lists this account again.
        left = ownLeft || (applied?.left == true && !wire.member)
    ), withLatest)
}

/**
 * The revisions of a chain that hold, up to `target` (docs/protocol.md "Handing over to a new admin"): walking back from it, each
 * one its own admin signed, and another admin's only right before its hand-over, which that admin signed; `target` is always in.
 */
internal fun taoCheckedChain(
    core: TaoGroupCore,
    groupId: String,
    target: GroupDocument,
    revisions: List<GroupRevisionRecord>,
    keyOf: (String) -> TaoSignerKey?
): List<GroupRevisionRecord> {
    val byNumber = revisions.filter { it.document.groupId == groupId && it.document.revision <= target.revision }
        .associateBy { it.document.revision }.toMutableMap()
    val targetHash = core.documentHash(target)
    if (byNumber[target.revision]?.let { core.documentHash(it.document) } != targetHash) {
        byNumber[target.revision] = GroupRevisionRecord(target, byNumber[target.revision]?.afterSequence ?: 0L)
    }
    val kept = mutableListOf<GroupRevisionRecord>()
    for (number in byNumber.keys.sortedDescending()) {
        val record = byNumber.getValue(number)
        val later = kept.lastOrNull()?.document
        val holds = when {
            later == null -> true
            later.adminAccountId == record.document.adminAccountId -> {
                val key = keyOf(record.document.adminAccountId)
                (later.revision != number + 1 || later.previous == core.documentHash(record.document)) &&
                    key != null && core.verifyDocument(record.document, key.signingPublicKey, key.chain)
            }
            // Another admin: only the revision the later one hands over, under this revision's admin's key.
            else -> core.isHandOver(later, record.document) && keyOf(record.document.adminAccountId)?.let { key ->
                core.verifyHandOver(later, record.document, key.signingPublicKey, key.chain) &&
                    core.verifyDocument(record.document, key.signingPublicKey, key.chain)
            } == true
        }
        if (holds) kept += record
    }
    return kept.asReversed()
}

/**
 * Whether a chain proves `target`, which the device could not check alone (a hand-over, or the revisions after one): the checked
 * chain reaches the revision before it — and the one applied here, when there is one. The chain's older revisions are checked
 * as history (any key of the admin's chain, before its retirement); `target`, the latest, by the strict decision against the
 * revision before it — under its signer's current key (docs/protocol.md "Retired keys").
 */
internal fun taoChainProves(
    core: TaoGroupCore,
    groupId: String,
    target: GroupDocument,
    revisions: List<GroupRevisionRecord>,
    applied: GroupDocument?,
    keyOf: (String) -> TaoSignerKey?
): Boolean {
    val checked = taoCheckedChain(core, groupId, target, revisions, keyOf)
    val before = checked.firstOrNull { it.document.revision == target.revision - 1 }?.document ?: return false
    val targetHolds = if (before.adminAccountId != target.adminAccountId) {
        // A hand-over is the previous admin's signature: the new admin's key is not asked for.
        val previous = keyOf(before.adminAccountId)
        val admin = keyOf(target.adminAccountId)
        previous != null && core.decision(target, admin?.signingPublicKey.orEmpty(), admin?.chain.orEmpty(), before, null,
            previous.signingPublicKey, previous.chain) == GroupDocumentDecision.HAND_OVER
    } else {
        keyOf(target.adminAccountId)?.let { core.decision(target, it.signingPublicKey, it.chain, before, null) } == GroupDocumentDecision.APPLY
    }
    return targetHolds && (applied == null || checked.any { core.documentHash(it.document) == core.documentHash(applied) })
}

/**
 * The groups of `GET /v1/groups` checked (`check` applies what holds and returns what it refused), and those
 * refused as not verifying checked once more after a fresh lookup of their admins (`lookUp` asks the broker
 * and keeps the key for `check`; false when it could not): an admin may have reissued its keys, or the broker
 * did not name it (docs/group-chats.md §6.9). This account's own groups are never looked up.
 */
internal suspend fun taoCheckGroupsWithLookup(
    wires: List<TaoGroupWire>,
    ownAccountId: String,
    check: suspend (List<TaoGroupWire>) -> List<Pair<TaoGroupWire, GroupDocumentDecision>>,
    lookUp: suspend (String) -> Boolean
): List<Pair<TaoGroupWire, GroupDocumentDecision>> {
    val refused = check(wires)
    val doubtful = refused.filter { it.second == GroupDocumentDecision.INVALID }.map { it.first }
    val refreshed = HashSet<String>()
    for (admin in doubtful.mapTo(LinkedHashSet()) { it.document.adminAccountId }) {
        if (admin != ownAccountId && lookUp(admin)) refreshed += admin
    }
    val again = doubtful.filter { it.document.adminAccountId in refreshed }
    if (again.isEmpty()) return refused
    return refused.filterNot { (wire, _) -> wire in again } + check(again)
}

/**
 * Whether a group's chain here must be read again (`GET …/revisions`): a group seen for the first time,
 * a new revision, or leaves this device has no `after_sequence` for.
 */
internal fun taoGroupNeedsChain(wire: TaoGroupWire, applied: TaoGroupRecord?): Boolean {
    applied ?: return true
    if (applied.document != wire.document) return true
    val known = applied.leaveRecords.mapTo(HashSet()) { it.statement.accountId to it.statement.revision }
    return wire.leaves.any { (it.accountId to it.revision) !in known }
}

// MARK: Sending (docs/group-chats.md §6.2, §7.1)

/**
 * Who a group message still owes a copy after the broker named `missing` people and the group was read
 * and checked again (docs/group-chats.md §6.2): only people the checked document lists — never the
 * broker's word alone, never the bot — that none of the copies went to.
 */
internal fun taoGroupOwed(missing: Set<String>, membership: GroupMembership, sentTo: Set<String>): List<String> =
    missing.filter { it in membership.members && it !in sentTo && it != membership.botAccountId }.sorted()

/** A message of the group as the sender's device holds it, as the shared code wants it. */
internal fun TaoMessage.groupRef(ownAccountId: String): GroupMessageRef =
    GroupMessageRef(if (outgoing) ownAccountId else authorId ?: contactId, addressedTo)

/**
 * The history package of a message addressed to the bot (docs/group-chats.md §7.1): the group's
 * messages before it, in their current form, as the shared code picks them.
 */
internal fun taoGroupBotHistory(core: TaoGroupCore, ownAccountId: String, messages: List<TaoMessage>, bot: String?): JSONArray {
    val timeline = messages.filter { it.status != "failed" }.map { message ->
        GroupTimelineItem(GroupHistoryEntry(
            message.messageId, if (message.outgoing) ownAccountId else message.authorId ?: message.contactId, taoTimestampMillis(message.sentAt),
            message.location?.let { "" } ?: message.text, message.threadRootId,
            message.attachments.filter { it.blob != null }.takeIf { it.isNotEmpty() }?.let { TaoAttachment.encode(it).toString() }
        ), message.addressedTo, deleted = false)
    }
    return JSONArray(core.botHistory(timeline, bot).map { entry ->
        JSONObject().put("client_message_id", entry.clientMessageId).put("author_account_id", entry.authorAccountId).put("sent_at", entry.sentAt)
            .put("text", entry.text)
            .apply {
                entry.threadRootId?.let { put("thread_root_id", it) }
                entry.attachmentsJson?.let { put("attachments", JSONArray(it)) }
            }
    })
}

/**
 * The accounts a composer's text addresses (docs/group-chats.md §5.4, rule 1): every member, the bot
 * first, whose `@Name` token the text still holds — what the `@` suggestion put there, or the same
 * typed by hand.
 */
internal fun taoGroupMentions(text: String, candidates: List<Pair<String, String>>): List<String> =
    candidates.filter { (_, name) -> name.isNotBlank() && taoHoldsMention(text, name) }.map { it.first }.distinct()

private fun taoHoldsMention(text: String, name: String): Boolean {
    val token = "@$name"
    var from = 0
    while (true) {
        val at = text.indexOf(token, from, ignoreCase = true)
        if (at < 0) return false
        val after = text.getOrNull(at + token.length)
        if (after == null || !after.isLetterOrDigit()) return true
        from = at + 1
    }
}

/** The `@` suggestion's query: the word being typed after an `@` at the end of `text`, or null when there is none. */
internal fun taoMentionQuery(text: String): String? {
    val at = text.lastIndexOf('@')
    if (at < 0 || (at > 0 && !text[at - 1].isWhitespace())) return null
    val query = text.substring(at + 1)
    return query.takeIf { it.length <= 40 && '\n' !in it }
}

/** The text after picking `name` in the `@` suggestion: the query replaced by the whole token and a space. */
internal fun taoInsertMention(text: String, name: String): String {
    val at = text.lastIndexOf('@')
    return (if (at < 0) "$text@" else text.substring(0, at + 1)) + name + " "
}

// MARK: System lines (docs/group-chats.md §6.2)

/** A change the admin signed or a member's leave, drawn in the timeline after the copies stored before it. */
internal data class TaoGroupEvent(val afterSequence: Long, val at: Long, val kind: Kind, val names: List<String> = emptyList(), val title: String? = null) {
    /**
     * HANDED_OVER names the new admin; FROZEN the server's admin, then the previous one (docs/protocol.md "Handing over to a new
     * admin"); WE_JOINED and WE_REMOVED are We's (docs/client.md "We's signed member list").
     */
    enum class Kind {
        CREATED, JOINED, REMOVED, LEFT, RENAMED, ARCHIVED, UNARCHIVED, HANDED_OVER, FROZEN, WE_JOINED, WE_REMOVED, WE_HANDED_OVER, WE_FROZEN,
        /** docs/protocol.md "The chat's revision in a payload" ([TaoSharedHold.events]): a message waits for the member list it names. */
        MESSAGE_WAITING,
        /** A held message dropped after a week: the member list it named never came. */
        MESSAGE_EXPIRED,
        /** A message from someone removed after they sent it, in a group and in We: `names` is its author. */
        MESSAGE_REMOVED_FROM_GROUP, MESSAGE_REMOVED_FROM_WE,
        /** A message without `chat_revision` after the date it became required: `names` is its author. */
        MESSAGE_OUTDATED
    }

    val key: String get() = "g-$kind-$afterSequence-${names.joinToString(",")}-$title"
}

/**
 * The system lines of a group, from the chain this device checked: each revision against the one
 * before it — created, who came, who went (those who left by their own statement are said once, by
 * their leave), the new title, archived and open again — and each leave, in order.
 */
internal fun taoGroupEvents(record: TaoGroupRecord, name: (String) -> String = record::name): List<TaoGroupEvent> {
    val events = mutableListOf<TaoGroupEvent>()
    val leftAt = record.leaveRecords.associate { (it.statement.accountId to it.statement.revision) to it }
    var previous: GroupDocument? = null
    for (revision in record.revisions.sortedBy { it.document.revision }) {
        val document = revision.document
        val at = revision.afterSequence
        val people = { doc: GroupDocument -> doc.members.toSet() + listOfNotNull(doc.botAccountId) }
        val before = previous
        if (before == null || document.revision == 1L) {
            events += TaoGroupEvent(at, document.issuedAt, if (document.revision == 1L) TaoGroupEvent.Kind.CREATED else TaoGroupEvent.Kind.JOINED,
                if (document.revision == 1L) emptyList() else people(document).map(name).sorted())
        } else {
            val came = people(document) - people(before)
            val went = (people(before) - people(document)).filter { (it to before.revision) !in leftAt }
            if (document.adminAccountId != before.adminAccountId) events += TaoGroupEvent(at, document.issuedAt, TaoGroupEvent.Kind.HANDED_OVER,
                listOf(name(document.adminAccountId)))
            if (came.isNotEmpty()) events += TaoGroupEvent(at, document.issuedAt, TaoGroupEvent.Kind.JOINED, came.map(name).sorted())
            if (went.isNotEmpty()) events += TaoGroupEvent(at, document.issuedAt, TaoGroupEvent.Kind.REMOVED, went.map(name).sorted())
            if (document.title != before.title) events += TaoGroupEvent(at, document.issuedAt, TaoGroupEvent.Kind.RENAMED, title = document.title)
            if (document.archived != before.archived) events += TaoGroupEvent(at, document.issuedAt,
                if (document.archived) TaoGroupEvent.Kind.ARCHIVED else TaoGroupEvent.Kind.UNARCHIVED)
        }
        previous = document
    }
    record.leaveRecords.forEach { events += TaoGroupEvent(it.afterSequence, it.statement.issuedAt, TaoGroupEvent.Kind.LEFT, listOf(name(it.statement.accountId))) }
    return events.sortedWith(compareBy<TaoGroupEvent> { it.afterSequence }.thenBy { it.at })
}

/** The line at the end of a frozen chat (docs/protocol.md "Handing over to a new admin"): the server's admin, then the previous one. */
internal fun taoFrozenEvent(we: Boolean, serverAdmin: String, previousAdmin: String): TaoGroupEvent =
    TaoGroupEvent(Long.MAX_VALUE, Long.MAX_VALUE, if (we) TaoGroupEvent.Kind.WE_FROZEN else TaoGroupEvent.Kind.FROZEN, listOf(serverAdmin, previousAdmin))

/**
 * We's lines from its signed lists (docs/client.md "We's signed member list"): who came in and who went at each revision after the
 * first, and a hand-over. The first list draws nothing: it signed a We that was already there.
 */
internal fun taoWeEvents(revisions: List<GroupRevisionRecord>, name: (String) -> String): List<TaoGroupEvent> =
    revisions.sortedBy { it.document.revision }.zipWithNext().filter { (before, after) -> after.document.revision == before.document.revision + 1 }
        .flatMap { (before, after) ->
            val document = after.document
            val came = document.members - before.document.members.toSet()
            val went = before.document.members - document.members.toSet()
            listOfNotNull(
                TaoGroupEvent(after.afterSequence, document.issuedAt, TaoGroupEvent.Kind.WE_HANDED_OVER, listOf(name(document.adminAccountId)))
                    .takeIf { document.adminAccountId != before.document.adminAccountId },
                TaoGroupEvent(after.afterSequence, document.issuedAt, TaoGroupEvent.Kind.WE_JOINED, came.map(name).sorted()).takeIf { came.isNotEmpty() },
                TaoGroupEvent(after.afterSequence, document.issuedAt, TaoGroupEvent.Kind.WE_REMOVED, went.map(name).sorted()).takeIf { went.isNotEmpty() }
            )
        }

// MARK: Handing over to a new admin (docs/protocol.md "Handing over to a new admin")

/** The previous admin's question before its device hands groups and We over: the server's admin now (with a short id) and what it gets. */
internal data class TaoHandOverQuestion(val newAdmin: String, val newAdminName: String?, val groups: List<String>, val titles: List<String>, val we: Boolean) {
    val id: String get() = "$newAdmin:${groups.joinToString(",")}:$we"

    /** "Nadia (a1b2c3…d4e5f6)". */
    fun adminLine(): String = newAdminName?.let { "$it (${taoShortAccount(newAdmin)})" } ?: taoShortAccount(newAdmin)

    /** We, then the groups' titles. */
    fun chats(): String = (listOfNotNull(TaoWe.NAME.takeIf { we }) + titles.map { "“$it”" }).joinToString(", ")
}

/**
 * The unsigned hand-over of a group (docs/protocol.md "Handing over to a new admin"): the next revision naming `newAdmin`, with its
 * effective members (those who left against it and deleted accounts out) and its bot unless gone; null when that makes no group
 * (nobody left in one that is not archived).
 */
internal fun taoGroupHandOver(core: TaoGroupCore, record: TaoGroupRecord, membership: GroupMembership, newAdmin: String,
                              now: Long = System.currentTimeMillis()): GroupDocument? {
    val current = record.document
    if (membership.members.isEmpty() && !current.archived) return null
    return current.copy(revision = current.revision + 1, previous = core.documentHash(current), adminAccountId = newAdmin,
        members = membership.members.sorted(), botAccountId = membership.botAccountId, issuedAt = maxOf(now, current.issuedAt + 1), signature = "")
}

/** The unsigned hand-over of We: its people, less those the broker no longer names when this account is in We. */
internal fun taoWeHandOver(core: TaoGroupCore, applied: GroupDocument, state: TaoWeState, newAdmin: String, now: Long = System.currentTimeMillis()): GroupDocument {
    val named = state.members.mapTo(HashSet()) { it.accountId }
    val members = if (state.member) applied.members.filter { it in named } else applied.members
    return applied.copy(revision = applied.revision + 1, previous = core.documentHash(applied), adminAccountId = newAdmin,
        members = members.sorted(), issuedAt = maxOf(now, applied.issuedAt + 1), signature = "")
}

// MARK: Retired keys (docs/protocol.md "Retired keys (December 2026)")

/** Whether `document` is signed by its admin's current key (`key`): the strict decision, as for a latest revision seen for the first time. */
internal fun taoUnderCurrentKey(core: TaoGroupCore, document: GroupDocument, key: TaoSignerKey): Boolean =
    core.decision(document, key.signingPublicKey, key.chain, null, null) == GroupDocumentDecision.APPLY

/**
 * A group this account signed again under its current key (docs/client.md "Retired keys"): the latest revision and the members
 * the next one keeps — those who left against it and deleted accounts out, as a hand-over's preparation; null when that leaves
 * no group (nobody in one that is not archived).
 */
internal fun taoGroupSignAgainMembers(record: TaoGroupRecord, membership: GroupMembership): Pair<GroupDocument, List<String>>? {
    if (membership.members.isEmpty() && !record.document.archived) return null
    return record.document to membership.members.filter { it in record.document.members }.sorted()
}

/** We signed again: its people, less those the broker no longer names when this account is in We ([taoWeHandOver]'s rule). */
internal fun taoWeSignAgainMembers(applied: GroupDocument, state: TaoWeState): List<String> {
    val named = state.members.mapTo(HashSet()) { it.accountId }
    return (if (state.member) applied.members.filter { it in named } else applied.members).sorted()
}

// MARK: The admin's side (docs/group-chats.md §6.4)

/**
 * The next revision of `current` with `change` applied, unsigned: `previous` the hash of `current`'s
 * canon, `revision` one up, `issued_at` now. The admin's identity signs it ([team.oranges.tao.core.TaoIdentity.signGroupDocument]).
 */
internal fun taoNextGroupRevision(core: TaoGroupCore, current: GroupDocument, now: Long = System.currentTimeMillis(),
                                  change: (GroupDocument) -> GroupDocument): GroupDocument =
    change(current.copy()).copy(groupId = current.groupId, revision = current.revision + 1, previous = core.documentHash(current),
        adminAccountId = current.adminAccountId, issuedAt = maxOf(now, current.issuedAt + 1), signature = "")

/**
 * The admin's client tidies a group (docs/group-chats.md §6.2): the members who left by statement
 * against its latest revision and the accounts the broker no longer has go in a revision of their
 * own. Null when there is nothing to tidy.
 */
internal fun taoGroupTidy(record: TaoGroupRecord): Set<String>? {
    val leavers = record.leaves.filter { it.revision == record.document.revision }.mapTo(HashSet()) { it.accountId }
    val gone = leavers + record.gone
    val listed = record.document.members.toSet() + listOfNotNull(record.botAccountId)
    return (gone intersect listed).takeIf { it.isNotEmpty() }
}

/** One person the admin may put in a group (`GET /v1/server-admin` `people`): its circle says whether it is a guest. */
internal data class TaoGroupCandidate(val accountId: String, val displayName: String, val outer: Boolean)

/** `GET /v1/server-admin`'s people: the server's own and its guests (circle `outer`), less the technical accounts. */
internal fun taoGroupCandidates(json: JSONObject): List<TaoGroupCandidate> {
    val people = json.optJSONArray("people") ?: JSONArray()
    return (0 until people.length()).mapNotNull { index ->
        val row = people.optJSONObject(index) ?: return@mapNotNull null
        val accountId = row.text("account_id")?.takeIf(String::isNotEmpty) ?: return@mapNotNull null
        // A technical account is nobody to put in a group (docs/client.md "Technical accounts").
        if (taoTechnicalRow(row)) return@mapNotNull null
        TaoGroupCandidate(accountId, row.text("display_name")?.trim()?.takeIf(String::isNotEmpty) ?: taoShortAccount(accountId), row.text("circle") == "outer")
    }
}

/** The group bot a broker offers the admin (`GET /v1/server-info` `group_bot`), or null. */
internal fun taoGroupBot(serverInfo: JSONObject): TaoGroupCandidate? {
    val bot = serverInfo.optJSONObject("group_bot") ?: return null
    val accountId = bot.text("account_id")?.takeIf(String::isNotEmpty) ?: return null
    return TaoGroupCandidate(accountId, bot.text("display_name")?.trim()?.takeIf(String::isNotEmpty) ?: taoShortAccount(accountId), outer = false)
}
