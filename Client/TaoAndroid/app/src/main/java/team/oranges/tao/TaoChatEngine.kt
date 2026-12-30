package team.oranges.tao

import team.oranges.tao.core.ChatRevisionVerdict

/**
 * The chats of one account and every rule of docs/client.md that decides what an envelope does to
 * them — the Kotlin port of the Apple clients' model (`TaoIOSModel`'s inbox poll, history replay and
 * `applyMessageUpdate`). Pure: no I/O and no Android, so all of it runs in JVM unit tests. The
 * repository persists what [drainChanges] reports and performs the [TaoIngestResult] effects.
 */
internal class TaoChatEngine(val ownAccountId: String, private val keyChains: TaoKeyChains = TaoKeyChains(), private val keyCheck: TaoKeyCheck = TaoKeyCheck.core(keyChains),
                             groupCore: TaoGroupCore = TaoGroupCore.Native) {
    /** The groups this account knows and their members' pinned keys (docs/group-chats.md §6.2), persisted with the chats. */
    val groups = TaoGroupBook(ownAccountId, groupCore)
    /** Contacts whose offered key was held aside, or whose keys were refused, since the last drain (docs/client.md "Key pinning"). */
    private val keyNotices = mutableListOf<TaoKeyNotice>()

    /**
     * docs/client.md "Key pinning and the safety code": the broker lists `key-bundle-v2`, so the first keys of an account
     * with no signed bundle are held ([TaoKeyPinning.Decision.Unsigned]). Set from `server-info`.
     */
    @Volatile var bundleRequired = false

    /** The words of a finished call from this side (docs/client.md "Calls"), in the person's language: the text its line in the chat has. */
    var callLine: (TaoCallRecord, Boolean) -> String = { record, _ -> record.fallbackText }

    /** Whether a message goes to the screen of the call that is on, in front of the person: then it is read, as in an open chat. */
    var isSeenInCall: (TaoMessage) -> Boolean = { false }

    /** docs/client.md "Delegated Self-Sync": the delegates this account granted, from its settings (`self_sync_delegate:<id>`). */
    @Volatile var selfSyncDelegates: Set<String> = emptySet()
    private val contactsById = LinkedHashMap<String, TaoContact>()
    private val messagesByContact = HashMap<String, MutableList<TaoMessage>>()
    private val unreadByContact = HashMap<String, Int>()
    /** The message each unread run started on: the band the chat shows when it is opened. */
    private val firstUnreadByContact = HashMap<String, String>()
    /** The band of a chat that was read with unread messages, until the chat is left. */
    private val bandByContact = HashMap<String, String>()
    /** When each pinned chat was pinned (docs/client-ui.md §7.2 G-04): local to this device, newest first in the list. */
    private val pinnedAtByContact = HashMap<String, Long>()
    private val typingSince = HashMap<String, Long>()
    /** Stream deltas already applied, by envelope id: a delta appends, so it must never apply twice. */
    private val appliedDeltas = HashSet<String>()
    /** Each chat in causal order, its roots and its threads: the chat list reads every chat on every publish. */
    private val orderedCache = HashMap<String, List<TaoMessage>>()
    private val rootsCache = HashMap<String, List<TaoMessage>>()
    private val threadsCache = HashMap<String, List<TaoThreadActivity>>()
    /**
     * The newest edit of each message, kept whether or not the message is here yet: history can
     * hold an edit whose original arrives later, and a replayed original must not bring back its
     * old text.
     */
    private val retainedEdits = HashMap<String, TaoRetainedEdit>()
    /** Replies that came into threads nobody was looking at, by chat and root `messageId` (docs/client-ui.md §4.7.6). */
    private val threadNoticesByContact = HashMap<String, MutableMap<String, TaoThreadNotice>>()
    /**
     * Every message deleted for both sides, by [TaoDeletion.key]: kept for good — a slow inbox or
     * history may still hold a copy of one, or a change to it, and nothing deleted comes back.
     */
    private val deleted = HashSet<String>()
    /** The same deletions by chat and id alone, whoever's: what a reply's root is checked against. */
    private val deletedIds = HashSet<String>()

    /**
     * Each chat's row of the broker's read state as last heard (docs/protocol.md "Read State"): how
     * far the account has read it on any device, and its Mark as Unread.
     */
    private val readMarks = HashMap<String, TaoReadMark>()
    /** The reads this device still owes the broker, by chat. Memory only: a lost one is owed again by the next read. */
    private val pendingReads = LinkedHashMap<String, TaoReadReport>()
    /** The broker's read-state revision this device applied last; 0 before any. */
    var readStateRevision: Long = 0L
        private set
    /** A read became owed since the repository last looked: it sends them shortly. */
    var readReportsDue: Boolean = false

    /** The chat on screen, and whether the app is in the foreground: together they silence unread. */
    var activeChatId: String? = null
    var isForeground: Boolean = false
    /** The thread open in the chat on screen, by its root's `messageId`: its replies raise no notice. */
    var activeThreadRootId: String? = null

    private val changedMessages = LinkedHashMap<String, TaoMessage>()
    private val changedContacts = LinkedHashSet<String>()
    private val removedContacts = LinkedHashSet<String>()
    private val changedChatStates = LinkedHashSet<String>()
    private val newDeltas = LinkedHashSet<String>()
    private val changedEdits = LinkedHashSet<String>()
    private val changedNotices = LinkedHashSet<String>()
    private val newTranscripts = mutableListOf<TaoTranscript>()
    private val removedMessages = LinkedHashMap<String, TaoMessage>()
    private val newDeletions = LinkedHashMap<String, TaoDeletion>()
    private val changedReadMarks = LinkedHashSet<String>()
    private var readRevisionChanged = false

    fun load(
        contacts: List<TaoContact>,
        messages: List<TaoMessage>,
        unread: Map<String, Int> = emptyMap(),
        firstUnread: Map<String, String> = emptyMap(),
        deltas: Collection<String> = emptyList(),
        edits: Collection<TaoRetainedEdit> = emptyList(),
        pinned: Map<String, Long> = emptyMap(),
        notices: Map<String, Map<String, TaoThreadNotice>> = emptyMap(),
        deletions: Collection<TaoDeletion> = emptyList(),
        readMarks: Map<String, TaoReadMark> = emptyMap(),
        readStateRevision: Long = 0L,
        groups: List<TaoGroupRecord> = emptyList(),
        memberPins: List<TaoContact> = emptyList(),
        groupMeta: TaoGroupMeta = TaoGroupMeta(),
        sharedHold: TaoSharedHold = TaoSharedHold()
    ) {
        this.groups.load(groups, memberPins, groupMeta, sharedHold)
        edits.forEach { retainedEdits[it.key] = it }
        this.readMarks.putAll(readMarks)
        if (readStateRevision > this.readStateRevision) this.readStateRevision = readStateRevision
        deletions.forEach { deleted += it.key; deletedIds += "${it.contactId}\n${it.messageId}" }
        contacts.forEach { contactsById[it.accountId] = it }
        messages.forEach { messagesByContact.getOrPut(it.contactId) { mutableListOf() }.add(it) }
        orderedCache.clear(); rootsCache.clear(); threadsCache.clear()
        unreadByContact.putAll(unread.filterValues { it > 0 })
        firstUnreadByContact.putAll(firstUnread)
        appliedDeltas.addAll(deltas)
        pinnedAtByContact.putAll(pinned)
        notices.forEach { (contactId, roots) -> if (roots.isNotEmpty()) threadNoticesByContact[contactId] = roots.toMutableMap() }
    }

    // MARK: Reading

    val contacts: List<TaoContact> get() = contactsById.values.toList()

    fun contact(accountId: String): TaoContact? = contactsById[accountId]

    /** The chat's own messages (thread replies live in their thread) in causal order. */
    fun messages(contactId: String): List<TaoMessage> =
        rootsCache.getOrPut(contactId) { allMessages(contactId).filter { it.threadRootId == null } }

    fun allMessages(contactId: String): List<TaoMessage> =
        orderedCache.getOrPut(contactId) { taoOrderMessages(messagesByContact[contactId].orEmpty()) }

    /** A thread: its root (by `messageId`), then the replies that name the root by either of its ids. */
    fun threadMessages(contactId: String, rootId: String): List<TaoMessage> {
        val root = message(contactId, rootId)?.takeIf { it.threadRootId == null } ?: return emptyList()
        return allMessages(contactId).filter { it.messageId == rootId || root.isThreadRootOf(it) }
    }

    /**
     * The chat's threads, the one answered last first: every root here with a reply, its newest reply
     * and its count. "Last" is the reply's place in the causal order, not its sender's clock; a reply
     * whose root is not here belongs to no thread.
     */
    private fun threads(contactId: String): List<TaoThreadActivity> = threadsCache.getOrPut(contactId) {
        val ordered = allMessages(contactId)
        // A root answers to its `messageId` and, after every root's own, to its transport id.
        val rootsByName = HashMap<String, TaoMessage>()
        val chatRoots = ordered.filter { it.threadRootId == null }
        chatRoots.forEach { rootsByName[it.messageId] = it }
        chatRoots.forEach { root -> root.transportMessageId?.let { rootsByName.putIfAbsent(it, root) } }
        val latest = HashMap<String, IndexedValue<TaoMessage>>()
        val counts = HashMap<String, Int>()
        ordered.forEachIndexed { index, message ->
            val root = message.threadRootId?.let(rootsByName::get) ?: return@forEachIndexed
            latest[root.messageId] = IndexedValue(index, message)
            counts[root.messageId] = (counts[root.messageId] ?: 0) + 1
        }
        chatRoots.mapNotNull { root -> latest[root.messageId]?.let { root to it } }
            .sortedByDescending { (_, reply) -> reply.index }
            .map { (root, reply) -> TaoThreadActivity(root, reply.value, counts.getValue(root.messageId)) }
    }

    /** The chat header's Threads list (docs/client-ui.md §4.7.2): the `limit` threads answered last. */
    fun recentThreads(contactId: String, limit: Int = 8): List<TaoThreadActivity> = threads(contactId).take(limit)

    /** Root `messageId` → its number of thread replies. */
    fun replyCounts(contactId: String): Map<String, Int> = threads(contactId).associate { it.root.messageId to it.replyCount }

    /** Root `messageId` → when its newest reply was sent, for the thread link's "N Replies · 14:10" (§4.8.10). */
    fun lastReplyTimes(contactId: String): Map<String, Long> = threads(contactId).associate { it.root.messageId to it.latestReply.sentAt }

    /**
     * The root a reply is in: the chat's message it names by `messageId`, else by transport id —
     * the order [threads] resolves names in. Null for a reply whose root is not here.
     */
    fun threadRoot(contactId: String, reply: TaoMessage): TaoMessage? {
        val named = reply.threadRootId ?: return null
        val list = messagesByContact[contactId] ?: return null
        return list.firstOrNull { it.threadRootId == null && it.messageId == named }
            ?: list.firstOrNull { it.threadRootId == null && it.transportMessageId == named }
    }

    /** The message a pin, a search result or a notification names — a root or a thread reply — when it is here. */
    fun locate(contactId: String, ref: TaoMessageRef): TaoMessage? = messagesByContact[contactId]?.firstOrNull(ref::matches)

    /**
     * The quote a reply shows (docs/client.md "Replies"), or null when it has none to show: the quoted
     * message when it is here, whether it was deleted here, and a `reply_to` that names a message of
     * another chat, or of a thread the reply is not in, ignored.
     */
    fun quote(reply: TaoMessage): TaoQuote? {
        val replyTo = reply.replyTo ?: return null
        val chat = reply.contactId
        return taoResolveQuote(reply, allMessages(chat), ownAccountId,
            deleted = { id -> isDeleted(chat, id, replyTo.authorAccountId) },
            inOtherChat = { id -> messagesByContact.any { (other, list) -> other != chat && list.any { it.messageId == id || it.transportMessageId == id } } },
            rootOf = { threadRoot(chat, it) },
            // Without the original, a name only for someone who is in this chat now.
            knownAuthor = { author ->
                when {
                    chat == TaoWe.CHAT_ID -> groups.weAuthorWasMember(author, null)
                    TaoGroups.isGroupId(chat) -> groups.authorWasMember(chat, author, null)
                    else -> author == chat
                }
            })
    }

    /** Whether this account asked `contactId` for a secret under `requestId` (docs/protocol.md "Secret Requests"). */
    fun issuedSecretRequest(contactId: String, requestId: String): Boolean =
        messagesByContact[contactId]?.any { it.outgoing && it.secretRequest?.requestId == requestId } == true

    fun everyMessage(): List<TaoMessage> = messagesByContact.values.flatten()

    fun message(contactId: String, messageId: String): TaoMessage? =
        messagesByContact[contactId]?.firstOrNull { it.messageId == messageId }

    fun lastMessage(contactId: String): TaoMessage? = messages(contactId).lastOrNull()

    fun unreadCount(contactId: String): Int = unreadByContact[contactId] ?: 0

    fun firstUnreadId(contactId: String): String? = firstUnreadByContact[contactId]

    fun unreadBand(contactId: String): String? = bandByContact[contactId]

    /**
     * Where the open chat draws its band, and whether the run it marks began with a thread reply
     * (docs/client-ui.md §4.7.6): a reply is not in the timeline, so the band goes above its root
     * and reads "New Replies in a Thread".
     */
    fun unreadBandAnchor(contactId: String): Pair<String, Boolean>? {
        val band = bandByContact[contactId] ?: return null
        val reply = message(contactId, band)?.takeIf { it.threadRootId != null } ?: return band to false
        return threadRoot(contactId, reply)?.let { it.messageId to true } ?: (band to false)
    }

    /** The banner's number (docs/client-ui.md §4.7.6): every noticed reply across the chat's threads. */
    fun threadNoticeCount(contactId: String): Int = threadNoticesByContact[contactId]?.values?.sumOf { it.count } ?: 0

    /** Root `messageId` → its noticed replies, for the accent dots of the thread link and the Threads button. */
    fun threadNotices(contactId: String): Map<String, Int> = threadNoticesByContact[contactId]?.mapValues { it.value.count }.orEmpty()

    fun replyCount(contactId: String, rootId: String): Int = replyCounts(contactId)[rootId] ?: 0

    fun isTyping(contactId: String): Boolean = typingSince.containsKey(contactId)

    val typingContactIds: Set<String> get() = typingSince.keys.toSet()

    fun isPinned(contactId: String): Boolean = pinnedAtByContact.containsKey(contactId)

    /** Whether `messageId` was deleted in this chat — in We and a group, a message of `authorId` (docs/protocol.md "Deleting Messages"). */
    fun isDeleted(contactId: String, messageId: String, authorId: String? = null): Boolean =
        TaoDeletion.key(contactId, messageId, authorId.takeIf { taoIsSharedChat(contactId) }) in deleted

    /**
     * Whether a reply to `rootId` comes too late: its root was deleted, and its thread with it. In We
     * a root still here was not its author's to lose, whoever named it.
     */
    private fun isDeletedRoot(contactId: String, rootId: String?): Boolean =
        rootId != null && "$contactId\n$rootId" in deletedIds &&
            messagesByContact[contactId].orEmpty().none { it.threadRootId == null && (it.messageId == rootId || it.transportMessageId == rootId) }

    /**
     * The chat list (docs/client-ui.md §4.3.1 "Order"): pinned chats, the one pinned last first;
     * then contacts with messages by last activity, newest first; then the rest by name. Saved
     * Messages has its own tab and is left out, as is a technical contact's chat without messages.
     */
    fun chatOrder(): List<TaoContact> {
        // docs/client.md "Technical accounts": such a chat is listed only while it holds a message.
        val (pinned, chats) = contactsById.values.filter { it.accountId != ownAccountId && taoChatListed(it, lastMessage(it.accountId) != null) }
            .partition { it.accountId in pinnedAtByContact }
        val active = chats.mapNotNull { contact -> lastMessage(contact.accountId)?.let { contact to taoTimestampMillis(it.sentAt) } }
            .sortedWith(compareByDescending<Pair<TaoContact, Long>> { it.second }.thenBy(String.CASE_INSENSITIVE_ORDER) { it.first.displayName })
            .map { it.first }
        val quiet = chats.filter { lastMessage(it.accountId) == null }.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.displayName })
        return pinned.sortedByDescending { pinnedAtByContact.getValue(it.accountId) } + active + quiet
    }

    // MARK: Contacts

    /**
     * The one write of a contact. Its keys go through the pin (docs/client.md "Key pinning and the safety
     * code"): a contact's first keys are kept, the same keys pass, a rotation the account signed is taken,
     * other keys are held aside with a notice, and keys that are not the account's are refused. False when
     * nothing was stored: a new contact whose keys are not its own.
     */
    fun upsertContact(offered: TaoContact): Boolean {
        val existing = contactsById[offered.accountId]
        // A write that names no sound (a contact bundle, an older broker) keeps the one known (docs/protocol.md "Notification sounds").
        val sounded = if (offered.notificationSound == null && existing?.notificationSound != null) offered.copy(notificationSound = existing.notificationSound) else offered
        // Refused keys keep the contact as it was; keys held aside for an account with no pin keep nothing.
        val contact = pinned(existing, sounded) ?: return existing != null
        if (contactsById[contact.accountId] == contact) return true
        contactsById[contact.accountId] = contact
        changedContacts += contact.accountId
        removedContacts -= contact.accountId
        return true
    }

    /**
     * The pin's decision on `offered` against `existing` (docs/client.md "Key pinning and the safety code"):
     * what to keep — the offer with the keys decided, or the pin with the offer held aside — or null when
     * nothing is kept (a refusal, or keys held aside for an account with no pin yet). Notices are noted.
     */
    private fun pinned(existing: TaoContact?, offered: TaoContact, now: Long = System.currentTimeMillis()): TaoContact? =
        when (val decision = TaoKeyPinning.decide(existing, offered, now = now, check = keyCheck, bundleRequired = bundleRequired,
            chained = keyChains.chain(offered.accountId) != null)) {
        is TaoKeyPinning.Decision.Apply -> {
            val rotated = existing != null && !taoSameKey(existing.encryptionPublicKey, decision.encryptionPublicKey)
            // docs/client.md "Key rotation": another signing key taken along the account's chain — the contact reissued
            // its keys. The verified mark goes (the person compares again) and the chat says so until dismissed.
            val reissued = existing != null && existing.pendingKeys?.unsigned != true && existing.signingPublicKey.isNotEmpty() &&
                !decision.signingPublicKey.isNullOrEmpty() && decision.signingPublicKey != existing.signingPublicKey
            offered.copy(
                signingPublicKey = decision.signingPublicKey ?: "",
                encryptionPublicKey = decision.encryptionPublicKey,
                keyBundle = decision.keyBundle,
                keysVerifiedAt = if (existing == null || rotated || reissued) null else existing.keysVerifiedAt,
                pendingKeys = existing?.pendingKeys?.takeUnless { rotated || taoSameKey(it.encryptionPublicKey, decision.encryptionPublicKey) },
                keysReissuedAt = if (reissued) now else existing?.keysReissuedAt
            )
        }
        is TaoKeyPinning.Decision.Hold -> if (existing == null) null else {
            if (existing.pendingKeys == null || !taoSameKey(existing.pendingKeys.encryptionPublicKey, decision.pending.encryptionPublicKey)) {
                keyNotices += TaoKeyNotice(offered.accountId, offered.displayName, refusedReason = null)
            }
            offered.copy(
                signingPublicKey = existing.signingPublicKey, encryptionPublicKey = existing.encryptionPublicKey,
                keyBundle = existing.keyBundle, keysVerifiedAt = existing.keysVerifiedAt, pendingKeys = decision.pending,
                keysReissuedAt = existing.keysReissuedAt
            )
        }
        is TaoKeyPinning.Decision.Unsigned -> {
            if (existing?.pendingKeys?.unsigned != true) {
                keyNotices += TaoKeyNotice(offered.accountId, offered.displayName, refusedReason = null, unsigned = true)
            }
            offered.copy(
                signingPublicKey = decision.signingPublicKey, encryptionPublicKey = decision.encryptionPublicKey,
                keyBundle = null, keysVerifiedAt = if (existing?.pendingKeys?.unsigned == true) existing?.keysVerifiedAt else null,
                pendingKeys = decision.pending, keysReissuedAt = existing?.keysReissuedAt
            )
        }
        is TaoKeyPinning.Decision.Refuse -> {
            keyNotices += TaoKeyNotice(offered.accountId, offered.displayName, refusedReason = decision.reason)
            null
        }
    }

    /**
     * A group member's keys from the broker's hint (docs/group-chats.md §4.2), pinned as a contact's are.
     * A member who is a contact has the contact's pin, which the roster keeps; anyone else gets a pin of
     * its own. False when nothing was kept.
     */
    fun pinMember(offered: TaoContact): Boolean {
        if (offered.accountId == ownAccountId) return false
        contactsById[offered.accountId]?.takeIf { it.kind == "person" || it.kind == "bot" }?.let { return true }
        val existing = groups.pin(offered.accountId)
        val pin = pinned(existing, offered.copy(kind = if (offered.isBot) "bot" else "person")) ?: return existing != null
        groups.putPin(pin.copy(displayName = offered.displayName))
        return true
    }

    /**
     * The keys a copy for `accountId` is sealed to and its signatures are checked with: a contact's pin,
     * else a group member's (docs/group-chats.md §4.2). Null for an account this device has no keys for.
     */
    fun keysOf(accountId: String): TaoContact? =
        contactsById[accountId]?.takeIf { it.kind == "person" || it.kind == "bot" } ?: groups.pin(accountId)

    /**
     * Whose sound a chat's notification knocks with (docs/protocol.md "Notification sounds"): a direct
     * chat's contact; in We and a group, the author of the newest message of `run` as this device knows
     * them — a contact or a group member's pin — or null when it does not.
     */
    fun notificationSender(contact: TaoContact, run: List<TaoMessage>): TaoContact? =
        if (taoIsSharedChat(contact.accountId)) run.lastOrNull()?.authorId?.let { keysOf(it) } else contact

    /**
     * What `contact`'s notification shows of its unread `run`. `names`: what the members of We and the
     * groups go by here; one without a name is its short account id, with the picture this device has.
     */
    fun chatNotification(contact: TaoContact, run: List<TaoMessage>, names: Map<String, String>, canReply: Boolean = false): TaoChatNotification {
        val authors = if (taoIsSharedChat(contact.accountId)) run.mapNotNullTo(LinkedHashSet()) { it.authorId } else emptySet()
        return TaoChatNotification(contact, run, notificationSender(contact, run), authors.associateWith { id ->
            (keysOf(id) ?: TaoContact(id, "", "", "", "person")).copy(displayName = names[id] ?: taoShortAccount(id))
        }, canReply)
    }

    /** **Accept new key** for a group member: its held keys replace its pin, as a contact's do. */
    fun acceptMemberKeys(accountId: String): TaoContact? {
        contactsById[accountId]?.takeIf { it.kind == "person" || it.kind == "bot" }?.let { return acceptPendingKeys(accountId) }
        val pin = groups.pin(accountId) ?: return null
        val pending = pin.pendingKeys ?: return null
        keyChains.acceptConflict(accountId, pending.signingPublicKey)
        val accepted = pin.copy(encryptionPublicKey = pending.encryptionPublicKey, signingPublicKey = pending.signingPublicKey ?: pin.signingPublicKey,
            keyBundle = pending.keyBundle, pendingKeys = null, keysVerifiedAt = null)
        groups.putPin(accepted)
        return accepted
    }

    /** **Mark as verified** for a group member, from its card; a contact's mark is its own. */
    fun setMemberVerified(accountId: String, verified: Boolean) {
        if (contactsById[accountId]?.let { it.kind == "person" || it.kind == "bot" } == true) return setKeysVerified(accountId, verified)
        val pin = groups.pin(accountId) ?: return
        groups.putPin(pin.copy(keysVerifiedAt = if (verified) System.currentTimeMillis() else null))
    }

    /** What the writes since the last call found about keys, for the notices; the list is cleared. */
    fun drainKeyNotices(): List<TaoKeyNotice> = keyNotices.toList().also { keyNotices.clear() }

    /** **Accept new key**: the held keys replace the pin; the verified mark goes with the old key. */
    fun acceptPendingKeys(accountId: String): TaoContact? {
        val contact = contactsById[accountId] ?: return null
        val pending = contact.pendingKeys ?: return null
        // docs/client.md "Retired keys": accepting a key a conflicting chain brought takes that chain.
        keyChains.acceptConflict(accountId, pending.signingPublicKey)
        val accepted = contact.copy(
            encryptionPublicKey = pending.encryptionPublicKey, signingPublicKey = pending.signingPublicKey ?: contact.signingPublicKey,
            keyBundle = pending.keyBundle, pendingKeys = null, keysVerifiedAt = null
        )
        contactsById[accountId] = accepted
        changedContacts += accountId
        return accepted
    }

    /** The chat's "reissued their keys" footnote, dismissed with OK (docs/client.md "Key rotation"). */
    fun dismissKeysReissued(accountId: String) {
        val contact = contactsById[accountId]?.takeIf { it.keysReissuedAt != null } ?: return
        contactsById[accountId] = contact.copy(keysReissuedAt = null)
        changedContacts += accountId
    }

    /** **Mark as verified** after comparing the safety code, or unmark; local to this phone. */
    fun setKeysVerified(accountId: String, verified: Boolean) {
        val contact = contactsById[accountId] ?: return
        contactsById[accountId] = contact.copy(keysVerifiedAt = if (verified) System.currentTimeMillis() else null)
        changedContacts += accountId
    }

    /**
     * The server roster (docs/protocol.md "Roster"): its contacts are added or refreshed — keeping a
     * picture or IAM state the roster does not carry — and the ones it lists as removed go, with
     * their chat, so a contact deleted on another device does not linger here.
     */
    fun applyRoster(roster: List<TaoContact>, removed: Set<String>) {
        for (remote in roster) {
            if (remote.accountId == ownAccountId) continue
            val known = contactsById[remote.accountId]
            // A roster entry with a still is the broker's word on the video too: absent there, it is gone.
            upsertContact(remote.copy(avatar = remote.avatar ?: known?.avatar, iamSent = known?.iamSent ?: false,
                avatarVideo = if (remote.avatar != null) remote.avatarVideo else known?.avatarVideo))
        }
        for (accountId in removed) {
            if (accountId == ownAccountId || contactsById.remove(accountId) == null) continue
            changedContacts -= accountId
            removedContacts += accountId
            messagesByContact.remove(accountId)
            invalidate(accountId)
            unreadByContact.remove(accountId)
            firstUnreadByContact.remove(accountId)
            pinnedAtByContact.remove(accountId)
            changedChatStates += accountId
            threadNoticesByContact.remove(accountId)
        }
    }

    /**
     * Whether this account is in We (docs/client.md "We"): a member has the chat; one that is no
     * longer keeps it while it holds messages, read-only, and an empty one goes.
     */
    fun applyWeMembership(member: Boolean) {
        val known = contactsById.containsKey(TaoWe.CHAT_ID)
        if (member) { if (!known) upsertContact(TaoWe.contact()) }
        else if (known && messagesByContact[TaoWe.CHAT_ID].isNullOrEmpty()) applyRoster(emptyList(), setOf(TaoWe.CHAT_ID))
        // We's list was read again: the copies held for one judged anew.
        releaseHeld()
    }

    /**
     * The group chats (docs/client.md "Groups"): a group this account is in, or was in until the admin
     * removed it, has its chat — named by its title, read-only once out of it or archived; one it left
     * by its own statement has none, on this device or any other of the account's. A group the
     * admin only manages from outside has no chat.
     */
    fun applyGroupChats() {
        for (record in groups.all) {
            val id = record.groupId
            val known = contactsById[id]
            val wasMember = record.member || record.revisions.any { ownAccountId in it.document.members } || ownAccountId in record.document.members
            when {
                record.left || !wasMember -> if (known != null) applyRoster(emptyList(), setOf(id))
                known == null || known.displayName != record.title -> upsertContact(TaoGroups.contact(id, record.title))
            }
        }
        // The groups were read again: the copies held for a revision judged anew.
        releaseHeld()
    }

    fun markIamSent(accountId: String) {
        contactsById[accountId]?.let { upsertContact(it.copy(iamSent = true)) }
    }

    // MARK: Envelopes

    /** The chat an envelope belongs to, or null when it touches none (receipts of our own, file grants…). */
    fun chatFor(envelope: RemoteEnvelope, payload: TaoPayload): String? {
        when (TaoWe.route(envelope.chatId, payload)) {
            TaoWe.Route.WE -> return TaoWe.CHAT_ID
            // A group this device has a chat for; an unknown one the repository reads the groups for first.
            TaoWe.Route.GROUP -> return envelope.chatId?.takeIf { contactsById.containsKey(it) && groups.record(it)?.left == false }
            TaoWe.Route.DROP -> return null
            TaoWe.Route.DIRECT -> Unit
        }
        val isSelfSync = envelope.isSelfSync()
        return when (payload) {
            is TaoPayload.Message -> if (isSelfSync) payload.syncRecipientAccountId ?: envelope.senderAccountId else envelope.senderAccountId
            is TaoPayload.Update -> when (payload.update) {
                is TaoUpdate.Read -> if (isSelfSync) null else envelope.senderAccountId
                else -> if (isSelfSync) payload.syncRecipientAccountId else envelope.senderAccountId
            }
            is TaoPayload.Iam, is TaoPayload.SecretResponse -> if (isSelfSync) null else envelope.senderAccountId
            TaoPayload.FileGrant, TaoPayload.Ignored, is TaoPayload.Settings -> null
        }
    }

    /**
     * A live sender to look up and add before [ingest]: someone the roster does not know whose
     * envelope belongs in a chat with them. A file grant, a receipt or a tombstone never adds anyone.
     */
    fun needsDiscovery(envelope: RemoteEnvelope, payload: TaoPayload): Boolean =
        envelope.senderAccountId != ownAccountId && envelope.delegatedBy == null &&
            (payload as? TaoPayload.Update)?.update !is TaoUpdate.Delete &&
            chatFor(envelope, payload) == envelope.senderAccountId && !contactsById.containsKey(envelope.senderAccountId)

    /**
     * One envelope, live (`live`: the inbox) or replayed from history. A chat it names must already
     * be known — history never discovers contacts, and the repository discovers a live sender
     * before it calls this.
     */
    fun ingest(envelope: RemoteEnvelope, payload: TaoPayload, live: Boolean, now: Long = System.currentTimeMillis(), plaintext: String? = null): TaoIngestResult {
        val isSelfSync = envelope.isSelfSync()
        if (!acceptsDelegation(envelope, payload, isSelfSync)) return TaoIngestResult.Dropped
        val actor = if (isSelfSync) ownAccountId else envelope.senderAccountId
        val contactId = chatFor(envelope, payload) ?: return TaoIngestResult.Dropped
        // docs/group-chats.md §4.3, docs/protocol.md "The chat's revision in a payload": a group copy is its author's only
        // while the member list it names — or, naming none, the one the broker stored it under — had the author in the group.
        if (TaoGroups.isGroupId(contactId) && !acceptsGroupCopy(contactId, envelope, payload, plaintext, live, now)) return TaoIngestResult.Dropped
        // docs/client.md "We's signed member list": the same for We, by its signed lists.
        if (contactId == TaoWe.CHAT_ID && envelope.senderAccountId != ownAccountId &&
            !judgeSharedCopy(TaoWe.CHAT_ID, envelope, payload, plaintext, live, now)) return TaoIngestResult.Dropped
        // A tombstone is remembered even for a chat that is not here (docs/protocol.md "Deleting Messages").
        val deletion = (payload as? TaoPayload.Update)?.update as? TaoUpdate.Delete
        if (deletion != null) {
            applyDeletion(contactId, deletion.targets, actor)
            return TaoIngestResult.Applied
        }
        // We is there as soon as a message of it is: history can bring one before the list does.
        if (contactId == TaoWe.CHAT_ID && !contactsById.containsKey(contactId)) upsertContact(TaoWe.contact())
        val contact = contactsById[contactId] ?: return TaoIngestResult.Dropped
        return when (payload) {
            TaoPayload.FileGrant, TaoPayload.Ignored, is TaoPayload.Settings -> TaoIngestResult.Dropped
            // Shown once, live; never stored, never re-shown from history — and only as the answer to a request this
            // account sent in this chat: an answer nobody here asked for is dropped.
            is TaoPayload.SecretResponse ->
                if (live && issuedSecretRequest(contactId, payload.requestId)) {
                    TaoIngestResult.Secret(TaoIncomingSecret(payload.requestId, payload.text, contact.displayName))
                } else TaoIngestResult.Dropped
            is TaoPayload.Iam -> {
                if (live) {
                    val name = payload.displayName.trim()
                    // As on the broker: a different still without a video is a new avatar, and the old video goes
                    // with the old still; the same still sent again keeps it (docs/protocol.md "Video avatars").
                    upsertContact(contact.copy(displayName = name.ifEmpty { contact.displayName }, avatar = payload.avatar ?: contact.avatar,
                        avatarVideo = payload.avatarVideo ?: contact.avatarVideo.takeIf { payload.avatar == null || payload.avatar == contact.avatar }))
                }
                TaoIngestResult.Applied
            }
            is TaoPayload.Update ->
                applyUpdate(payload.update, contactId, actor, envelope, streamPosition(envelope, isSelfSync), live, now)
                    ?.let(TaoIngestResult::Finished) ?: TaoIngestResult.Applied
            is TaoPayload.Message -> ingestMessage(envelope, payload, contact, isSelfSync, live, now)
        }
    }

    private fun ingestMessage(
        envelope: RemoteEnvelope,
        payload: TaoPayload.Message,
        contact: TaoContact,
        isSelfSync: Boolean,
        live: Boolean,
        now: Long
    ): TaoIngestResult {
        // In We and a group every copy is the broker's own in this account's order, our own included, and there
        // are no secret requests (docs/protocol.md "Message features in We").
        val we = taoIsSharedChat(contact.accountId)
        // A copy of a message deleted here — from a slow inbox, from history — is dropped (docs/protocol.md "Deleting Messages").
        val author = if (isSelfSync) ownAccountId else envelope.senderAccountId
        if (listOfNotNull(payload.clientMessageId, envelope.messageId).any { isDeleted(contact.accountId, it, author) } ||
            isDeletedRoot(contact.accountId, payload.threadRootId)) return TaoIngestResult.Dropped
        // Calls are between two accounts: a group, We or Saved Messages has none.
        val call = payload.call.takeUnless { we || contact.accountId == ownAccountId }
        val message = TaoMessage(
            messageId = payload.clientMessageId ?: envelope.messageId,
            contactId = contact.accountId,
            text = call?.let { callLine(it, isSelfSync) } ?: payload.text,
            sentAt = taoTimestampMillis(envelope.sentAt),
            serverSequence = taoEffectiveSortSequence(isSelfSync && contact.accountId != ownAccountId && !we, payload.syncServerSequence, envelope.serverSequence),
            outgoing = isSelfSync,
            status = if (isSelfSync) "sent" else "received",
            origin = payload.origin,
            attachments = payload.attachments,
            transportMessageId = envelope.messageId,
            threadRootId = payload.threadRootId,
            streaming = payload.streaming && !we,
            secretRequest = payload.secretRequest.takeUnless { we },
            forwardedFrom = payload.forwardedFrom,
            quiet = !isSelfSync && payload.quiet && contact.isBot,
            authorId = envelope.senderAccountId.takeIf { we && !isSelfSync },
            contactCard = payload.contact,
            location = payload.location,
            addressedTo = payload.addressedTo.takeIf { TaoGroups.isGroupId(contact.accountId) }.orEmpty(),
            replyTo = payload.replyTo,
            noLinkPreview = payload.noLinkPreview,
            call = call,
            callSummary = payload.callSummary,
            inCallId = payload.inCallId.takeUnless { we || isSelfSync || !live }
        )
        if (isSelfSync || !live) {
            appendOrRetimestamp(message)
            return TaoIngestResult.Applied
        }
        if (message.streaming) typingSince[contact.accountId] = now
        val isNew = appendLive(message)
        return TaoIngestResult.Received(
            message = if (isNew) message else null,
            // Nobody gets read receipts in We (docs/client.md "We").
            readReceipt = payload.clientMessageId.takeUnless { we }
        )
    }

    /**
     * A group copy (docs/group-chats.md §4.3): our own is taken as outgoing; another's only from a
     * member at the time of the copy, and never one of what groups do not have — a stream, a mini app
     * action, an IAM or a secret (those name no chat and never route here).
     */
    private fun acceptsGroupCopy(groupId: String, envelope: RemoteEnvelope, payload: TaoPayload, plaintext: String?, live: Boolean, now: Long): Boolean {
        if (payload is TaoPayload.Message && (payload.streaming || payload.miniAppAction || payload.secretRequest != null)) return false
        if (envelope.delegatedBy != null) return false
        if (envelope.senderAccountId == ownAccountId) return true
        return judgeSharedCopy(groupId, envelope, payload, plaintext, live, now)
    }

    // MARK: The chat's revision in a payload (docs/protocol.md)

    /** The groups or We should be read again: a copy names a member list this device has not applied, or contradicts the one it has. */
    var membersDue: Boolean = false

    /** What happened to the copies not shown since the repository last looked, for the activity log. */
    private val sharedDrops = mutableListOf<TaoSharedDrop>()

    fun drainSharedDrops(): List<TaoSharedDrop> = sharedDrops.toList().also { sharedDrops.clear() }

    /**
     * Whether another author's copy in a group or We goes on into the chat, by the verdict on the
     * `chat_revision` its payload names; what it does not show is acknowledged all the same. The old
     * rule — the author was a member when the broker stored the copy — judges a copy that names
     * none (before the date it became required), and for one that names a revision only makes the
     * device read the members again. A copy naming a revision not applied yet is held aside (with
     * its plaintext, when there is one to keep); a message not shown draws a line where it was stored.
     */
    private fun judgeSharedCopy(chatId: String, envelope: RemoteEnvelope, payload: TaoPayload, plaintext: String?, live: Boolean, now: Long): Boolean {
        val author = envelope.senderAccountId
        val named = when (payload) {
            is TaoPayload.Message -> payload.chatRevision
            is TaoPayload.Update -> payload.chatRevision
            else -> null
        }
        val verdict = groups.chatRevisionVerdict(chatId, author, named, taoTimestampMillis(envelope.sentAt)) ?: return false
        val legacyHolds = {
            if (chatId == TaoWe.CHAT_ID) groups.weAuthorWasMember(author, envelope.serverSequence)
            else groups.authorWasMember(chatId, author, envelope.serverSequence)
        }
        val isMessage = payload is TaoPayload.Message
        fun note(kind: TaoSharedNotice.Kind) {
            if (!isMessage) return
            groups.setShared(groups.shared.noting(TaoSharedNotice(envelope.messageId, chatId, kind, author,
                TaoSharedHold.afterSequence(envelope.serverSequence), taoTimestampMillis(envelope.sentAt))))
        }
        fun drop(kind: TaoSharedDrop.Kind) { sharedDrops += TaoSharedDrop(chatId, author, kind) }
        return when (verdict) {
            ChatRevisionVerdict.ACCEPT -> { if (!legacyHolds()) membersDue = true; true }
            ChatRevisionVerdict.LEGACY -> legacyHolds().also { if (!it) membersDue = true }
            ChatRevisionVerdict.HOLD -> {
                if (plaintext != null) groups.setShared(groups.shared.holding(TaoHeldCopy(chatId, envelope, plaintext, now, live, isMessage)))
                drop(TaoSharedDrop.Kind.HELD)
                membersDue = true
                false
            }
            ChatRevisionVerdict.MISMATCH -> { drop(TaoSharedDrop.Kind.MISMATCH); membersDue = true; false }
            ChatRevisionVerdict.NOT_MEMBER -> { drop(TaoSharedDrop.Kind.NOT_MEMBER); false }
            ChatRevisionVerdict.REMOVED -> { drop(TaoSharedDrop.Kind.REMOVED); note(TaoSharedNotice.Kind.REMOVED); false }
            ChatRevisionVerdict.OUTDATED -> { drop(TaoSharedDrop.Kind.OUTDATED); note(TaoSharedNotice.Kind.OUTDATED); false }
        }
    }

    /**
     * The held copies judged again — after the groups or We were read: one whose revision came goes on into its chat
     * (or is dropped by what it is now); one still waiting stays, until [TaoSharedHold.KEPT_FOR_MS] after it came, when
     * it is dropped — a message with a line.
     */
    fun releaseHeld(now: Long = System.currentTimeMillis()) {
        val shared = groups.shared
        if (shared.held.isEmpty()) return
        val keep = mutableListOf<TaoHeldCopy>()
        val release = mutableListOf<TaoHeldCopy>()
        val expired = mutableListOf<TaoHeldCopy>()
        for (copy in shared.held) {
            val named = when (val payload = TaoWire.decode(copy.plaintext)) {
                is TaoPayload.Message -> payload.chatRevision
                is TaoPayload.Update -> payload.chatRevision
                else -> null
            }
            val verdict = groups.chatRevisionVerdict(copy.chatId, copy.envelope.senderAccountId, named, taoTimestampMillis(copy.envelope.sentAt))
            when {
                verdict != null && verdict != ChatRevisionVerdict.HOLD -> release += copy
                now - copy.heldAt >= TaoSharedHold.KEPT_FOR_MS -> expired += copy
                else -> keep += copy
            }
        }
        if (keep.size == shared.held.size) return
        var next = shared.copy(held = keep)
        for (copy in expired) {
            if (!copy.isMessage) continue
            next = next.noting(TaoSharedNotice(copy.messageId, copy.chatId, TaoSharedNotice.Kind.EXPIRED, copy.envelope.senderAccountId,
                TaoSharedHold.afterSequence(copy.envelope.serverSequence), taoTimestampMillis(copy.envelope.sentAt)))
        }
        groups.setShared(next)
        for (copy in release) ingest(copy.envelope, TaoWire.decode(copy.plaintext), copy.live, now, copy.plaintext)
    }

    /**
     * docs/client.md "Delegated Self-Sync": a delegate this account granted (its local list, [selfSyncDelegates]) writes
     * its own chat with this account and nothing else — a message, a stream, an edit or a reaction, in no shared chat;
     * never the account's settings, a tombstone, a read receipt, a location or a secret request.
     */
    fun acceptsDelegation(envelope: RemoteEnvelope, payload: TaoPayload, isSelfSync: Boolean = envelope.isSelfSync()): Boolean {
        val delegate = envelope.delegatedBy ?: return true
        if (delegate.isEmpty() || !isSelfSync || !envelope.chatId.isNullOrEmpty() || delegate !in selfSyncDelegates) return false
        val syncRecipient = when (payload) {
            is TaoPayload.Message -> payload.syncRecipientAccountId.takeIf { payload.secretRequest == null && payload.chat == null }
            is TaoPayload.Update -> payload.syncRecipientAccountId.takeIf {
                payload.chat == null && (payload.update is TaoUpdate.Reaction || payload.update is TaoUpdate.Edit ||
                    payload.update is TaoUpdate.StreamDelta || payload.update is TaoUpdate.StreamDone)
            }
            else -> null
        }
        return syncRecipient == delegate
    }

    /**
     * A live location's move or stop (docs/protocol.md "Live locations"), applied to the message it names
     * when `actor` wrote it — also this phone's own updates, so its card moves with what it sends.
     */
    fun applyLiveLocation(contactId: String, update: TaoLocationUpdate, actor: String) {
        mutate(contactId, update.target, authoredBy = actor) { message ->
            message.location?.let { TaoLiveLocation.applying(update, it) }?.let { message.copy(location = it) } ?: message
        }
    }

    /** Told of a `stopped` this account sent from another device: the phone that shares stops (docs/client.md "Live locations"). */
    var onOwnLiveLocationStopped: ((String) -> Unit)? = null

    /** The account's own share in a chat that is live now, whichever device runs it. */
    fun ownLiveLocation(contactId: String, now: Long = System.currentTimeMillis()): TaoMessage? =
        messagesByContact[contactId]?.lastOrNull { it.outgoing && it.location?.isLive(now) == true }

    /** Where a stream's first retained envelope sits, for a stream whose anchor history no longer has. */
    private fun streamPosition(envelope: RemoteEnvelope, isSelfSync: Boolean) =
        TaoStreamPosition(taoTimestampMillis(envelope.sentAt), if (isSelfSync) null else envelope.serverSequence)

    /** Returns a contact's live stream that this update finished, complete — the moment the walkie can speak it. */
    private fun applyUpdate(
        update: TaoUpdate,
        contactId: String,
        actor: String,
        envelope: RemoteEnvelope,
        position: TaoStreamPosition,
        live: Boolean,
        now: Long
    ): TaoMessage? {
        val envelopeId = envelope.messageId
        // We and groups have reactions, edits and deletions, and no receipts or streams (docs/protocol.md "Message features in We").
        val we = taoIsSharedChat(contactId)
        when (update) {
            is TaoUpdate.Reaction -> {
                if (isDeleted(contactId, update.target)) return null
                // docs/protocol.md: per reactor and emoji the latest add or remove by (reacted_at, envelope id) stands.
                val key = TaoUpdateKey.of(update.reactedAt, taoTimestampMillis(envelope.sentAt), envelopeId)
                mutate(contactId, update.target) { message -> message.reacting(actor, update.emoji, update.add, key) }
            }
            is TaoUpdate.Edit -> {
                if (isDeleted(contactId, update.target)) return null
                // In We an edit is kept only for a message here that its sender wrote: an edit kept for a
                // message still to come would rewrite whatever any member later sends under that id.
                if (we && messagesByContact[contactId]?.firstOrNull { it.messageId == update.target || it.transportMessageId == update.target }
                        ?.let { isAuthor(actor, it) } != true) return null
                // docs/protocol.md: the edit with the greatest (edited_at, envelope id) stands.
                retainEdit(TaoRetainedEdit(contactId, update.target, outgoing = actor == ownAccountId, update.text,
                    update.editedAt ?: taoTimestampMillis(envelope.sentAt), envelope.serverSequence, envelopeId), authoredBy = actor)
            }
            is TaoUpdate.Read -> if (!we) markRead(contactId, update.clientMessageIds, reader = actor)
            is TaoUpdate.Delete -> Unit // [ingest] applies it before any chat is looked at.
            // Only the live message's author moves or stops it, only in seq order; no live location in We.
            is TaoUpdate.Location -> if (!we && !isDeleted(contactId, update.update.target)) {
                applyLiveLocation(contactId, update.update, actor)
                if (update.update.stopped && actor == ownAccountId) onOwnLiveLocationStopped?.invoke(update.update.target)
            }
            is TaoUpdate.StreamDelta -> {
                // A repeat by transport id is dropped; with `seq` one by number too ([appendingDelta]).
                if (we || isDeleted(contactId, update.target) || isDeletedRoot(contactId, update.threadRootId) || !appliedDeltas.add(envelopeId)) return null
                newDeltas += envelopeId
                // Nothing applies after done.
                val known = messagesByContact[contactId]?.firstOrNull { it.messageId == update.target || it.transportMessageId == update.target }
                if (known != null && !known.streaming) return null
                mutate(
                    contactId, update.target, authoredBy = actor, position = position,
                    create = {
                        TaoMessage(update.target, contactId, "", position.sentAt, position.sequence, outgoing = false, status = "received",
                            threadRootId = update.threadRootId, streaming = true, streamPosition = position)
                    }
                ) { message ->
                    message.appendingDelta(update.delta, update.seq).copy(threadRootId = message.threadRootId ?: update.threadRootId)
                }
                if (live) typingSince[contactId] = now
            }
            is TaoUpdate.StreamDone -> {
                if (we || isDeleted(contactId, update.target) || isDeletedRoot(contactId, update.threadRootId)) return null
                // Only the step from streaming to done finishes it: a repeated done says nothing new.
                var finished = false
                val done = mutate(
                    contactId, update.target, authoredBy = actor, position = position,
                    create = {
                        finished = true
                        TaoMessage(update.target, contactId, update.text.orEmpty(), position.sentAt, position.sequence, outgoing = false,
                            status = "received", threadRootId = update.threadRootId, streamPosition = position)
                    }
                ) { message ->
                    // Done applies once: a finished stream keeps the text it finished with.
                    if (message.streaming) finished = true
                    message.finishingStream(update.text).copy(threadRootId = message.threadRootId ?: update.threadRootId)
                }
                typingSince.remove(contactId)
                return done?.takeIf { finished && live && !it.outgoing }
            }
        }
        return null
    }

    /**
     * Keeps an edit when it is the newest of its message, and shows it when the message is here and
     * `authoredBy` wrote it: the editor — in a direct chat ourselves or the contact.
     */
    private fun retainEdit(edit: TaoRetainedEdit, authoredBy: String = if (edit.outgoing) ownAccountId else edit.contactId) {
        retainedEdits[edit.key]?.let { if (!edit.isNewerThan(it)) return }
        retainedEdits[edit.key] = edit
        changedEdits += edit.key
        mutate(edit.contactId, edit.targetId, authoredBy = authoredBy) { it.copy(text = edit.text, edited = true) }
    }

    /** The edit a message arriving now already has, by its client id or its transport id. */
    private fun retainedEditFor(message: TaoMessage): TaoRetainedEdit? =
        listOfNotNull(message.messageId, message.transportMessageId).firstNotNullOfOrNull { id ->
            retainedEdits[TaoRetainedEdit.key(message.contactId, id, message.outgoing)]
        }

    /**
     * The one message `target` names (its `client_message_id`, or its transport id), changed by
     * `transform`. `authoredBy` is the sender of an edit or a stream: those may only touch a message
     * that account wrote, and may only create one in the peer's own name — a self-sync copy never
     * creates a stream, its anchor does. Returns the message as it is now, or null when nothing changed.
     */
    private fun mutate(
        contactId: String,
        target: String,
        authoredBy: String? = null,
        position: TaoStreamPosition? = null,
        create: (() -> TaoMessage)? = null,
        transform: (TaoMessage) -> TaoMessage
    ): TaoMessage? {
        val list = messagesByContact.getOrPut(contactId) { mutableListOf() }
        val index = list.indexOfFirst { it.messageId == target || it.transportMessageId == target }
        if (index >= 0) {
            var message = list[index]
            if (authoredBy != null && !isAuthor(authoredBy, message)) return null
            if (position != null && message.transportMessageId == null) {
                val earliest = message.streamPosition?.earliest(position) ?: position
                message = message.copy(sentAt = earliest.sentAt, serverSequence = earliest.sequence, streamPosition = earliest)
            }
            return transform(message).also { store(list, index, it) }
        }
        val created = create?.invoke() ?: return null
        if (authoredBy != null && !isAuthor(authoredBy, created)) return null
        return transform(created).also { append(list, it) }
    }

    /** Who wrote `message`: ourselves, the contact of a direct chat, or in We the member it names. */
    private fun isAuthor(accountId: String, message: TaoMessage): Boolean =
        if (message.outgoing) accountId == ownAccountId else accountId == (message.authorId ?: message.contactId)

    /**
     * A tombstone, or a deletion made here (docs/protocol.md "Deleting Messages"): its targets leave
     * this chat — whoever wrote them, but in We only what `actor` wrote — and a root takes its whole
     * thread, whoever wrote the replies (in We too, once its author deleted it). Every target is
     * remembered, one this device never had too, so that no later copy brings it back. Returns the
     * messages that went.
     */
    private fun applyDeletion(contactId: String, targets: List<String>, actor: String): List<TaoMessage> {
        val we = taoIsSharedChat(contactId)
        val list = messagesByContact[contactId].orEmpty()
        val named = targets.toSet()
        val listed = list.filter { message ->
            (message.messageId in named || message.transportMessageId?.let(named::contains) == true) && (!we || isAuthor(actor, message))
        }
        val roots = listed.filter { it.threadRootId == null }.flatMapTo(HashSet()) { listOfNotNull(it.messageId, it.transportMessageId) }
        val listedIds = listed.mapTo(HashSet()) { it.messageId }
        val removed = listed + list.filter { it.messageId !in listedIds && it.threadRootId?.let(roots::contains) == true }
        // Remembered by who wrote each, which is what a We copy is checked against.
        val deletions = targets.map { TaoDeletion(contactId, it, actor.takeIf { we }) } + removed.flatMap { message ->
            val author = (if (message.outgoing) ownAccountId else message.authorId ?: message.contactId).takeIf { we }
            listOfNotNull(message.messageId, message.transportMessageId).map { TaoDeletion(contactId, it, author) }
        }
        deletions.forEach(::remember)
        if (removed.isNotEmpty()) removeMessages(contactId, removed)
        return removed
    }

    private fun remember(deletion: TaoDeletion) {
        if (deleted.add(deletion.key)) newDeletions[deletion.key] = deletion
        deletedIds += "${deletion.contactId}\n${deletion.messageId}"
    }

    /**
     * Takes deleted messages out of their chat with what pointed at them: a place in the unread run
     * and the band, a thread notice, a stream still typing, a kept edit.
     */
    private fun removeMessages(contactId: String, removed: List<TaoMessage>) {
        val gone = removed.mapTo(HashSet()) { it.messageId }
        val ordered = allMessages(contactId)
        val first = firstUnreadByContact[contactId]
        val unread = unreadByContact[contactId] ?: 0
        if (unread > 0 && first != null) {
            val run = taoNotificationRun(ordered, unread)
            val left = run.filter { it.messageId !in gone }
            if (left.size != run.size || first in gone) {
                if (left.isEmpty()) { unreadByContact.remove(contactId); firstUnreadByContact.remove(contactId) }
                else { unreadByContact[contactId] = unread - (run.size - left.size); firstUnreadByContact[contactId] = left.first().messageId }
                changedChatStates += contactId
            }
        }
        bandByContact[contactId]?.takeIf { it in gone }?.let { band ->
            val next = ordered.dropWhile { it.messageId != band }.firstOrNull { it.messageId !in gone }
            if (next == null) bandByContact.remove(contactId) else bandByContact[contactId] = next.messageId
        }
        threadNoticesByContact[contactId]?.let { notices ->
            var changed = notices.keys.removeAll(gone)
            for ((root, notice) in notices.entries.toList()) {
                if (notice.latestReplyId !in gone) continue
                if (notice.count <= 1) notices.remove(root) else notices[root] = notice.copy(count = notice.count - 1)
                changed = true
            }
            if (notices.isEmpty()) threadNoticesByContact.remove(contactId)
            if (changed) changedNotices += contactId
        }
        if (removed.any { it.streaming }) typingSince.remove(contactId)
        for (message in removed) listOfNotNull(message.messageId, message.transportMessageId).forEach { id ->
            retainedEdits.remove(TaoRetainedEdit.key(contactId, id, message.outgoing))
        }
        messagesByContact[contactId]?.removeAll { it.messageId in gone }
        for (message in removed) {
            changedMessages.remove(key(message))
            removedMessages[key(message)] = message
        }
        invalidate(contactId)
    }

    private fun markRead(contactId: String, ids: List<String>, reader: String) {
        val targets = ids.toSet()
        val list = messagesByContact[contactId] ?: return
        for (index in list.indices) {
            val message = list[index]
            if (!message.outgoing || (message.messageId !in targets && message.transportMessageId !in targets)) continue
            if (reader in message.readBy) continue
            store(list, index, message.copy(readBy = message.readBy + reader))
        }
    }

    /**
     * A history or self-sync copy of a message: new ones are appended, a known one only learns a
     * better place — never a worse sequence than it has — and the transport id of a stream whose
     * anchor arrives after its deltas.
     */
    private fun appendOrRetimestamp(message: TaoMessage) {
        val list = messagesByContact.getOrPut(message.contactId) { mutableListOf() }
        val index = list.indexOfFirst { existing ->
            (message.transportMessageId != null && existing.transportMessageId == message.transportMessageId) ||
                existing.messageId == message.messageId
        }
        if (index < 0) {
            append(list, message)
            return
        }
        val existing = list[index]
        val merged = taoMergedSortSequence(existing.serverSequence, message.serverSequence)
        val recoveredAnchor = existing.transportMessageId == null && message.transportMessageId != null
        // A message kept by a version that did not read the flag learns it from history (docs/client.md "Link previews").
        val noLinkPreview = existing.noLinkPreview || message.noLinkPreview
        // And a call's line kept by a version without calls, which has only the fallback text.
        val call = existing.call ?: message.call
        val callSummary = existing.callSummary ?: message.callSummary
        if (existing.sentAt == message.sentAt && existing.serverSequence == merged && !recoveredAnchor && existing.noLinkPreview == noLinkPreview &&
            existing.call == call && existing.callSummary == callSummary) return
        store(list, index, existing.copy(
            text = if (existing.call == call) existing.text else message.text,
            call = call,
            callSummary = callSummary,
            sentAt = message.sentAt,
            serverSequence = merged,
            transportMessageId = if (recoveredAnchor) message.transportMessageId else existing.transportMessageId,
            streamPosition = if (recoveredAnchor) null else existing.streamPosition,
            noLinkPreview = noLinkPreview
        ))
    }

    /** A live arrival. A re-delivery (two polls can hold one pending row) only adopts the broker's sequence. */
    private fun appendLive(message: TaoMessage): Boolean {
        val list = messagesByContact.getOrPut(message.contactId) { mutableListOf() }
        val index = list.indexOfFirst { it.transportMessageId == message.transportMessageId || it.messageId == message.messageId }
        if (index >= 0) {
            val existing = list[index]
            val recoveredAnchor = existing.transportMessageId == null && message.transportMessageId != null
            val sequence = message.serverSequence
            if ((sequence != null && existing.serverSequence != sequence) || recoveredAnchor) {
                store(list, index, existing.copy(
                    serverSequence = sequence ?: existing.serverSequence,
                    sentAt = if (recoveredAnchor) message.sentAt else existing.sentAt,
                    transportMessageId = existing.transportMessageId ?: message.transportMessageId,
                    streamPosition = if (recoveredAnchor) null else existing.streamPosition
                ))
            }
            return false
        }
        append(list, message)
        countUnread(message)
        noteThreadReply(message)
        return true
    }

    private fun countUnread(message: TaoMessage) {
        if (message.outgoing || message.quiet) return
        // Read on another device before it got here (docs/protocol.md "Read State").
        if (isReadElsewhere(message)) return
        // Seen as it arrives: the account has read the chat up to it.
        if (activeChatId == message.contactId && isForeground) { noteChatRead(message.contactId); return }
        if (message.inCallId != null && isSeenInCall(message)) {
            // Only the messages before it can still be unread here.
            if (unreadCount(message.contactId) == 0) noteChatRead(message.contactId)
            return
        }
        val count = unreadByContact[message.contactId] ?: 0
        if (count == 0) firstUnreadByContact[message.contactId] = message.messageId
        unreadByContact[message.contactId] = count + 1
        changedChatStates += message.contactId
    }

    /**
     * A live reply into a thread (docs/client-ui.md §4.7.6): in the chat on screen it counts no
     * unread and moves nothing the timeline follows, so it is remembered against its root — unless
     * the person has that thread open in front of them. A reply whose root is not here notes nothing.
     */
    private fun noteThreadReply(message: TaoMessage) {
        if (message.outgoing || message.quiet || message.threadRootId == null) return
        if (isReadElsewhere(message)) return
        val root = threadRoot(message.contactId, message) ?: return
        if (isForeground && activeChatId == message.contactId && activeThreadRootId == root.messageId) return
        val notices = threadNoticesByContact.getOrPut(message.contactId) { HashMap() }
        notices[root.messageId] = TaoThreadNotice((notices[root.messageId]?.count ?: 0) + 1, message.messageId)
        changedNotices += message.contactId
    }

    /**
     * A voice note's transcript made on this device (docs/client-ui.md §4.9): it fills the audio
     * attachment's `description`, and only when the note came without one. False when there is no
     * such note any more.
     */
    fun setTranscript(contactId: String, messageId: String, index: Int, transcript: String): Boolean {
        val text = transcript.trim()
        val list = messagesByContact[contactId] ?: return false
        val position = list.indexOfFirst { it.messageId == messageId }
        if (text.isEmpty() || position < 0) return false
        val message = list[position]
        val audio = message.attachments.getOrNull(index)?.takeIf { it.kind == "audio" && it.description.isNullOrBlank() } ?: return false
        store(list, position, message.copy(attachments = message.attachments.toMutableList().also { it[index] = audio.copy(description = text) }))
        newTranscripts += TaoTranscript(contactId, messageId, index, text)
        return true
    }

    /** Opening a thread is reading it: its notice is served. */
    fun clearThreadNotice(contactId: String, rootId: String) {
        val notices = threadNoticesByContact[contactId] ?: return
        if (notices.remove(rootId) == null) return
        if (notices.isEmpty()) threadNoticesByContact.remove(contactId)
        changedNotices += contactId
    }

    /** The banner's tap: the thread whose newest noticed reply is latest, its notice served. Null when there is none. */
    fun takeFreshestThreadNotice(contactId: String): TaoMessage? {
        val notices = threadNoticesByContact[contactId] ?: return null
        val (rootId, _) = notices.entries.maxByOrNull { (_, notice) ->
            message(contactId, notice.latestReplyId)?.let { taoTimestampMillis(it.sentAt) } ?: Long.MIN_VALUE
        } ?: return null
        clearThreadNotice(contactId, rootId)
        return message(contactId, rootId)
    }

    // MARK: This device's actions

    fun addOutgoing(message: TaoMessage) {
        append(messagesByContact.getOrPut(message.contactId) { mutableListOf() }, message)
        // Answering ends the band.
        if (bandByContact.remove(message.contactId) != null) changedChatStates += message.contactId
    }

    fun markSent(contactId: String, messageId: String, transportMessageId: String?, serverSequence: Long?) {
        val list = messagesByContact[contactId] ?: return
        val index = list.indexOfFirst { it.messageId == messageId }
        if (index < 0) return
        val message = list[index]
        store(list, index, message.copy(status = "sent", serverSequence = serverSequence ?: message.serverSequence,
            transportMessageId = transportMessageId ?: message.transportMessageId))
    }

    /**
     * A refused message queued again by Retry with `attachments`: what was uploaded for this try takes the place of the
     * bytes the message carried, here and in the store; files that go as they were stay as they are kept.
     */
    fun requeue(contactId: String, messageId: String, attachments: List<TaoAttachment>) {
        setStatus(contactId, messageId, "pending")
        val list = messagesByContact[contactId] ?: return
        val index = list.indexOfFirst { it.messageId == messageId && it.outgoing }
        if (index >= 0 && list[index].attachments.map { it.blob } != attachments.map { it.blob }) store(list, index, list[index].copy(attachments = attachments))
    }

    /** A send the broker refused for good, or one queued again. */
    fun setStatus(contactId: String, messageId: String, status: String) {
        val list = messagesByContact[contactId] ?: return
        val index = list.indexOfFirst { it.messageId == messageId && it.outgoing }
        if (index >= 0 && list[index].status != status) store(list, index, list[index].copy(status = status))
    }

    /**
     * Delete… (docs/client.md "Deleting Messages"): the messages go from this chat at once and are
     * remembered as deleted — in We only our own — a root with its whole thread. Returns the messages
     * that went.
     */
    fun deleteMessages(contactId: String, messageIds: List<String>): List<TaoMessage> = applyDeletion(contactId, messageIds, ownAccountId)

    /**
     * Toggles our reaction, keyed `(now, "")` — `now` is the `reacted_at` it is sent with (docs/protocol.md); returns
     * whether it was added (to send), or null when there is no such message.
     */
    fun toggleReaction(contactId: String, messageId: String, emoji: String, now: Long = System.currentTimeMillis()): Boolean? {
        val list = messagesByContact[contactId] ?: return null
        val index = list.indexOfFirst { it.messageId == messageId }
        if (index < 0) return null
        val message = list[index]
        val add = ownAccountId !in message.reactions[emoji].orEmpty()
        store(list, index, message.reacting(ownAccountId, emoji, add, TaoUpdateKey.local(now)))
        return add
    }

    /**
     * An edit of one of our own messages, keyed `(editedAt, "")` — `editedAt` is the `edited_at` it is sent with
     * (docs/protocol.md); false when it is not ours or not there.
     */
    fun editOwnMessage(contactId: String, messageId: String, text: String, editedAt: Long = System.currentTimeMillis()): Boolean {
        if (messagesByContact[contactId]?.any { it.messageId == messageId && it.outgoing } != true) return false
        retainEdit(TaoRetainedEdit(contactId, messageId, outgoing = true, text, editedAt, null, ""))
        return true
    }

    /** Spends a message's bot keyboard; false when it was spent already. */
    fun useButtons(contactId: String, messageId: String): Boolean {
        val list = messagesByContact[contactId] ?: return false
        val index = list.indexOfFirst { it.messageId == messageId }
        if (index < 0 || list[index].buttonsUsed) return false
        store(list, index, list[index].copy(buttonsUsed = true))
        return true
    }

    /**
     * Opening a chat reads it: its unread run becomes the band shown until the chat is left. Its
     * thread notices go too — before the count is looked at, as they gather exactly while the count
     * stays at 0.
     */
    fun markChatRead(contactId: String) {
        noteChatRead(contactId)
        if (threadNoticesByContact.remove(contactId) != null) changedNotices += contactId
        if ((unreadByContact[contactId] ?: 0) == 0) return
        firstUnreadByContact.remove(contactId)?.let { bandByContact[contactId] = it }
        unreadByContact.remove(contactId)
        changedChatStates += contactId
    }

    /**
     * Mark as Read in a notification that shows one message (docs/client.md "Acting on a notification"): the
     * chat is read up to `sequence`, that message's, and what came after it stays unread. The read is owed to
     * the broker like any. Returns the chat when its count dropped.
     */
    fun markChatReadUpTo(contactId: String, sequence: Long): List<TaoReadDrop> {
        if (contactId == ownAccountId || !contactsById.containsKey(contactId)) return emptyList()
        val known = knownReadPosition(contactId)
        val mark = readMarks[contactId]
        if (!taoReadReportDue(sequence, known, pendingReads[contactId]?.unread ?: (mark?.unread == true))) return emptyList()
        pendingReads[contactId] = TaoReadReport(contactId, maxOf(sequence, known ?: 0L), unread = false)
        readReportsDue = true
        // The broker's row as it was, with the read now owed over it: the count drops as it would for the broker's own.
        return applyReadRows(listOf(TaoReadRow(contactId, mark?.serverSequence ?: 0L, mark?.unread == true)))
    }

    fun leaveChat(contactId: String) {
        bandByContact.remove(contactId)
    }

    /**
     * Mark as Unread (docs/client-ui.md §7.2 G-08): the badge with max(1, n). No message is invented
     * and no band is set. The broker hears of it, so that every device of the account shows it
     * (docs/protocol.md "Read State"), together with a read still owed for the chat.
     */
    fun markChatUnread(contactId: String) {
        if (contactId == ownAccountId || !contactsById.containsKey(contactId) || (unreadByContact[contactId] ?: 0) > 0) return
        unreadByContact[contactId] = 1
        changedChatStates += contactId
        pendingReads[contactId] = TaoReadReport(contactId, pendingReads[contactId]?.serverSequence, unread = true)
        readReportsDue = true
    }

    // MARK: Read state across devices

    /** How far the account has read a chat: as the broker said, or as this device is about to tell it. */
    private fun knownReadPosition(contactId: String): Long? =
        listOfNotNull(readMarks[contactId]?.serverSequence, pendingReads[contactId]?.serverSequence).maxOrNull()

    fun readMark(contactId: String): TaoReadMark? = readMarks[contactId]

    /**
     * Whether the account read `message` on another device before it got here: the broker's position
     * covers it. A read this device still owes does not count — it may be that very message, seen
     * as it arrived, whose thread notice must still go up.
     */
    fun isReadElsewhere(message: TaoMessage): Boolean = taoReadElsewhere(message, readMarks[message.contactId]?.serverSequence)

    /**
     * This device read a chat — opened it, or saw a message come into it (docs/protocol.md "Read
     * State"): it owes the broker the highest sequence it holds there, when that is past what the
     * broker has or the chat is marked unread there. Saved Messages never has unread, so it is never
     * reported.
     */
    fun noteChatRead(contactId: String) {
        if (contactId == ownAccountId || !contactsById.containsKey(contactId)) return
        val known = knownReadPosition(contactId)
        val markedUnread = pendingReads[contactId]?.unread ?: (readMarks[contactId]?.unread == true)
        val position = taoReadPosition(allMessages(contactId))
        if (!taoReadReportDue(position, known, markedUnread)) return
        // Any position clears the mark; one the broker has passed already is no step back.
        pendingReads[contactId] = TaoReadReport(contactId, maxOf(position ?: 0L, known ?: 0L), unread = false)
        readReportsDue = true
    }

    /** The chat on screen, while the app is in front, is read as it is: after history brought it more. */
    fun noteVisibleChatRead() {
        if (isForeground) activeChatId?.let(::noteChatRead)
    }

    /** The reads owed now, oldest first, for the repository to send. */
    fun pendingReadReports(): List<TaoReadReport> = pendingReads.values.toList()

    /**
     * The broker took `report` and keeps `row` now — or refused it for good (`row` null): it is owed
     * no longer, unless a newer read replaced it meanwhile, and the row is applied.
     */
    fun acknowledgeReadReport(report: TaoReadReport, row: TaoReadRow?): List<TaoReadDrop> {
        if (pendingReads[report.chatId] == report) pendingReads.remove(report.chatId)
        row ?: return emptyList()
        // The write that made this row is the one change since the revision applied last: nothing to fetch for it.
        return applyReadRows(listOf(row), revision = row.revision.takeIf { it == readStateRevision + 1 })
    }

    /**
     * The broker's rows (docs/protocol.md "Read State"), from `GET /v1/read-state` — `revision` is
     * its revision, applied with them — or a report's answer. For each chat here, the messages that
     * would be unread above the row's position are counted; when that is fewer than the chat's unread
     * count, the count drops to it, and at zero its first-unread anchor and thread notices go too. A
     * row never raises a count, except that a chat marked unread keeps one at least. A read this
     * device still owes wins over the row's mark, which it clears once sent. Returns the chats whose
     * count dropped.
     */
    fun applyReadRows(rows: List<TaoReadRow>, revision: Long? = null): List<TaoReadDrop> {
        val drops = mutableListOf<TaoReadDrop>()
        for (row in rows) {
            val chat = row.chatId
            val previous = readMarks[chat]
            val mark = TaoReadMark(maxOf(previous?.serverSequence ?: 0L, row.serverSequence), row.unread)
            if (mark != previous) { readMarks[chat] = mark; changedReadMarks += chat }
            if (chat == ownAccountId || !contactsById.containsKey(chat)) continue
            val pending = pendingReads[chat]
            val markedUnread = pending?.unread ?: mark.unread
            val position = maxOf(mark.serverSequence, pending?.serverSequence ?: 0L)
            val current = unreadByContact[chat] ?: 0
            val next = taoAppliedUnreadCount(current, taoUnreadAbove(allMessages(chat), position), markedUnread)
            if (next == current) continue
            if (next == 0) {
                unreadByContact.remove(chat)
                firstUnreadByContact.remove(chat)
                if (threadNoticesByContact.remove(chat) != null) changedNotices += chat
            } else {
                unreadByContact[chat] = next
                // A run that shrank starts at its first message still unread; a manual mark has no run.
                if (next < current && firstUnreadByContact.containsKey(chat)) {
                    taoNotificationRun(allMessages(chat), next).firstOrNull()?.let { firstUnreadByContact[chat] = it.messageId }
                }
            }
            changedChatStates += chat
            if (next < current) drops += TaoReadDrop(chat, next)
        }
        if (revision != null && revision != readStateRevision) {
            readStateRevision = revision
            readRevisionChanged = true
        }
        return drops
    }

    /** Pin Chat / Unpin Chat (docs/client-ui.md §7.2 G-04). A new pin goes above every other, even when the clock steps back. */
    fun setChatPinned(contactId: String, pinned: Boolean, now: Long = System.currentTimeMillis()) {
        if (contactId == ownAccountId || !contactsById.containsKey(contactId)) return
        if (pinned) {
            val newest = pinnedAtByContact.filterKeys { it != contactId }.values.maxOrNull()
            pinnedAtByContact[contactId] = if (newest != null && newest >= now) newest + 1 else now
        } else if (pinnedAtByContact.remove(contactId) == null) {
            return
        }
        changedChatStates += contactId
    }

    /**
     * Settings › Storage › Clear Local History (the Apple clients' `clearLocalHistory`): every
     * message goes, and with it what points at messages — unread counts and runs, bands, thread
     * notices, streams, edits. Contacts and pinned chats stay. Memory only: the store clears its
     * own rows ([TaoLocalStore.clearHistory]) in the same engine block.
     */
    fun clearHistory() {
        messagesByContact.clear()
        orderedCache.clear(); rootsCache.clear(); threadsCache.clear()
        unreadByContact.clear()
        firstUnreadByContact.clear()
        bandByContact.clear()
        threadNoticesByContact.clear()
        typingSince.clear()
        appliedDeltas.clear()
        retainedEdits.clear()
        activeThreadRootId = null
    }

    /** How many messages — roots and thread replies — this device keeps. */
    val messageCount: Int get() = messagesByContact.values.sumOf { it.size }

    /** A stream with no delta for a minute is no longer "typing". */
    fun sweepTyping(now: Long = System.currentTimeMillis()): Boolean =
        typingSince.entries.removeAll { now - it.value >= TYPING_STALE_MILLIS }

    // MARK: Persistence

    /**
     * After `messages` reached the store: their inline attachment bytes leave memory, so an account
     * with years of inline photos does not hold them all. Not a change to persist.
     */
    fun compact(messages: List<TaoMessage>) {
        for (persisted in messages) {
            if (persisted.attachments.none { it.blob == null && it.data.isNotEmpty() && !it.isStoredInline }) continue
            val list = messagesByContact[persisted.contactId] ?: continue
            val index = list.indexOfFirst { it.messageId == persisted.messageId }
            if (index < 0) continue
            list[index] = list[index].copy(attachments = list[index].attachments.map(TaoAttachment::compacted))
            invalidate(persisted.contactId)
        }
    }

    fun drainChanges(): TaoChatChanges {
        val changes = TaoChatChanges(
            messages = changedMessages.values.toList(),
            contacts = changedContacts.mapNotNull(contactsById::get),
            removedContacts = removedContacts.toList(),
            chatStates = changedChatStates.associateWith { TaoChatState(unreadByContact[it] ?: 0, firstUnreadByContact[it], pinnedAtByContact[it]) },
            appliedDeltas = newDeltas.toList(),
            edits = changedEdits.mapNotNull(retainedEdits::get),
            threadNotices = changedNotices.associateWith { threadNoticesByContact[it]?.toMap().orEmpty() },
            transcripts = newTranscripts.toList(),
            removedMessages = removedMessages.values.toList(),
            deletions = newDeletions.values.toList(),
            readMarks = changedReadMarks.mapNotNull { chat -> readMarks[chat]?.let { chat to it } }.toMap(),
            readStateRevision = readStateRevision.takeIf { readRevisionChanged },
            groups = groups.drain()
        )
        changedMessages.clear(); changedContacts.clear(); removedContacts.clear(); changedChatStates.clear(); newDeltas.clear()
        changedEdits.clear(); changedNotices.clear(); newTranscripts.clear(); removedMessages.clear(); newDeletions.clear()
        changedReadMarks.clear(); readRevisionChanged = false
        return changes
    }

    private fun store(list: MutableList<TaoMessage>, index: Int, message: TaoMessage) {
        list[index] = message
        changedMessages[key(message)] = message
        invalidate(message.contactId)
    }

    private fun append(list: MutableList<TaoMessage>, arriving: TaoMessage) {
        val message = retainedEditFor(arriving)?.let { arriving.copy(text = it.text, edited = true) } ?: arriving
        list += message
        changedMessages[key(message)] = message
        invalidate(message.contactId)
    }

    private fun invalidate(contactId: String) {
        orderedCache.remove(contactId)
        rootsCache.remove(contactId)
        threadsCache.remove(contactId)
    }

    private fun key(message: TaoMessage) = message.contactId + "\n" + message.messageId

    private fun RemoteEnvelope.isSelfSync() = senderAccountId == ownAccountId && recipientAccountId == ownAccountId

    private companion object {
        const val TYPING_STALE_MILLIS = 60_000L
    }
}

/** A group or We copy this device did not show, for the activity log: whose, where, and why. */
internal data class TaoSharedDrop(val chatId: String, val authorAccountId: String, val kind: Kind) {
    enum class Kind { HELD, MISMATCH, NOT_MEMBER, REMOVED, OUTDATED }
}

internal sealed interface TaoIngestResult {
    data object Dropped : TaoIngestResult
    data object Applied : TaoIngestResult
    /** A live message from a contact: `message` when it is new, and the id to acknowledge as read. */
    data class Received(val message: TaoMessage?, val readReceipt: String?) : TaoIngestResult
    /** A contact's live stream that just finished: its complete message (docs/client-ui.md §4.12, the walkie speaks it). */
    data class Finished(val message: TaoMessage) : TaoIngestResult
    data class Secret(val secret: TaoIncomingSecret) : TaoIngestResult
}

internal data class TaoChatState(val unread: Int, val firstUnreadId: String?, val pinnedAt: Long? = null) {
    /** Nothing left to keep: the store drops the row. */
    val isEmpty: Boolean get() = unread == 0 && firstUnreadId == null && pinnedAt == null
}

internal data class TaoChatChanges(
    val messages: List<TaoMessage> = emptyList(),
    val contacts: List<TaoContact> = emptyList(),
    val removedContacts: List<String> = emptyList(),
    val chatStates: Map<String, TaoChatState> = emptyMap(),
    val appliedDeltas: List<String> = emptyList(),
    val edits: List<TaoRetainedEdit> = emptyList(),
    /** Each chat whose thread notices changed, with all of them as they are now (none: the chat has no notice left). */
    val threadNotices: Map<String, Map<String, TaoThreadNotice>> = emptyMap(),
    /** Transcripts made here, for the stored attachments a stored-inline copy in [messages] cannot carry. */
    val transcripts: List<TaoTranscript> = emptyList(),
    /** Messages deleted for both sides, gone from their chat: the store drops their rows, the repository what it keeps of them. */
    val removedMessages: List<TaoMessage> = emptyList(),
    /** What is newly remembered as deleted. */
    val deletions: List<TaoDeletion> = emptyList(),
    /** Each chat whose read-state row changed, as it is now (docs/protocol.md "Read State"). */
    val readMarks: Map<String, TaoReadMark> = emptyMap(),
    /** The read-state revision applied now, when it changed. */
    val readStateRevision: Long? = null,
    /** The groups and members' pins that changed (docs/client.md "Groups"). */
    val groups: TaoGroupChanges = TaoGroupChanges()
) {
    val isEmpty: Boolean get() = messages.isEmpty() && contacts.isEmpty() && removedContacts.isEmpty() && chatStates.isEmpty() &&
        appliedDeltas.isEmpty() && edits.isEmpty() && threadNotices.isEmpty() && transcripts.isEmpty() &&
        removedMessages.isEmpty() && deletions.isEmpty() && readMarks.isEmpty() && readStateRevision == null && groups.isEmpty
}

/** A chat whose unread count a read-state row lowered, to `unread` (0: read to the end): its notification follows. */
internal data class TaoReadDrop(val contactId: String, val unread: Int)

/** The transcript of attachment `index` of one message ([TaoChatEngine.setTranscript]). */
internal data class TaoTranscript(val contactId: String, val messageId: String, val index: Int, val text: String)

/**
 * The newest edit of one message (docs/protocol.md): by its key `(sentAt, envelopeId)` — `sentAt` the payload's
 * `edited_at`, else the envelope's signed `sent_at`; `envelopeId` its transport id, "" for an edit made here. An equal
 * key is the same edit again.
 */
internal data class TaoRetainedEdit(
    val contactId: String,
    val targetId: String,
    val outgoing: Boolean,
    val text: String,
    val sentAt: Long,
    val sequence: Long?,
    val envelopeId: String
) {
    val key: String get() = key(contactId, targetId, outgoing)

    val updateKey: TaoUpdateKey get() = TaoUpdateKey(taoTimestampMillis(sentAt), envelopeId)

    fun isNewerThan(other: TaoRetainedEdit): Boolean = updateKey > other.updateKey

    companion object {
        fun key(contactId: String, targetId: String, outgoing: Boolean) = "$contactId\n$targetId\n$outgoing"
    }
}
