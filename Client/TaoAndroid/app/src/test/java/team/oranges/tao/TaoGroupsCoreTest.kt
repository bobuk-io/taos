package team.oranges.tao

import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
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
import team.oranges.tao.core.MessageEnvelopeData
import team.oranges.tao.core.TaoIdentity
import team.oranges.tao.core.chatRevisionVerdict
import team.oranges.tao.core.chatRoute
import team.oranges.tao.core.effectiveGroupMembership
import team.oranges.tao.core.groupAddressedTo
import team.oranges.tao.core.groupBotHistory
import team.oranges.tao.core.groupDocumentDecision
import team.oranges.tao.core.groupDocumentHash
import team.oranges.tao.core.groupMemberAt
import team.oranges.tao.core.groupRecipients
import team.oranges.tao.core.groupSealsForBot
import team.oranges.tao.core.isGroupId
import team.oranges.tao.core.isValidGroupTitle
import team.oranges.tao.core.verifyGroupDocument
import team.oranges.tao.core.verifyGroupHandOver
import team.oranges.tao.core.verifyGroupLeave
import team.oranges.tao.core.weMemberAt
import java.io.File

/**
 * Groups on Android with tao-core itself (docs/group-chats.md §6.7): the shared vectors through UniFFI,
 * and the model — the documents a device takes, whose copies land in a group, whom a message is sealed
 * for, held keys, leaving, the admin's tidying, the system lines — with real identities and signatures.
 */
class TaoGroupsCoreTest {
    private companion object {
        /** A copy's time before `chat_revision` became required (2026-12-28). */
        const val LEGACY_SENT_AT = 1_794_000_000_000L
    }

    private val vectors = JSONObject(File("../../../Bot/tests/group_vectors.json").readText())

    private fun strings(array: JSONArray?): List<String> = array?.let { a -> (0 until a.length()).map { a.getString(it) } }.orEmpty()
    private fun chain(case: JSONObject, key: String = "key_chain"): String = when (val value = case.opt(key)) {
        is JSONArray -> value.toString()
        is String -> value
        else -> ""
    }
    private fun document(json: JSONObject?): GroupDocument? = taoGroupDocument(json)
    private fun ref(json: JSONObject?): GroupMessageRef? = json?.let { GroupMessageRef(it.getString("author_account_id"), strings(it.optJSONArray("addressed_to"))) }
    private fun JSONObject.nullableString(key: String): String? = if (isNull(key)) null else optString(key).takeIf(String::isNotEmpty)

    // MARK: The shared vectors (Bot/tests/group_vectors.json)

    @Test fun documentsAndLeavesVerifyAsTheVectorsSay() {
        val documents = vectors.getJSONArray("documents")
        for (index in 0 until documents.length()) {
            val case = documents.getJSONObject(index)
            val parsed = document(case.getJSONObject("document"))
            val holds = parsed != null && verifyGroupDocument(parsed, case.getString("signing_public_key"), chain(case))
            assertEquals(case.getString("name"), case.getBoolean("valid"), holds)
        }
        val leaves = vectors.getJSONArray("leaves")
        for (index in 0 until leaves.length()) {
            val case = leaves.getJSONObject(index)
            val groupId = case.getString("group_id")
            val leave = taoGroupLeave(case.getJSONObject("statement"), groupId)
            val holds = leave != null && verifyGroupLeave(groupId, leave, case.getString("signing_public_key"), chain(case))
            assertEquals(case.getString("name"), case.getBoolean("valid"), holds)
            // docs/protocol.md "Retired keys": a statement not stored yet holds only under the leaver's current key.
            val current = leave != null && TaoGroupCore.Native.verifyLeaveCurrent(groupId, leave, case.getString("signing_public_key"), chain(case))
            assertEquals("current: " + case.getString("name"), case.getBoolean("current"), current)
        }
    }

    @Test fun decisionsAreTheVectors() {
        val decisions = vectors.getJSONArray("decisions")
        for (index in 0 until decisions.length()) {
            val case = decisions.getJSONObject(index)
            val decision = groupDocumentDecision(checkNotNull(document(case.getJSONObject("document"))), case.getString("signing_public_key"),
                chain(case, "admin_key_chain"), document(case.optJSONObject("applied")), case.nullableString("server_admin_account_id"),
                case.nullableString("previous_admin_signing_public_key"), chain(case, "previous_admin_key_chain"))
            assertEquals(case.getString("name"), case.getString("decision"), decision.name.lowercase())
        }
    }

    @Test fun membershipAndAuthorsAreTheVectors() {
        val effective = vectors.getJSONArray("effective")
        for (index in 0 until effective.length()) {
            val case = effective.getJSONObject(index)
            val doc = checkNotNull(document(case.getJSONObject("document")))
            val leaves = case.getJSONArray("leaves").let { a -> (0 until a.length()).mapNotNull { taoGroupLeave(a.getJSONObject(it), doc.groupId) } }
            val membership = effectiveGroupMembership(doc, leaves, strings(case.getJSONArray("deleted")))
            assertEquals(case.getString("name"), strings(case.getJSONArray("members")), membership.members)
            assertEquals(case.getString("name"), case.nullableString("bot_account_id"), membership.botAccountId)
        }
        val memberAt = vectors.getJSONArray("member_at")
        for (index in 0 until memberAt.length()) {
            val chainCase = memberAt.getJSONObject(index)
            val chain = TaoGroupChain.fromJson(JSONObject().put("revisions", chainCase.getJSONArray("revisions")).put("leaves", chainCase.getJSONArray("leaves")),
                vectors.getString("group_id"))
            val cases = chainCase.getJSONArray("cases")
            for (caseIndex in 0 until cases.length()) {
                val case = cases.getJSONObject(caseIndex)
                assertEquals(chainCase.getString("name") + ": " + case.getString("name"), case.getBoolean("member"),
                    groupMemberAt(case.getString("account_id"), case.getLong("server_sequence"), chain.revisions, chain.leaves))
            }
        }
    }

    @Test fun sealingAndAddressingAreTheVectors() {
        val seals = vectors.getJSONArray("seals_for_bot")
        for (index in 0 until seals.length()) {
            val case = seals.getJSONObject(index)
            assertEquals(case.getString("name"), case.getBoolean("seals"), groupSealsForBot(case.getString("kind"), strings(case.optJSONArray("addressed_to")),
                case.nullableString("bot_account_id"), ref(case.optJSONObject("target"))))
        }
        val recipients = vectors.getJSONArray("recipients")
        for (index in 0 until recipients.length()) {
            val case = recipients.getJSONObject(index)
            val membership = case.getJSONObject("membership").let { GroupMembership(strings(it.getJSONArray("members")), it.nullableString("bot_account_id")) }
            assertEquals(case.getString("name"), strings(case.getJSONArray("recipients")),
                groupRecipients(membership, case.getString("own_account_id"), case.getBoolean("seal_for_bot")))
        }
        val addressed = vectors.getJSONArray("addressed_to")
        for (index in 0 until addressed.length()) {
            val case = addressed.getJSONObject(index)
            assertEquals(case.getString("name"), strings(case.getJSONArray("addressed_to")), groupAddressedTo(case.getString("sender_account_id"),
                strings(case.getJSONArray("mentioned")), case.nullableString("bot_account_id"), ref(case.optJSONObject("thread_root"))))
        }
        val histories = vectors.getJSONArray("bot_history")
        for (index in 0 until histories.length()) {
            val case = histories.getJSONObject(index)
            val timeline = case.getJSONArray("timeline").let { a ->
                (0 until a.length()).map { a.getJSONObject(it) }.map { item ->
                    GroupTimelineItem(GroupHistoryEntry(item.getString("client_message_id"), item.getString("author_account_id"), item.getLong("sent_at"),
                        item.optString("text"), item.nullableString("thread_root_id"), item.optJSONArray("attachments")?.toString()),
                        strings(item.optJSONArray("addressed_to")), item.optBoolean("deleted"))
                }
            }
            val history = groupBotHistory(timeline, case.nullableString("bot_account_id"))
            assertEquals(case.getString("name"), case.getJSONArray("history").let { a -> (0 until a.length()).map { a.getJSONObject(it).getString("client_message_id") } },
                history.map { it.clientMessageId })
        }
    }

    @Test fun handOversAndWeAuthorsAreTheVectors() {
        val handOvers = vectors.getJSONArray("hand_overs")
        for (index in 0 until handOvers.length()) {
            val case = handOvers.getJSONObject(index)
            assertEquals(case.getString("name"), case.getBoolean("valid"), verifyGroupHandOver(checkNotNull(document(case.getJSONObject("document"))),
                checkNotNull(document(case.getJSONObject("previous"))), case.getString("signing_public_key"), chain(case)))
        }
        val chains = vectors.getJSONArray("we_member_at")
        for (index in 0 until chains.length()) {
            val chain = chains.getJSONObject(index)
            val revisions = chain.getJSONArray("revisions").let { a -> (0 until a.length()).map { a.getJSONObject(it) } }
                .map { GroupRevisionRecord(checkNotNull(document(it)), it.getLong("after_sequence")) }
            val cases = chain.getJSONArray("cases")
            for (at in 0 until cases.length()) {
                val case = cases.getJSONObject(at)
                assertEquals("${chain.getString("name")}: ${case.getString("name")}", case.getBoolean("member"),
                    weMemberAt(case.getString("account_id"), case.getLong("server_sequence"), revisions))
            }
        }
    }

    /** The Kotlin route the engine runs without the native library ([TaoWe.route]) is the shared code's `chat_route`, case for case. */
    @Test fun chatRevisionVerdictsAreTheVectors() {
        val chains = vectors.getJSONArray("chat_revision")
        for (index in 0 until chains.length()) {
            val chainCase = chains.getJSONObject(index)
            val revisionsJson = chainCase.getJSONArray("revisions")
            val chatId = revisionsJson.optJSONObject(0)?.optString("group_id") ?: TaoWe.CHAT_ID // no list held: We before its first
            val chain = TaoGroupChain.fromJson(JSONObject().put("revisions", revisionsJson).put("leaves", chainCase.getJSONArray("leaves")), chatId)
            assertEquals(revisionsJson.length(), chain.revisions.size)
            val cases = chainCase.getJSONArray("cases")
            for (caseIndex in 0 until cases.length()) {
                val case = cases.getJSONObject(caseIndex)
                val named = case.optJSONObject("chat_revision")?.let { ChatRevision(it.getLong("revision"), it.getString("hash")) }
                val label = chainCase.getString("name") + ": " + case.getString("name")
                val verdict = chatRevisionVerdict(case.getString("author_account_id"), named, chain.revisions, chain.leaves, case.getLong("sent_at"),
                    case.getLong("required_from"))
                assertEquals(label, case.getString("verdict"), verdict.name.lowercase())
                // The same through the payload as the wire reads it, and the book's own call where the dates agree.
                val payload = TaoWire.groupMessagePayload(chatId, "x", "c", emptyList()).let { if (named == null) it else TaoWire.stamped(it, named) }
                assertEquals(label, named, (TaoWire.decode(payload.toString()) as TaoPayload.Message).chatRevision)
                if (case.getLong("required_from") == TAO_CHAT_REVISION_REQUIRED_FROM_MS || named != null) {
                    val book = TaoGroupBook(annaId)
                    if (chatId == TaoWe.CHAT_ID) book.load(emptyList(), emptyList(), TaoGroupMeta(weDocument = chain.revisions.lastOrNull()?.document,
                        weRevisions = chain.revisions))
                    else book.load(listOf(TaoGroupRecord(chain.revisions.last().document, chain.revisions.last().afterSequence, true,
                        revisions = chain.revisions, leaveRecords = chain.leaves)), emptyList(), TaoGroupMeta())
                    if (chain.revisions.isNotEmpty() || chatId == TaoWe.CHAT_ID) {
                        assertEquals(label, verdict, book.chatRevisionVerdict(chatId, case.getString("author_account_id"), named, case.getLong("sent_at")))
                    }
                }
            }
        }
    }

    @Test fun routesAndIdsAreTheSharedCodes() {
        val routes = vectors.getJSONArray("routes")
        for (index in 0 until routes.length()) {
            val case = routes.getJSONObject(index)
            val envelope = case.nullableString("envelope_chat_id")
            val payload = case.nullableString("payload_chat")
            val core = when (val route = chatRoute(case.optString("envelope_chat_id").takeIf { !case.isNull("envelope_chat_id") },
                case.optString("payload_chat").takeIf { !case.isNull("payload_chat") })) {
                ChatRoute.Direct -> "direct"
                ChatRoute.We -> "we"
                is ChatRoute.Group -> "group".also { assertEquals(case.getString("group_id"), route.groupId) }
                ChatRoute.Drop -> "drop"
            }
            assertEquals(case.toString(), case.getString("route"), core)
            val kotlin = TaoWe.route(case.optString("envelope_chat_id").takeIf { !case.isNull("envelope_chat_id") }, TaoPayload.Message("x", chat = payload))
            assertEquals(case.toString(), case.getString("route"), kotlin.name.lowercase())
            if (envelope == null && payload == null) assertEquals(TaoWe.Route.DIRECT, kotlin)
        }
        val ids = vectors.getJSONObject("group_ids")
        strings(ids.getJSONArray("valid")).forEach { assertTrue(it, isGroupId(it) && TaoGroups.isGroupId(it)) }
        strings(ids.getJSONArray("invalid")).forEach { assertFalse(it, isGroupId(it) || TaoGroups.isGroupId(it)) }
        val titles = vectors.getJSONObject("titles")
        strings(titles.getJSONArray("valid")).forEach { assertTrue(it, isValidGroupTitle(it)) }
        strings(titles.getJSONArray("invalid")).forEach { assertFalse(it, isValidGroupTitle(it)) }
    }

    // MARK: The model, with real identities

    private val admin = TaoIdentity.generate()
    private val anna = TaoIdentity.generate()
    private val boris = TaoIdentity.generate()
    private val wika = TaoIdentity.generate()
    private val impostor = TaoIdentity.generate()
    private val adminId = admin.publicIdentity().accountId
    private val annaId = anna.publicIdentity().accountId
    private val borisId = boris.publicIdentity().accountId
    private val wikaId = wika.publicIdentity().accountId
    private val groupId = TaoGroupCore.Native.newGroupId()

    private fun signed(revision: Long, members: List<String>, previous: GroupDocument? = null, title: String = "Family", archived: Boolean = false,
                       bot: String? = wikaId, by: TaoIdentity = admin): GroupDocument =
        by.signGroupDocument(GroupDocument(groupId, revision, previous?.let(::groupDocumentHash).orEmpty(), by.publicIdentity().accountId, title, archived,
            members.sorted(), bot, 1_794_000_000_000 + revision * 1_000, ""))

    private fun hint(identity: TaoIdentity, name: String, kind: String = "person"): TaoGroupMember = identity.publicIdentity().let {
        TaoGroupMember(it.accountId, name, kind, it.signingPublicKey, it.encryptionPublicKey, TaoKeyBundle.fromCore(identity.keyBundle(null)))
    }

    private val hints = listOf(hint(admin, "Admin"), hint(anna, "Anna"), hint(boris, "Boris"), hint(wika, "Wika", "bot"))

    private fun keyOf(accountId: String): TaoSignerKey? = hints.firstOrNull { it.accountId == accountId }?.let { TaoSignerKey(it.signingPublicKey) }

    private fun wire(document: GroupDocument, member: Boolean = true, leaves: List<GroupLeave> = emptyList(), after: Long = 100) =
        TaoGroupWire(groupId, member, document, leaves, hints, after)

    private fun check(wire: TaoGroupWire, chain: TaoGroupChain?, applied: TaoGroupRecord?, serverAdmin: String?, own: String = annaId) =
        taoCheckGroup(TaoGroupCore.Native, own, wire, chain, applied, serverAdmin, keyOf = ::keyOf)

    @Test fun aDocumentFromAnotherAdminARollbackOrABrokenPreviousIsNotApplied() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val applied = (check(wire(first), TaoGroupChain(listOf(GroupRevisionRecord(first, 100)), emptyList()), null, null) as TaoGroupOutcome.Applied).record
        assertEquals(first, applied.document)
        assertFalse(applied.foreignAdmin)
        val second = signed(2, listOf(adminId, annaId), first)
        assertTrue(check(wire(second, after = 200), null, applied, adminId) is TaoGroupOutcome.Applied)
        // Rule 4: the same number again, or lower, is a rollback; the next number on another previous does not chain.
        val record2 = (check(wire(second, after = 200), null, applied, adminId) as TaoGroupOutcome.Applied).record
        assertEquals(TaoGroupOutcome.Refused(groupId, GroupDocumentDecision.ROLLBACK), check(wire(first), null, record2, adminId))
        val forked = signed(3, listOf(adminId), first)
        assertEquals(TaoGroupOutcome.Refused(groupId, GroupDocumentDecision.PREVIOUS_MISMATCH), check(wire(forked), null, record2, adminId))
        // Rule 2: the group signed over by another admin.
        val takeover = impostor.signGroupDocument(second.copy(revision = 3, previous = groupDocumentHash(second), adminAccountId = impostor.publicIdentity().accountId, signature = ""))
        val withImpostor = TaoGroupWire(groupId, true, takeover, emptyList(), hints + hint(impostor, "Mallory"), 300)
        assertEquals(TaoGroupOutcome.Refused(groupId, GroupDocumentDecision.OTHER_GROUP_ADMIN),
            taoCheckGroup(TaoGroupCore.Native, annaId, withImpostor, null, record2, adminId) { id -> withImpostor.members.firstOrNull { it.accountId == id }?.let { TaoSignerKey(it.signingPublicKey) } })
        // Rule 1: a key that is not the admin's.
        assertEquals(TaoGroupOutcome.Refused(groupId, GroupDocumentDecision.INVALID),
            taoCheckGroup(TaoGroupCore.Native, annaId, wire(signed(1, listOf(annaId))), null, null, null) { TaoSignerKey(impostor.publicIdentity().signingPublicKey) })
        // Rule 3: a new group from an admin other than the pinned one is kept, with sending paused.
        val foreign = (check(wire(signed(1, listOf(annaId))), null, null, serverAdmin = borisId) as TaoGroupOutcome.Applied).record
        assertTrue(foreign.foreignAdmin)
        assertFalse(foreign.writable)
    }

    @Test fun aLeaveCountsOnlyUnderItsLeaversKeyAndTheChatGoesWithOurOwn() {
        val doc = signed(1, listOf(adminId, annaId, borisId))
        val borisLeaves = boris.signGroupLeave(groupId, 1, 1_794_000_500_000)
        val forged = impostor.signGroupLeave(groupId, 1, 1_794_000_500_000).copy(accountId = borisId)
        val record = (check(wire(doc, leaves = listOf(borisLeaves, forged)), null, null, null) as TaoGroupOutcome.Applied).record
        assertEquals(listOf(borisLeaves), record.leaves)
        assertEquals(listOf(adminId, annaId).sorted(), TaoGroupBook(annaId).membership(record).members)
        assertFalse(record.left)
        // Boris's own device: his statement is there, so the chat goes (on every device of his).
        val his = (check(wire(doc, member = false, leaves = listOf(borisLeaves)), null, null, null, own = borisId) as TaoGroupOutcome.Applied).record
        assertTrue(his.left)
        // The admin's device tidies: Boris goes in a revision of his own.
        assertEquals(setOf(borisId), taoGroupTidy(record))
        val next = taoNextGroupRevision(TaoGroupCore.Native, doc) { it.copy(members = it.members - borisId) }
        assertEquals(2L, next.revision)
        assertEquals(groupDocumentHash(doc), next.previous)
        assertTrue(verifyGroupDocument(admin.signGroupDocument(next), admin.publicIdentity().signingPublicKey, ""))
    }

    // MARK: Retired keys (docs/protocol.md "Retired keys (December 2026)")

    /** `identity` with its keys reissued: the new identity and its chain's JSON. */
    private fun rotated(identity: TaoIdentity): Pair<TaoIdentity, String> {
        val rotation = identity.rotate("""{"devices":[{"device_id":"phone","wipe":null,"device_key":null}],"key_chain":[]}""", "phone")
        return rotation.identity to JSONArray().put(JSONObject(rotation.bodyJson).getJSONObject("rotation")).toString()
    }

    @Test fun aRotatedAdminsGroupIsTheLatestOnlyUnderItsCurrentKeyAndItsAdminSignsItAgain() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val borisLeaves = boris.signGroupLeave(groupId, 1, 1_794_000_500_000)
        val applied = (check(wire(first, leaves = listOf(borisLeaves)), TaoGroupChain(listOf(GroupRevisionRecord(first, 100)), emptyList()), null, null)
            as TaoGroupOutcome.Applied).record
        val (admin2, chain) = rotated(admin)
        val adminNow = TaoSignerKey(admin2.publicIdentity().signingPublicKey, chain)
        fun rotatedKeyOf(accountId: String) = if (accountId == adminId) adminNow else keyOf(accountId)
        fun checkNow(wire: TaoGroupWire, chain: TaoGroupChain?, applied: TaoGroupRecord?) =
            taoCheckGroup(TaoGroupCore.Native, annaId, wire, chain, applied, adminId, keyOf = ::rotatedKeyOf)
        // The revision applied before the rotation stays (`same`); a device that never saw it does not take it as the latest.
        assertTrue(checkNow(wire(first, leaves = listOf(borisLeaves)), null, applied) is TaoGroupOutcome.Applied)
        assertEquals(TaoGroupOutcome.Refused(groupId, GroupDocumentDecision.INVALID), checkNow(wire(first), null, null))
        // A next revision under the retired key, dated before the rotation: refused — and a chain does not prove it either
        // (it is the latest, so it is judged by the strict decision, not as history).
        val stale = signed(2, listOf(adminId, annaId), first)
        val staleChain = TaoGroupChain(listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(stale, 200)), emptyList())
        assertTrue(checkNow(wire(stale, after = 200), null, applied) is TaoGroupOutcome.Refused)
        assertTrue(checkNow(wire(stale, after = 200), staleChain, applied) is TaoGroupOutcome.Refused)
        assertFalse(taoChainProves(TaoGroupCore.Native, groupId, stale, staleChain.revisions, applied.document, ::rotatedKeyOf))
        // The admin's device: due, since the latest is not under its current key; the members less Boris, who left against it.
        assertFalse(taoUnderCurrentKey(TaoGroupCore.Native, first, adminNow))
        val (latest, members) = taoGroupSignAgainMembers(applied, TaoGroupBook(adminId).membership(applied))!!
        assertEquals(first, latest)
        assertEquals(listOf(adminId, annaId).sorted(), members)
        val again = admin2.signGroupAgain(latest, System.currentTimeMillis(), members)
        assertEquals(2L, again.revision)
        assertEquals(groupDocumentHash(first), again.previous)
        assertEquals(first.title, again.title)
        assertEquals(first.botAccountId, again.botAccountId)
        assertTrue(taoUnderCurrentKey(TaoGroupCore.Native, again, adminNow))
        // Signed again, it is the latest on every device: one that applied the first, and one that saw nothing (its chain as
        // history — the first revision under the key of its time — and the latest under the current one).
        val chain2 = TaoGroupChain(listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(again, 200)), emptyList())
        assertEquals(again, (checkNow(wire(again, after = 200), null, applied) as TaoGroupOutcome.Applied).record.document)
        assertEquals(again, (checkNow(wire(again, after = 200), chain2, null) as TaoGroupOutcome.Applied).record.document)
        assertTrue(taoChainProves(TaoGroupCore.Native, groupId, again, chain2.revisions, null, ::rotatedKeyOf))
        // Only the admin signs its own group again.
        assertTrue(runCatching { anna.signGroupAgain(first, System.currentTimeMillis(), null) }.isFailure)
        admin2.close()
    }

    @Test fun aStoredLeaveStaysAfterItsLeaverRotatesAndANewOneNeedsTheCurrentKey() {
        val doc = signed(1, listOf(adminId, annaId, borisId))
        val borisLeaves = boris.signGroupLeave(groupId, 1, 1_794_000_500_000)
        val record = (check(wire(doc, leaves = listOf(borisLeaves)), null, null, null) as TaoGroupOutcome.Applied).record
        assertEquals(listOf(borisLeaves), record.leaves)
        val (boris2, chain) = rotated(boris)
        val (anna2, annaChain) = rotated(anna)
        fun rotatedKeyOf(accountId: String) = when (accountId) {
            borisId -> TaoSignerKey(boris2.publicIdentity().signingPublicKey, chain)
            annaId -> TaoSignerKey(anna2.publicIdentity().signingPublicKey, annaChain)
            else -> keyOf(accountId)
        }
        // Anna's leave under her retired key, dated before her rotation: a statement not stored yet — not taken.
        val annaLeavesOld = anna.signGroupLeave(groupId, 1, 1_794_000_600_000)
        val after = taoCheckGroup(TaoGroupCore.Native, adminId, wire(doc, leaves = listOf(borisLeaves, annaLeavesOld)), null, record, null,
            keyOf = ::rotatedKeyOf) as TaoGroupOutcome.Applied
        // Boris's, stored before he rotated, stays without a check.
        assertEquals(listOf(borisLeaves), after.record.leaves)
        // Under her current key it is.
        val annaLeaves = anna2.signGroupLeave(groupId, 1, System.currentTimeMillis())
        val taken = taoCheckGroup(TaoGroupCore.Native, adminId, wire(doc, leaves = listOf(borisLeaves, annaLeaves)), null, record, null,
            keyOf = ::rotatedKeyOf) as TaoGroupOutcome.Applied
        assertEquals(setOf(borisLeaves, annaLeaves), taken.record.leaves.toSet())
        boris2.close(); anna2.close()
    }

    /**
     * One copy of `payload` from `from` to Anna, as the broker stores it at `sequence`. `sentAt` stands in for the signed
     * time once it is opened (the engine never checks the signature): by default before the day `chat_revision` became
     * required, so a copy naming none goes by the old rule whatever today's date.
     */
    private fun copy(from: TaoIdentity, payload: JSONObject, sequence: Long, envelopeChat: String? = groupId, to: TaoIdentity = anna,
                     sentAt: Long? = LEGACY_SENT_AT): Pair<RemoteEnvelope, TaoPayload> {
        val sealed = from.createMessageEnvelope("phone", to.publicIdentity().accountId, to.publicIdentity().encryptionPublicKey, payload.toString(), "notify", envelopeChat)
        val envelope = RemoteEnvelope(sealed.messageId, sealed.senderAccountId, sealed.senderDeviceId, sealed.recipientAccountId, sealed.sentAt, sealed.nonce,
            sealed.ciphertext, sealed.envelopeSignature, sequence, null, sealed.chatId, sealed.version)
        val opened = TaoWire.decode(to.decryptEnvelope(with(TaoEnvelopeVerification) { envelope.toCore() }))
        return (if (sentAt == null) envelope else envelope.copy(sentAt = sentAt)) to opened
    }

    /** The same, with the plaintext a held copy keeps. */
    private fun opened(from: TaoIdentity, payload: JSONObject, sequence: Long, sentAt: Long = LEGACY_SENT_AT, chat: String = groupId): Triple<RemoteEnvelope, TaoPayload, String> {
        val (envelope, decoded) = copy(from, payload, sequence, envelopeChat = chat, sentAt = sentAt)
        return Triple(envelope, decoded, payload.toString())
    }

    private fun groupEngine(record: TaoGroupRecord): TaoChatEngine = TaoChatEngine(annaId).apply {
        groups.put(record)
        applyGroupChats()
        drainChanges()
    }

    private fun message(id: String, text: String, chat: String = groupId, addressed: List<String> = emptyList()) =
        TaoWire.groupMessagePayload(chat, text, id, addressed)

    @Test fun aGroupCopyLandsOnlyFromAMemberAtItsTimeWithBothMarksAgreeing() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val borisLeaves = boris.signGroupLeave(groupId, 1, 1_794_000_500_000)
        val record = TaoGroupRecord(first, 100, member = true, leaves = listOf(borisLeaves), revisions = listOf(GroupRevisionRecord(first, 100)),
            leaveRecords = listOf(GroupLeaveRecord(borisLeaves, 150)), names = mapOf(borisId to "Boris"))
        val engine = groupEngine(record)
        assertEquals("Family", engine.contact(groupId)?.displayName)
        // A member: lands with its author.
        val (fromBoris, payload) = copy(boris, message("b1", "Hi"), 120)
        assertTrue(engine.ingest(fromBoris, payload, live = true) is TaoIngestResult.Received)
        assertEquals(borisId, engine.message(groupId, "b1")?.authorId)
        assertEquals(1, engine.unreadCount(groupId))
        // The leaver: up to its leave's after_sequence, not after.
        val atLeave = copy(boris, message("b2", "at"), 150)
        assertTrue(engine.ingest(atLeave.first, atLeave.second, live = true) is TaoIngestResult.Received)
        val late = copy(boris, message("b3", "late"), 151)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(late.first, late.second, live = true))
        // Not a member: dropped, as is a copy whose two marks disagree or that names a group nobody knows.
        val stranger = copy(impostor, message("x1", "let me in"), 130)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(stranger.first, stranger.second, live = true))
        val moved = copy(boris, message("x2", "moved", chat = "we"), 125)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(moved.first, moved.second, live = true))
        val unknown = TaoGroupCore.Native.newGroupId()
        val elsewhere = copy(boris, message("x3", "?", chat = unknown), 126, envelopeChat = unknown)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(elsewhere.first, elsewhere.second, live = true))
        assertNull(engine.message(groupId, "b3"))
        // A copy signed by another key than its sender's is no one's: the envelope check drops it before the engine.
        val forged = copy(impostor, message("x4", "as Boris"), 127).first.copy(senderAccountId = borisId)
        assertTrue(TaoEnvelopeVerification.check(forged, boris.publicIdentity().signingPublicKey, TaoKeyChains()) is TaoEnvelopeVerification.Outcome.Failed)
        assertEquals(TaoEnvelopeVerification.Disposition.DROP_ACKED,
            TaoEnvelopeVerification.disposition(TaoEnvelopeVerification.check(forged, boris.publicIdentity().signingPublicKey, TaoKeyChains())))
        // Edits and deletes only from the author.
        val edit = copy(admin, TaoWire.edit("b1", "hacked", chat = groupId), 140)
        engine.ingest(edit.first, edit.second, live = true)
        assertEquals("Hi", engine.message(groupId, "b1")?.text)
        val delete = copy(admin, TaoWire.delete(listOf("b1"), chat = groupId), 141)
        engine.ingest(delete.first, delete.second, live = true)
        assertNotNull(engine.message(groupId, "b1"))
        val own = copy(boris, TaoWire.edit("b1", "Hi all", chat = groupId), 142)
        engine.ingest(own.first, own.second, live = true)
        assertEquals("Hi all", engine.message(groupId, "b1")?.text)
    }

    @Test fun theBotGetsOnlyWhatIsAddressedToItAndTheHistoryWithIt() {
        val doc = signed(1, listOf(adminId, annaId, borisId))
        val record = TaoGroupRecord(doc, 100, member = true, revisions = listOf(GroupRevisionRecord(doc, 100)), names = mapOf(wikaId to "Wika", borisId to "Boris"))
        val book = TaoGroupBook(annaId).apply { put(record) }
        val membership = book.membership(record)
        val core = TaoGroupCore.Native
        // A plain message: people only, our own account among them; the bot never.
        assertEquals(listOf(adminId, annaId, borisId).sorted(), core.recipients(membership, annaId, core.sealsForBot(TaoWire.MESSAGE, emptyList(), wikaId, null)))
        // "@Wika": the bot too, and the message says so.
        val mentioned = taoGroupMentions("@Wika what's the weather?", listOf(wikaId to "Wika", borisId to "Boris"))
        val addressed = core.addressedTo(annaId, mentioned, wikaId, null)
        assertEquals(listOf(wikaId), addressed)
        assertTrue(core.recipients(membership, annaId, core.sealsForBot(TaoWire.MESSAGE, addressed, wikaId, null)).contains(wikaId))
        // docs/client.md "Replies", "Groups": a quote of the bot's message is addressed to it without a mention.
        val quoted = taoGroupReplyMentions(taoGroupMentions("Why so?", listOf(wikaId to "Wika", borisId to "Boris")), TaoReplyTo("w0", wikaId, "Sunny"), wikaId)
        assertEquals(listOf(wikaId), core.addressedTo(annaId, quoted, wikaId, null))
        assertEquals(emptyList<String>(), core.addressedTo(annaId,
            taoGroupReplyMentions(emptyList(), TaoReplyTo("b0", borisId, "Hi"), wikaId), wikaId, null))
        // A reply in the bot's thread is addressed to it without a mention.
        val root = TaoMessage("w1", groupId, "Sunny", 1, 10, false, "received", authorId = wikaId)
        assertEquals(listOf(wikaId), core.addressedTo(annaId, emptyList(), wikaId, root.groupRef(annaId)))
        // The history package: everything since the last message addressed to the bot.
        val messages = listOf(
            TaoMessage("m1", groupId, "old", 1, 1, true, "sent"),
            TaoMessage("m2", groupId, "@Wika hi", 2, 2, true, "sent", addressedTo = listOf(wikaId)),
            TaoMessage("m3", groupId, "news", 3, 3, false, "received", authorId = borisId))
        val history = taoGroupBotHistory(core, annaId, messages, wikaId)
        assertEquals(listOf("m3"), (0 until history.length()).map { history.getJSONObject(it).getString("client_message_id") })
        assertEquals(borisId, history.getJSONObject(0).getString("author_account_id"))
        // missing_account_ids naming someone outside the document gets no copy; nor does the bot.
        assertEquals(listOf(borisId), taoGroupOwed(setOf(borisId, impostor.publicIdentity().accountId, wikaId), membership, setOf(annaId, adminId)))
        assertEquals(emptyList<String>(), taoGroupOwed(setOf(borisId), membership, setOf(borisId)))
    }

    @Test fun aChangedKeyHoldsOnlyThatMembersCopyUntilItIsAccepted() {
        val engine = TaoChatEngine(annaId)
        assertTrue(engine.pinMember(hint(boris, "Boris").offered()))
        assertEquals(boris.publicIdentity().encryptionPublicKey, engine.keysOf(borisId)?.encryptionPublicKey)
        // The broker offers Boris another encryption key without a bundle his own key signed: it is held aside.
        val other = TaoIdentity.generate().publicIdentity().encryptionPublicKey
        engine.pinMember(hint(boris, "Boris").offered().copy(encryptionPublicKey = other, keyBundle = null))
        val pin = checkNotNull(engine.keysOf(borisId))
        assertEquals(boris.publicIdentity().encryptionPublicKey, pin.encryptionPublicKey)
        assertNotNull(pin.pendingKeys)
        assertEquals(listOf(borisId), engine.groups.pendingPins().map { it.accountId })
        assertEquals(1, engine.drainKeyNotices().size)
        // Accept New Key: the held key is the pin, and his copies can go.
        assertEquals(other, engine.acceptMemberKeys(borisId)?.encryptionPublicKey)
        assertNull(engine.keysOf(borisId)?.pendingKeys)
        // A contact's pin is the member's.
        val adminContact = TaoContact(adminId, "Admin", admin.publicIdentity().encryptionPublicKey, admin.publicIdentity().signingPublicKey, "person")
        engine.upsertContact(adminContact)
        assertTrue(engine.pinMember(hint(admin, "Admin").offered()))
        assertNull(engine.groups.pin(adminId))
        assertEquals("Admin", engine.keysOf(adminId)?.displayName)
    }

    @Test fun leavingTakesTheChatAwayAndArchivingMakesItReadOnly() {
        val doc = signed(1, listOf(adminId, annaId, borisId))
        val engine = groupEngine(TaoGroupRecord(doc, 100, member = true, revisions = listOf(GroupRevisionRecord(doc, 100))))
        assertNotNull(engine.contact(groupId))
        val archived = signed(2, listOf(adminId, annaId, borisId), doc, archived = true)
        engine.groups.put(engine.groups.record(groupId)!!.copy(document = archived))
        engine.applyGroupChats()
        assertNotNull(engine.contact(groupId))
        assertFalse(engine.groups.record(groupId)!!.writable)
        engine.groups.put(engine.groups.record(groupId)!!.copy(left = true, member = false))
        engine.applyGroupChats()
        assertNull(engine.contact(groupId))
        assertTrue(engine.drainChanges().removedContacts.contains(groupId))
        // A group the admin manages from outside has no chat.
        val outside = TaoChatEngine(adminId).apply { groups.put(TaoGroupRecord(signed(1, listOf(annaId)), 100, member = false)); applyGroupChats() }
        assertNull(outside.contact(groupId))
    }

    @Test fun systemLinesFollowTheChain() {
        val r1 = signed(1, listOf(adminId, annaId))
        val r2 = signed(2, listOf(adminId, annaId, borisId), r1)
        val r3 = signed(3, listOf(adminId, annaId, borisId), r2, title = "Семья 🏡")
        val r4 = signed(4, listOf(adminId, annaId), r3, title = "Семья 🏡")
        val borisLeaves = boris.signGroupLeave(groupId, 3, 1_794_000_500_000)
        val record = TaoGroupRecord(r4, 400, true, revisions = listOf(r1, r2, r3, r4).mapIndexed { i, d -> GroupRevisionRecord(d, 100L * (i + 1)) },
            leaveRecords = listOf(GroupLeaveRecord(borisLeaves, 350)), names = mapOf(borisId to "Boris"))
        val events = taoGroupEvents(record)
        assertEquals(listOf(TaoGroupEvent.Kind.CREATED, TaoGroupEvent.Kind.JOINED, TaoGroupEvent.Kind.RENAMED, TaoGroupEvent.Kind.LEFT), events.map { it.kind })
        assertEquals(listOf(100L, 200L, 300L, 350L), events.map { it.afterSequence })
        assertEquals(listOf("Boris"), events[1].names)
        assertEquals("Семья 🏡", events[2].title)
    }

    // MARK: The chat's revision in a payload (docs/protocol.md)

    private fun stamped(payload: JSONObject, document: GroupDocument) = TaoWire.stamped(payload, ChatRevision(document.revision, groupDocumentHash(document)))

    @Test fun whatIsSentNamesTheAppliedRevisionAndWeNamesNoneBeforeItsFirstList() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val second = signed(2, listOf(adminId, annaId, borisId), first)
        val engine = groupEngine(TaoGroupRecord(first, 100, member = true, revisions = listOf(GroupRevisionRecord(first, 100))))
        assertEquals(ChatRevision(1, groupDocumentHash(first)), engine.groups.chatRevision(groupId))
        // A send round after the group was read again names the revision read.
        engine.groups.put(TaoGroupRecord(second, 200, member = true, revisions = listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(second, 200))))
        val named = engine.groups.chatRevision(groupId)
        assertEquals(ChatRevision(2, groupDocumentHash(second)), named)
        val payload = TaoWire.stamped(TaoWire.groupMessagePayload(groupId, "Hi", "c1", emptyList()), named)
        assertEquals(JSONObject().put("revision", 2).put("hash", groupDocumentHash(second)).toString(), payload.getJSONObject("chat_revision").toString())
        // What Anna's other members make of it: hers, under the revision they have too.
        assertEquals(ChatRevisionVerdict.ACCEPT, engine.groups.chatRevisionVerdict(groupId, annaId, named, 1_800_000_000_000))
        // We: nothing to name before a signed list is applied, then the list.
        val book = TaoGroupBook(annaId)
        assertNull(book.weChatRevision())
        assertFalse(TaoWire.stamped(TaoWire.weMessagePayload("Hi", "w1"), book.weChatRevision()).has("chat_revision"))
        val we = weSigned(1, listOf(adminId, annaId))
        book.load(emptyList(), emptyList(), TaoGroupMeta(weDocument = we, weRevisions = listOf(GroupRevisionRecord(we, 10))))
        assertEquals(ChatRevision(1, groupDocumentHash(we)), book.weChatRevision())
        // A reaction and an edit carry it as a message does.
        val reaction = TaoWire.decode(TaoWire.stamped(TaoWire.reaction("c1", "👍", add = true, chat = groupId), named).toString()) as TaoPayload.Update
        assertEquals(named, reaction.chatRevision)
    }

    @Test fun aCopyNamingARevisionNotHereWaitsAndGoesInOnceTheGroupIsRead() {
        val first = signed(1, listOf(adminId, annaId))
        val second = signed(2, listOf(adminId, annaId, borisId), first)
        val engine = groupEngine(TaoGroupRecord(first, 100, member = true, revisions = listOf(GroupRevisionRecord(first, 100)),
            names = mapOf(borisId to "Boris")))
        val (envelope, payload, plaintext) = opened(boris, stamped(message("b1", "Hi, I'm new"), second), 210, sentAt = 1_800_000_000_000)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(envelope, payload, live = true, plaintext = plaintext))
        assertNull(engine.message(groupId, "b1"))
        assertEquals(listOf("b1"), engine.groups.shared.held.map { (TaoWire.decode(it.plaintext) as TaoPayload.Message).clientMessageId })
        assertTrue(engine.membersDue)
        assertEquals(listOf(TaoSharedDrop(groupId, borisId, TaoSharedDrop.Kind.HELD)), engine.drainSharedDrops())
        val waiting = engine.groups.shared.events(groupId) { it }
        assertEquals(listOf(TaoGroupEvent.Kind.MESSAGE_WAITING), waiting.map { it.kind })
        assertEquals(209L, waiting.single().afterSequence)
        // The same copy again is held once; the held copy is kept by the store.
        engine.ingest(envelope, payload, live = true, plaintext = plaintext)
        assertEquals(1, engine.groups.shared.held.size)
        assertEquals(engine.groups.shared, engine.drainChanges().groups.shared)
        // The group read again: the copy goes in, with its author, and the line goes.
        engine.groups.put(TaoGroupRecord(second, 200, member = true, revisions = listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(second, 200)),
            names = mapOf(borisId to "Boris")))
        engine.applyGroupChats()
        assertEquals(borisId, engine.message(groupId, "b1")?.authorId)
        assertTrue(engine.groups.shared.held.isEmpty())
        assertTrue(engine.groups.shared.events(groupId) { it }.isEmpty())
        assertEquals(TaoSharedHold(), engine.drainChanges().groups.shared)
    }

    @Test fun aCopyWhoseRevisionNeverComesIsDroppedAfterAWeekWithALine() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val engine = groupEngine(TaoGroupRecord(first, 100, member = true, revisions = listOf(GroupRevisionRecord(first, 100))))
        val ninth = signed(9, listOf(adminId, annaId, borisId), first)
        val now = 1_800_000_000_000
        val (envelope, payload, plaintext) = opened(boris, stamped(message("b1", "from the future"), ninth), 300, sentAt = now)
        engine.ingest(envelope, payload, live = true, now = now, plaintext = plaintext)
        val reaction = opened(boris, stamped(TaoWire.reaction("a1", "👍", add = true, chat = groupId), ninth), 301, sentAt = now)
        engine.ingest(reaction.first, reaction.second, live = true, now = now, plaintext = reaction.third)
        assertEquals(2, engine.groups.shared.held.size)
        engine.releaseHeld(now + TaoSharedHold.KEPT_FOR_MS - 1)
        assertEquals(2, engine.groups.shared.held.size)
        engine.releaseHeld(now + TaoSharedHold.KEPT_FOR_MS)
        assertTrue(engine.groups.shared.held.isEmpty())
        // Only the message draws a line.
        val lines = engine.groups.shared.events(groupId) { it }
        assertEquals(listOf(TaoGroupEvent.Kind.MESSAGE_EXPIRED to 299L), lines.map { it.kind to it.afterSequence })
        assertNull(engine.message(groupId, "b1"))
    }

    @Test fun aRemovedAuthorsOldCopyAndAnOutdatedOneDrawALineAndAMismatchDrawsNone() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val second = signed(2, listOf(adminId, annaId), first)
        val engine = groupEngine(TaoGroupRecord(second, 200, member = true, revisions = listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(second, 200)),
            names = mapOf(borisId to "Boris")))
        // Boris wrote under revision 1 and was removed by revision 2: whenever the broker stored it, it is not shown.
        val removed = opened(boris, stamped(message("b1", "before I was removed"), first), 150, sentAt = 1_800_000_000_000)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(removed.first, removed.second, live = true, plaintext = removed.third))
        // A reaction of his gets no line.
        val reaction = opened(boris, stamped(TaoWire.reaction("a1", "👍", add = true, chat = groupId), first), 151, sentAt = 1_800_000_000_000)
        engine.ingest(reaction.first, reaction.second, live = true, plaintext = reaction.third)
        // After the date: a copy naming no revision is from a TaoS that needs an update.
        val outdated = opened(admin, message("o1", "old app"), 250, sentAt = TAO_CHAT_REVISION_REQUIRED_FROM_MS)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(outdated.first, outdated.second, live = true, plaintext = outdated.third))
        // A hash that is not the revision's: dropped, no line, the group read again.
        val forged = opened(admin, TaoWire.stamped(message("f1", "forged"), ChatRevision(2, "0".repeat(64))), 260, sentAt = 1_800_000_000_000)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(forged.first, forged.second, live = true, plaintext = forged.third))
        assertTrue(engine.membersDue)
        // Before the date the old rule stands: the admin, a member, is shown.
        val legacy = opened(admin, message("l1", "before the date"), 270)
        assertTrue(engine.ingest(legacy.first, legacy.second, live = true, plaintext = legacy.third) is TaoIngestResult.Received)
        val names = mapOf(borisId to "Boris", adminId to "Admin")
        val lines = engine.groups.shared.events(groupId) { names.getValue(it) }
        assertEquals(listOf(TaoGroupEvent.Kind.MESSAGE_REMOVED_FROM_GROUP to listOf("Boris"), TaoGroupEvent.Kind.MESSAGE_OUTDATED to listOf("Admin")),
            lines.map { it.kind to it.names })
        assertEquals(listOf(149L, 249L), lines.map { it.afterSequence })
        assertEquals(listOf(TaoSharedDrop.Kind.REMOVED, TaoSharedDrop.Kind.REMOVED, TaoSharedDrop.Kind.OUTDATED, TaoSharedDrop.Kind.MISMATCH),
            engine.drainSharedDrops().map { it.kind })
        // A line is drawn once per copy, however often it comes, and sits where the copy was stored.
        engine.ingest(removed.first, removed.second, live = false, plaintext = removed.third)
        assertEquals(2, engine.groups.shared.notices.size)
        val timeline = taoTimeline(engine.messages(groupId), null, emptyMap(), events = engine.groups.shared.events(groupId) { names.getValue(it) })
        assertEquals(listOf("system:MESSAGE_REMOVED_FROM_GROUP", "system:MESSAGE_OUTDATED", "l1"),
            timeline.mapNotNull { item ->
                when (item) {
                    is TaoTimelineItem.System -> "system:" + item.event.kind
                    is TaoTimelineItem.Message -> item.message.messageId
                    else -> null
                }
            })
        // Our own copies from another device are not judged.
        val own = copy(anna, stamped(message("a2", "mine"), first), 280, sentAt = 1_800_000_000_000)
        assertTrue(engine.ingest(own.first, own.second, live = true) !is TaoIngestResult.Dropped)
    }

    @Test fun weJudgesByItsSignedListsAndWaitsForOneItHasNotRead() {
        val first = weSigned(1, listOf(adminId, annaId))
        val second = weSigned(2, listOf(adminId, annaId, borisId), first)
        val engine = TaoChatEngine(annaId).apply { load(listOf(TaoWe.contact()), emptyList(),
            groupMeta = TaoGroupMeta(weDocument = first, weRevisions = listOf(GroupRevisionRecord(first, 10)))) }
        val waiting = opened(boris, TaoWire.stamped(TaoWire.weMessagePayload("Hi We", "w1"), ChatRevision(2, groupDocumentHash(second))), 30,
            sentAt = 1_800_000_000_000, chat = TaoWe.CHAT_ID)
        assertEquals(TaoIngestResult.Dropped, engine.ingest(waiting.first, waiting.second, live = true, plaintext = waiting.third))
        assertEquals(listOf(TaoGroupEvent.Kind.MESSAGE_WAITING), engine.groups.shared.events(TaoWe.CHAT_ID) { it }.map { it.kind })
        engine.groups.setMeta(TaoGroupMeta(weDocument = second, weRevisions = listOf(GroupRevisionRecord(first, 10), GroupRevisionRecord(second, 20))))
        engine.applyWeMembership(member = true)
        assertEquals("Hi We", engine.message(TaoWe.CHAT_ID, "w1")?.text)
        // Removed from We: its own line.
        val third = weSigned(3, listOf(adminId, annaId), second)
        engine.groups.setMeta(TaoGroupMeta(weDocument = third, weRevisions = listOf(GroupRevisionRecord(first, 10), GroupRevisionRecord(second, 20),
            GroupRevisionRecord(third, 40))))
        val late = opened(boris, TaoWire.stamped(TaoWire.weMessagePayload("still here?", "w2"), ChatRevision(2, groupDocumentHash(second))), 45,
            sentAt = 1_800_000_000_000, chat = TaoWe.CHAT_ID)
        engine.ingest(late.first, late.second, live = true, plaintext = late.third)
        assertNull(engine.message(TaoWe.CHAT_ID, "w2"))
        assertEquals(listOf(TaoGroupEvent.Kind.MESSAGE_REMOVED_FROM_WE to listOf("Boris")),
            engine.groups.shared.events(TaoWe.CHAT_ID) { if (it == borisId) "Boris" else it }.map { it.kind to it.names })
    }

    @Test fun theWireRoundTrips() {
        val doc = signed(2, listOf(annaId, adminId), signed(1, listOf(adminId)))
        assertEquals(doc, taoGroupDocument(doc.toJson()))
        val leave = anna.signGroupLeave(groupId, 2, 5)
        assertEquals(leave, taoGroupLeave(leave.toJson(), groupId))
        val record = TaoGroupRecord(doc, 7, true, listOf(leave), listOf(GroupRevisionRecord(doc, 7)), listOf(GroupLeaveRecord(leave, 9)),
            mapOf(annaId to "Anna"), setOf(borisId), setOf(adminId), foreignAdmin = true, left = false)
        assertEquals(record, TaoGroupRecord.fromJson(JSONObject(record.toJson().toString())))
        val answer = TaoGroupsAnswer.fromJson(JSONObject().put("revision", 4).put("manager", true).put("admin", hint(admin, "Admin").toJson())
            .put("groups", JSONArray().put(JSONObject().put("group_id", groupId).put("member", true).put("document", doc.toJson())
                .put("leaves", JSONArray().put(leave.toJson().apply { remove("group_id") })).put("members", JSONArray(hints.map { it.toJson() }))
                .put("after_sequence", 42))))
        assertEquals(4L, answer.revision)
        assertTrue(answer.manager)
        assertEquals(adminId, answer.admin?.accountId)
        assertEquals(listOf(leave), answer.groups.single().leaves)
        assertEquals(42L, answer.groups.single().afterSequence)
        assertTrue(taoGroupNeedsChain(answer.groups.single(), null))
        // A payload's addressed_to reads back as it went.
        val payload = TaoWire.decode(message("m", "@Wika hi", addressed = listOf(wikaId)).toString()) as TaoPayload.Message
        assertEquals(listOf(wikaId), payload.addressedTo)
        assertEquals(groupId, payload.chat)
    }

    // MARK: Handing over to a new admin (docs/protocol.md "Handing over to a new admin")

    private val nadia = TaoIdentity.generate()
    private val nadiaId = nadia.publicIdentity().accountId
    private fun handOverKey(accountId: String): TaoSignerKey? =
        if (accountId == nadiaId) TaoSignerKey(nadia.publicIdentity().signingPublicKey) else keyOf(accountId)

    @Test fun aGroupHandedOverFollowsItsNewAdminAndAForgedOneDoesNot() {
        val first = signed(1, listOf(adminId, annaId, borisId))
        val chain1 = TaoGroupChain(listOf(GroupRevisionRecord(first, 100)), emptyList())
        val applied = (taoCheckGroup(TaoGroupCore.Native, annaId, wire(first), chain1, null, null, null, ::handOverKey) as TaoGroupOutcome.Applied).record
        val handed = admin.signHandOver(taoGroupHandOver(TaoGroupCore.Native, applied, TaoGroupCore.Native.membership(first, emptyList(), emptyList()), nadiaId,
            now = first.issuedAt + 10)!!, first)
        val chain2 = TaoGroupChain(listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(handed, 200)), emptyList())
        // The device that applied revision 1: the decision's hand-over, the pin following it.
        val meta = TaoGroupMeta(serverAdmin = adminId)
        val outcome = taoCheckGroup(TaoGroupCore.Native, annaId, wire(handed, after = 200), chain2, applied, meta.pinFor(nadiaId), meta, ::handOverKey)
        val record = (outcome as TaoGroupOutcome.Applied).record
        assertEquals(nadiaId, record.adminAccountId)
        assertFalse(record.foreignAdmin)
        val moved = meta.following(outcome.chain)
        assertEquals(nadiaId, moved.serverAdmin)
        assertEquals(setOf(adminId), moved.formerServerAdmins)
        assertEquals(TaoGroupEvent.Kind.HANDED_OVER, taoGroupEvents(record).last().kind)
        // A device that never saw revision 1: the chain proves the hand-over, and the group is no other admin's.
        val fresh = taoCheckGroup(TaoGroupCore.Native, annaId, wire(handed, after = 200), chain2, null, adminId, meta, ::handOverKey)
        assertEquals(nadiaId, ((fresh as TaoGroupOutcome.Applied).record).adminAccountId)
        assertFalse(fresh.record.foreignAdmin)
        // Without the chain, a hand-over to a device with nothing applied does not verify.
        assertTrue(taoCheckGroup(TaoGroupCore.Native, annaId, wire(handed), null, null, adminId, meta, ::handOverKey) is TaoGroupOutcome.Refused)
        // Signed over by the would-be admin alone: refused.
        val forged = nadia.signGroupDocument(first.copy(revision = 2, previous = groupDocumentHash(first), adminAccountId = nadiaId, signature = ""))
        val forgedChain = TaoGroupChain(listOf(GroupRevisionRecord(first, 100), GroupRevisionRecord(forged, 200)), emptyList())
        assertTrue(taoCheckGroup(TaoGroupCore.Native, annaId, wire(forged), forgedChain, applied, adminId, meta, ::handOverKey) is TaoGroupOutcome.Refused)
        // The previous admin's hand-over moves nobody in.
        assertNull(runCatching { admin.signHandOver(handed.copy(members = (handed.members + nadiaId).sorted(), signature = ""), first) }.getOrNull())
    }

    @Test fun weCopiesCountOnlyFromPeopleTheSignedListsHadInWeAndWeDrawsItsLines() {
        val first = weSigned(1, listOf(adminId, annaId))
        val second = weSigned(2, listOf(adminId, annaId, borisId), first)
        val book = TaoGroupBook(annaId)
        book.load(emptyList(), emptyList(), TaoGroupMeta(weDocument = second, weRevisions = listOf(GroupRevisionRecord(first, 10), GroupRevisionRecord(second, 20))))
        assertTrue("before any list: the broker's word", book.weAuthorWasMember(impostor.publicIdentity().accountId, 5))
        assertFalse("Boris before he was signed in", book.weAuthorWasMember(borisId, 15))
        assertTrue(book.weAuthorWasMember(borisId, 25))
        assertFalse(book.weAuthorWasMember(impostor.publicIdentity().accountId, 25))
        // A device that holds the lists from revision 2 on judges no copy before it.
        book.load(emptyList(), emptyList(), TaoGroupMeta(weDocument = second, weRevisions = listOf(GroupRevisionRecord(second, 20))))
        assertTrue(book.weAuthorWasMember(impostor.publicIdentity().accountId, 15))
        val names = mapOf(borisId to "Boris", annaId to "Anna")
        val third = weSigned(3, listOf(adminId, borisId), second)
        val lines = taoWeEvents(listOf(GroupRevisionRecord(first, 10), GroupRevisionRecord(second, 20), GroupRevisionRecord(third, 30))) { names[it] ?: it }
        assertEquals(listOf(TaoGroupEvent.Kind.WE_JOINED to listOf("Boris"), TaoGroupEvent.Kind.WE_REMOVED to listOf("Anna")), lines.map { it.kind to it.names })
        // We handed over: the decision with the previous admin's key, the frozen state before it.
        assertTrue(TaoGroupMeta(weDocument = third, weServerAdmin = nadiaId).weFrozen)
        val handed = admin.signHandOver(taoWeHandOver(TaoGroupCore.Native, third, TaoWeState(false, emptyList()), nadiaId, now = third.issuedAt + 1), third)
        val checked = taoCheckWe(TaoGroupCore.Native, TaoWeAnswer(TaoWeState(true, emptyList()), handed, hint(nadia, "Nadia")), third, adminId, ::handOverKey)
        assertEquals(handed, checked.document)
        assertEquals(GroupDocumentDecision.HAND_OVER, checked.decision)
    }

    // MARK: We's signed member list (docs/client.md "We's signed member list")

    private fun weSigned(revision: Long, members: List<String>, previous: GroupDocument? = null, by: TaoIdentity = admin, name: String = adminId): GroupDocument {
        val document = GroupDocument(TaoWe.CHAT_ID, revision, previous?.let(::groupDocumentHash).orEmpty(), name, TaoWe.NAME, false, members.sorted(), null,
            1_794_000_000_000 + revision * 1_000, "")
        return if (name == by.publicIdentity().accountId) by.signGroupDocument(document)
            else document.copy(signature = by.signGroupDocument(document.copy(adminAccountId = by.publicIdentity().accountId)).signature)
    }

    private fun weMember(identity: TaoIdentity, name: String) = identity.publicIdentity().let { TaoWeMember(it.accountId, name, it.encryptionPublicKey, it.signingPublicKey) }

    @Test fun aMemberSealsWeOnlyToTheSignedListAndKeepsTheOneItApplied() {
        val members = listOf(weMember(anna, "Anna"), weMember(impostor, "Anna"), weMember(boris, "Boris"))
        val first = weSigned(1, listOf(annaId, borisId))
        val answer = TaoWeAnswer(TaoWeState(true, members), first, hint(admin, "Admin"))
        val checked = taoCheckWe(TaoGroupCore.Native, answer, null, null, ::keyOf)
        assertEquals(first, checked.document)
        assertFalse(checked.refused)
        // The broker named a reader the admin never signed in: no copy for it.
        val state = answer.state.copy(document = checked.document)
        assertEquals(listOf(annaId, borisId), state.sealable().map { it.accountId })
        assertEquals(listOf(borisId), taoWeOwed(setOf(annaId), setOf(borisId, impostor.publicIdentity().accountId), state).map { it.accountId })
        // No list, an older list, or one in the admin's name under another key keeps the applied one.
        assertEquals(first, taoCheckWe(TaoGroupCore.Native, answer.copy(document = null), first, adminId, ::keyOf).document)
        val second = weSigned(2, listOf(annaId), first)
        assertEquals(second, taoCheckWe(TaoGroupCore.Native, answer.copy(document = second), first, adminId, ::keyOf).document)
        val rollback = taoCheckWe(TaoGroupCore.Native, answer.copy(document = first), second, adminId, ::keyOf)
        assertEquals(second, rollback.document)
        assertEquals(GroupDocumentDecision.ROLLBACK, rollback.decision)
        val forged = weSigned(1, listOf(annaId, impostor.publicIdentity().accountId), by = impostor)
        val refused = taoCheckWe(TaoGroupCore.Native, answer.copy(document = forged), null, null, ::keyOf)
        assertNull(refused.document)
        assertTrue(refused.refused)
        val stopped = answer.state.copy(document = refused.document, refused = refused.refused)
        assertTrue(stopped.sendingStopped)
        assertTrue(stopped.sealable().isEmpty())
        // Before any list, the broker's word as before.
        assertEquals(members, TaoWeState(true, members).sealable())
        // A list for another chat, or from an admin other than the pinned one, is not taken.
        assertEquals(GroupDocumentDecision.FOREIGN_ADMIN, taoCheckWe(TaoGroupCore.Native, answer, null, borisId, ::keyOf).decision)
    }

    @Test fun theAdminSignsRemovalsAtOnceAndAsksBeforeAdditions() {
        val list = listOf(TaoWeListEntry(adminId, "Admin"), TaoWeListEntry(annaId, "Anna"))
        val ask = taoWeSigningPlan(TaoGroupCore.Native, list, null, adminId, now = 5) as TaoWePlan.Ask
        assertEquals(setOf(adminId, annaId), ask.question.added.map { it.accountId }.toSet())
        assertTrue(ask.question.addedNames().contains("Anna (${taoShortAccount(annaId)})"))
        val first = admin.signGroupDocument(ask.question.document)
        assertEquals(1L, first.revision)
        assertTrue(verifyGroupDocument(first, admin.publicIdentity().signingPublicKey, ""))
        assertEquals(TaoWePlan.None, taoWeSigningPlan(TaoGroupCore.Native, list, first, adminId))
        val removal = taoWeSigningPlan(TaoGroupCore.Native, list.take(1), first, adminId, now = 1) as TaoWePlan.Sign
        assertEquals(listOf(adminId), removal.document.members)
        assertEquals(groupDocumentHash(first), removal.document.previous)
        assertTrue(removal.document.issuedAt > first.issuedAt)
        val second = admin.signGroupDocument(removal.document)
        assertEquals(GroupDocumentDecision.APPLY, groupDocumentDecision(second, admin.publicIdentity().signingPublicKey, "", first, adminId, null, ""))
        val more = taoWeSigningPlan(TaoGroupCore.Native, list + TaoWeListEntry(borisId, null), second, adminId) as TaoWePlan.Ask
        assertEquals(listOf(annaId, borisId).sorted(), more.question.added.map { it.accountId }.sorted())
        // Another admin's chain is not signed over.
        assertEquals(TaoWePlan.None, taoWeSigningPlan(TaoGroupCore.Native, list, second, annaId))
        // What the device keeps of the signed list survives a relaunch.
        val meta = TaoGroupMeta(serverAdmin = adminId, weDocument = second)
        assertEquals(meta, TaoGroupMeta.fromJson(JSONObject(meta.toJson().toString())))
        val wire = TaoWeAnswer.fromJson(JSONObject().put("chat_id", "we").put("member", false).put("members", JSONArray())
            .put("document", second.toJson()).put("admin", hint(admin, "Admin").toJson()).put("manager", true)
            .put("list", JSONArray().put(JSONObject().put("account_id", annaId).put("display_name", " Anna "))))
        assertEquals(second, wire.document)
        assertTrue(wire.manager)
        assertEquals(listOf(TaoWeListEntry(annaId, "Anna")), wire.list)
        assertTrue(taoWeListCommand(JSONObject().put("type", "we.add")))
        assertFalse(taoWeListCommand(JSONObject().put("type", "files.scan")))
    }

    // MARK: Leftovers of 2b (docs/group-chats.md §6.9)

    @Test fun weMembersArePinnedInTheSharedStoreAndAHeldKeyGetsNoCopy() {
        val engine = TaoChatEngine(annaId)
        val annaMember = weMember(anna, "Anna")
        val borisMember = weMember(boris, "Boris")
        // Before any pin, the list's own keys; our own account always as it is.
        assertEquals(listOf(annaMember, borisMember), taoWeSealTargets(listOf(annaMember, borisMember), annaId) { engine.keysOf(it) })
        // The sync pins Boris in the shared store, as a group member: his copy goes to the pinned key.
        assertTrue(engine.pinMember(borisMember.offered()))
        assertEquals(boris.publicIdentity().encryptionPublicKey, engine.groups.pin(borisId)?.encryptionPublicKey)
        // The broker then names another key for him: it is held aside, and he gets no copy until it is accepted.
        val other = TaoIdentity.generate().publicIdentity().encryptionPublicKey
        engine.pinMember(borisMember.copy(encryptionPublicKey = other).offered())
        assertNotNull(engine.keysOf(borisId)?.pendingKeys)
        assertEquals(listOf(annaId), taoWeSealTargets(listOf(annaMember, borisMember.copy(encryptionPublicKey = other)), annaId) { engine.keysOf(it) }.map { it.accountId })
        engine.acceptMemberKeys(borisId)
        assertEquals(other, taoWeSealTargets(listOf(borisMember), annaId) { engine.keysOf(it) }.single().encryptionPublicKey)
        // A member who is a contact is sealed to the contact's pin, whatever the list says.
        val adminContact = TaoContact(adminId, "Admin", admin.publicIdentity().encryptionPublicKey, admin.publicIdentity().signingPublicKey, "person")
        engine.upsertContact(adminContact)
        val stale = weMember(admin, "Admin").copy(encryptionPublicKey = other)
        assertEquals(admin.publicIdentity().encryptionPublicKey, taoWeSealTargets(listOf(stale), annaId) { engine.keysOf(it) }.single().encryptionPublicKey)
        assertNull(engine.groups.pin(adminId))
    }

    @Test fun aDocumentThatDoesNotVerifyIsCheckedAgainAfterAFreshLookup() = runBlocking {
        val doc = signed(1, listOf(adminId, annaId, borisId))
        // The broker's hint for the admin is not the key that signed the document (it reissued its keys).
        val keys = mutableMapOf(adminId to impostor.publicIdentity().signingPublicKey)
        val applied = mutableListOf<TaoGroupRecord>()
        var checks = 0
        val check: suspend (List<TaoGroupWire>) -> List<Pair<TaoGroupWire, GroupDocumentDecision>> = { wires ->
            checks++
            wires.mapNotNull { wire ->
                when (val outcome = taoCheckGroup(TaoGroupCore.Native, annaId, wire, null, null, null) { id -> keys[id]?.let { TaoSignerKey(it) } }) {
                    is TaoGroupOutcome.Applied -> { applied += outcome.record; null }
                    is TaoGroupOutcome.Refused -> wire to outcome.decision
                }
            }
        }
        val lookups = mutableListOf<String>()
        val refused = taoCheckGroupsWithLookup(listOf(wire(doc)), annaId, check) { id ->
            lookups += id
            keys[id] = admin.publicIdentity().signingPublicKey
            true
        }
        assertEquals(emptyList<Pair<TaoGroupWire, GroupDocumentDecision>>(), refused)
        assertEquals(listOf(adminId), lookups)
        assertEquals(listOf(doc), applied.map { it.document })
        assertEquals(2, checks)
        // A lookup that brings nothing leaves it refused, checked once; a rollback or our own group is never looked up.
        keys[adminId] = impostor.publicIdentity().signingPublicKey
        checks = 0
        lookups.clear()
        val still = taoCheckGroupsWithLookup(listOf(wire(doc)), annaId, check) { id -> lookups += id; false }
        assertEquals(listOf(GroupDocumentDecision.INVALID), still.map { it.second })
        assertEquals(1, checks)
        assertEquals(listOf(adminId), lookups)
        lookups.clear()
        val own = taoCheckGroupsWithLookup(listOf(wire(doc)), adminId, check) { id -> lookups += id; true }
        assertEquals(listOf(GroupDocumentDecision.INVALID), own.map { it.second })
        val rollback = taoCheckGroupsWithLookup(emptyList(), annaId, { listOf(wire(doc) to GroupDocumentDecision.ROLLBACK) }) { id -> lookups += id; true }
        assertEquals(listOf(GroupDocumentDecision.ROLLBACK), rollback.map { it.second })
        assertTrue(lookups.isEmpty())
    }
}
