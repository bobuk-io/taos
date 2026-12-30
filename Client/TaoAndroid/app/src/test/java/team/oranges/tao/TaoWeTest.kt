package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** We, the server's shared chat (docs/protocol.md "We", docs/client.md "We"). */
class TaoWeTest {
    private val me = "me-account"
    private val anna = "anna-account"
    private val boris = "boris-account"

    private fun engine(we: Boolean = true) = TaoChatEngine(me).apply {
        load(
            contacts = listOfNotNull(
                TaoContact(anna, "Anna", "anna-key", "anna-sign", "person"),
                TaoContact(me, "Saved Messages", "me-key", "me-sign", "system"),
                TaoWe.contact().takeIf { we }
            ),
            messages = emptyList()
        )
    }

    private var counter = 0
    private fun envelope(sender: String, recipient: String = me, chatId: String? = TaoWe.CHAT_ID, sequence: Long? = null, id: String = "env-${++counter}") =
        RemoteEnvelope(id, sender, "device", recipient, 1_800_000_000_000L + counter, "nonce", "cipher", "sig", sequence, null, chatId)

    private fun weText(text: String, clientId: String) = TaoWire.weMessagePayload(text, clientId).toString()

    private fun TaoChatEngine.receive(envelope: RemoteEnvelope, plaintext: String, live: Boolean = true) =
        ingest(envelope, TaoWire.decode(plaintext), live)

    @Test fun theWePayloadSaysWhereItBelongsInsideTheEncryption() {
        val payload = TaoWire.weMessagePayload("Hello, everyone", "c1")
        assertEquals("we", payload.getString("chat"))
        assertEquals("c1", payload.getString("client_message_id"))
        assertEquals(TaoWire.MESSAGE, payload.getString("kind"))
        val decoded = TaoWire.decode(payload.toString()) as TaoPayload.Message
        assertEquals("we", decoded.chat)
        assertEquals("Hello, everyone", decoded.text)
        assertNull((TaoWire.decode(TaoWire.messagePayload("Direct", "c2").toString()) as TaoPayload.Message).chat)
    }

    @Test fun aCopyIsInWeOnlyWhenTheBrokerAndThePayloadBothSaySo() {
        val we = TaoWire.decode(weText("hi", "c1"))
        val direct = TaoWire.decode(TaoWire.messagePayload("hi", "c2").toString())
        assertEquals(TaoWe.Route.WE, TaoWe.route("we", we))
        assertEquals(TaoWe.Route.DIRECT, TaoWe.route(null, direct))
        // Only one side says so: neither the broker nor a member moves a message between chats.
        assertEquals(TaoWe.Route.DROP, TaoWe.route(null, we))
        assertEquals(TaoWe.Route.DROP, TaoWe.route("we", direct))
        // A chat this client does not know, and a We marker on something that is not a message.
        assertEquals(TaoWe.Route.DROP, TaoWe.route("family", direct))
        assertEquals(TaoWe.Route.DROP, TaoWe.route("we", TaoWire.decode(TaoWire.readReceipt(listOf("c1")).toString())))
    }

    @Test fun aWeMessageNamesItsAuthorCountsAsUnreadAndAsksForNoReceipt() {
        val engine = engine()
        val result = engine.receive(envelope(boris, sequence = 4), weText("Bread, anyone?", "c1")) as TaoIngestResult.Received
        assertNull(result.readReceipt)
        val message = engine.messages(TaoWe.CHAT_ID).single()
        assertEquals(boris, message.authorId)
        assertFalse(message.outgoing)
        assertEquals(4L, message.serverSequence)
        assertEquals(1, engine.unreadCount(TaoWe.CHAT_ID))
        // The author is no contact, and none is made of them.
        assertFalse(engine.needsDiscovery(envelope(boris), TaoWire.decode(weText("again", "c2"))))
        assertNull(engine.contact(boris))
    }

    @Test fun aCopyWhoseMarkersDisagreeIsDropped() {
        val engine = engine()
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(anna, chatId = null), weText("sneaky", "c1")))
        assertEquals(TaoIngestResult.Dropped, engine.receive(envelope(anna), TaoWire.messagePayload("sneaky", "c2").toString()))
        assertTrue(engine.messages(TaoWe.CHAT_ID).isEmpty())
        assertTrue(engine.messages(anna).isEmpty())
    }

    @Test fun ourOwnCopyFromAnotherDeviceIsOutgoingAndTheSameMessageShowsOnce() {
        val engine = engine()
        engine.receive(envelope(me, recipient = me, sequence = 7, id = "own-copy"), weText("On my way", "c1"))
        val own = engine.messages(TaoWe.CHAT_ID).single()
        assertTrue(own.outgoing)
        assertNull(own.authorId)
        assertEquals(7L, own.serverSequence)
        // History brings the same copy again, and a copy of another message under the same client id adds nothing.
        engine.receive(envelope(me, recipient = me, sequence = 7, id = "own-copy"), weText("On my way", "c1"), live = false)
        engine.receive(envelope(anna, sequence = 9), weText("Hi", "c2"))
        engine.receive(envelope(anna, sequence = 9, id = "another"), weText("Hi", "c2"))
        assertEquals(listOf("On my way", "Hi"), engine.messages(TaoWe.CHAT_ID).map { it.text })
    }

    @Test fun historyBringsWeBeforeTheListDoes() {
        val engine = engine(we = false)
        engine.receive(envelope(anna, sequence = 2), weText("Old news", "c1"), live = false)
        assertEquals(TaoWe.KIND, engine.contact(TaoWe.CHAT_ID)?.kind)
        assertEquals(listOf("Old news"), engine.messages(TaoWe.CHAT_ID).map { it.text })
    }

    @Test fun leavingWeKeepsAChatWithMessagesAndDropsAnEmptyOne() {
        val empty = engine()
        empty.applyWeMembership(member = false)
        assertNull(empty.contact(TaoWe.CHAT_ID))
        assertTrue(empty.drainChanges().removedContacts.contains(TaoWe.CHAT_ID))

        val read = engine()
        read.receive(envelope(anna), weText("Kept", "c1"))
        read.applyWeMembership(member = false)
        assertEquals(TaoWe.NAME, read.contact(TaoWe.CHAT_ID)?.displayName)
        assertEquals(1, read.messages(TaoWe.CHAT_ID).size)

        val joined = engine(we = false)
        joined.applyWeMembership(member = true)
        assertTrue(joined.chatOrder().any { it.accountId == TaoWe.CHAT_ID })
    }

    @Test fun weIsAChatNotSomebodyToWriteTo() {
        val contacts = listOf(TaoContact(anna, "Anna", "k", "s", "person"), TaoWe.contact())
        val (people, bots) = taoDirectorySections(contacts, "")
        assertEquals(listOf(anna), people.map { it.accountId })
        assertTrue(bots.isEmpty())
        val actions = taoChatRowActions(TaoChatSummary(TaoWe.contact(), null, 0, false))
        assertEquals(listOf(TaoChatRowAction.PIN, TaoChatRowAction.MARK_UNREAD), actions)
    }

    @Test fun theListParsesOnlyForAMember() {
        val listed = TaoWeState.fromJson(JSONObject("""{"chat_id":"we","member":true,"members":[
            {"account_id":"$anna","display_name":"Anna","signing_public_key":"s","encryption_public_key":"e","added_at":1},
            {"account_id":"$me","display_name":null,"signing_public_key":"s2","encryption_public_key":"e2","added_at":2},
            {"account_id":"broken","display_name":"No key"}]}"""))
        assertTrue(listed.member)
        assertEquals(listOf(anna, me), listed.members.map { it.accountId })
        assertNull(listed.members[1].displayName)
        assertEquals(TaoWeState.OUTSIDE, TaoWeState.fromJson(JSONObject("""{"chat_id":"we","member":false,"members":[]}""")))
    }

    @Test fun aMemberIsMissingOnlyWhenEveryRequestLeftItOut() {
        val first = TaoWeSendResult(listOf(TaoWeAccepted("m1", anna, 1)), emptySet(), setOf(boris, me))
        val second = TaoWeSendResult(listOf(TaoWeAccepted("m2", me, 2)), setOf("gone"), setOf(anna, boris))
        val merged = TaoWeSendResult.merge(listOf(first, second))
        assertEquals(setOf(boris), merged.missing)
        assertEquals(setOf("gone"), merged.rejected)
        assertEquals(listOf("m1", "m2"), merged.accepted.map { it.messageId })
        val answer = TaoWeSendResult.fromJson(JSONObject("""{"accepted":[{"message_id":"m","recipient_account_id":"$anna","server_sequence":42,
            "accepted_at_ms":1}],"rejected":[{"message_id":"x","recipient_account_id":"carol","error":"not a member of We"}],
            "missing_account_ids":["$boris"]}"""))
        assertEquals(TaoWeAccepted("m", anna, 42), answer.accepted.single())
        assertEquals(setOf("carol"), answer.rejected)
        assertEquals(setOf(boris), answer.missing)
    }

    @Test fun aSendOwesCopiesOnlyToMembersStillOnTheFreshList() {
        val copies = JSONArray().put(JSONObject().put("recipient_account_id", anna)).put(JSONObject().put("recipient_account_id", me))
        val sentTo = taoWeRecipients(copies)
        assertEquals(setOf(anna, me), sentTo)
        val fresh = TaoWeState(true, listOf(TaoWeMember(anna, "Anna", "e", "s"), TaoWeMember(boris, "Boris", "e", "s"), TaoWeMember(me, null, "e", "s")))
        // Boris joined meanwhile; Carol was named missing but has left since.
        assertEquals(listOf(boris), taoWeOwed(sentTo, setOf(boris, "carol"), fresh).map { it.accountId })
        assertTrue(taoWeOwed(sentTo, setOf(boris), TaoWeState.OUTSIDE).isEmpty())
    }

    @Test fun withoutASignedListOnABrokerThatSignsWeNothingIsSealed() {
        // docs/client.md "We's signed member list": on a broker with `we-signed`, no applied list means nobody is known.
        val fresh = TaoWeState(true, listOf(TaoWeMember(anna, "Anna", "e", "s"), TaoWeMember("ghost", null, "e", "s"), TaoWeMember(me, null, "e", "s")))
        assertTrue(fresh.sealable(signedRequired = true).isEmpty())
        assertTrue(fresh.membershipUnknown(signedRequired = true))
        assertTrue(taoWeOwed(setOf(me), setOf(anna, "ghost"), fresh, signedRequired = true).isEmpty())
        // An older broker keeps the broker's list until a signed one comes; a refused list stops sending either way.
        assertEquals(3, fresh.sealable(signedRequired = false).size)
        assertFalse(fresh.membershipUnknown(signedRequired = false))
        val refused = fresh.copy(refused = true)
        assertTrue(refused.sendingStopped)
        assertFalse(refused.membershipUnknown(signedRequired = true))
        assertTrue(refused.sealable(signedRequired = true).isEmpty())
    }

    @Test fun aWeOutboxEntryIsAnObjectLikeEveryOtherEntrysEnvelope() {
        val copies = JSONArray().put(JSONObject().put("message_id", "a").put("recipient_account_id", anna))
            .put(JSONObject().put("message_id", "b").put("recipient_account_id", me))
        // The outbox reads every entry's envelope as an object before it looks at the entry's role.
        val entry = JSONObject(taoWeOutboxCopies(copies))
        assertEquals(setOf(anna, me), taoWeRecipients(entry.getJSONArray("copies")))
    }

    @Test fun authorsAreNamedByTheListFirstThenContactsThenTheLookup() {
        val names = taoWeAuthorNames(
            members = listOf(TaoWeMember(anna, "Anna from We", "e", "s"), TaoWeMember(boris, null, "e", "s")),
            contacts = listOf(TaoContact(anna, "Anna in my roster", "e", "s", "person"), TaoContact(boris, "Boris", "e", "s", "person"), TaoWe.contact()),
            looked = mapOf("left" to "Somebody who left")
        )
        assertEquals("Anna from We", names[anna])
        assertEquals("Boris", names[boris])
        assertEquals("Somebody who left", names["left"])
        assertFalse(TaoWe.CHAT_ID in names)
    }

    // MARK: Message features in We (schema 22)

    @Test fun aWeMessageCarriesWhatADirectOneDoesButButtons() {
        val photo = TaoAttachment("image", "p.jpg", "image/jpeg",
            blob = TaoBlobDescriptor("0123456789abcdef0123456789abcdef", "a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2U", "a".repeat(64), 3))
        val card = TaoContactCard(anna, "Anna", "person", "s", "e")
        val payload = TaoWire.weMessagePayload("Look", "w1", listOf(photo), threadRootId = "root", forwardedFrom = TaoForwardOrigin(boris, "Boris"), contact = card)
        assertEquals("we", payload.getString("chat"))
        assertFalse(payload.has("button"))
        val decoded = TaoWire.decode(payload.toString()) as TaoPayload.Message
        assertEquals(listOf("p.jpg"), decoded.attachments.map { it.filename })
        assertEquals(photo.blob, decoded.attachments.single().blob)
        assertEquals("root", decoded.threadRootId)
        assertEquals(boris, decoded.forwardedFrom?.accountId)
        assertEquals(card, decoded.contact)
    }

    @Test fun aWeFileIsUploadedForTheChatNotARecipient() {
        val body = JSONObject(taoFileUploadBody(TaoWe.CHAT_ID, byteArrayOf(1, 2, 3)).toString(Charsets.UTF_8))
        assertEquals("we", body.getString("chat_id"))
        assertFalse(body.has("recipient_account_id"))
        assertEquals("AQID", body.getString("ciphertext"))
        assertEquals(anna, JSONObject(taoFileUploadBody(anna, byteArrayOf(1)).toString(Charsets.UTF_8)).getString("recipient_account_id"))
    }

    @Test fun aChangeIsInWeOnlyWhenTheBrokerAndThePayloadBothSaySo() {
        val reaction = TaoWire.decode(TaoWire.reaction("w1", "👍", add = true, chat = TaoWe.CHAT_ID).toString())
        assertEquals(TaoWe.Route.WE, TaoWe.route("we", reaction))
        assertEquals(TaoWe.Route.DROP, TaoWe.route(null, reaction))
        assertEquals(TaoWe.Route.DROP, TaoWe.route("we", TaoWire.decode(TaoWire.edit("w1", "x").toString())))
        assertEquals(TaoWe.Route.DIRECT, TaoWe.route(null, TaoWire.decode(TaoWire.edit("w1", "x").toString())))
    }

    @Test fun threadsReactionsAndEditsWorkInWe() {
        val engine = engine()
        engine.receive(envelope(anna, sequence = 1, id = "anna-root"), weText("Dinner?", "root"))
        engine.receive(envelope(boris, sequence = 2), TaoWire.weMessagePayload("Yes", "r1", threadRootId = "root").toString())
        assertEquals(listOf("root"), engine.messages(TaoWe.CHAT_ID).map { it.messageId })
        assertEquals(listOf("Dinner?", "Yes"), engine.threadMessages(TaoWe.CHAT_ID, "root").map { it.text })
        assertEquals(boris, engine.message(TaoWe.CHAT_ID, "r1")?.authorId)
        // Anyone reacts, ourselves from another device too.
        engine.receive(envelope(boris, sequence = 3), TaoWire.reaction("root", "👍", add = true, chat = TaoWe.CHAT_ID).toString())
        engine.receive(envelope(me, recipient = me, sequence = 4), TaoWire.reaction("root", "👍", add = true, chat = TaoWe.CHAT_ID).toString())
        assertEquals(setOf(boris, me), engine.message(TaoWe.CHAT_ID, "root")?.reactions?.get("👍"))
        // Only the author edits; Boris cannot rewrite Anna's message.
        engine.receive(envelope(boris, sequence = 5), TaoWire.edit("root", "Boris was here", chat = TaoWe.CHAT_ID).toString())
        assertEquals("Dinner?", engine.message(TaoWe.CHAT_ID, "root")?.text)
        engine.receive(envelope(anna, sequence = 6), TaoWire.edit("root", "Dinner at 7?", chat = TaoWe.CHAT_ID).toString())
        assertEquals("Dinner at 7?", engine.message(TaoWe.CHAT_ID, "root")?.text)
        assertTrue(engine.message(TaoWe.CHAT_ID, "root")?.edited == true)
    }

    @Test fun anEditInWeForAMessageNotHereIsNotKeptForLater() {
        val engine = engine()
        // Boris names an id Anna's message will have: nothing is kept for it.
        engine.receive(envelope(boris, sequence = 1), TaoWire.edit("w1", "Forged", chat = TaoWe.CHAT_ID).toString())
        assertTrue(engine.drainChanges().edits.isEmpty())
        engine.receive(envelope(anna, sequence = 2), weText("Real", "w1"), live = false)
        assertEquals("Real", engine.message(TaoWe.CHAT_ID, "w1")?.text)
    }

    @Test fun weHasNoReceiptsOrStreams() {
        val engine = engine()
        engine.receive(envelope(me, recipient = me, sequence = 1), weText("Mine", "w1"))
        val stream = JSONObject().put("version", "v1").put("kind", TaoWire.STREAM).put("target_client_message_id", "w2").put("delta", "x")
            .put("chat", TaoWe.CHAT_ID)
        assertEquals(TaoIngestResult.Applied, engine.receive(envelope(anna, sequence = 2), stream.toString()))
        assertNull(engine.message(TaoWe.CHAT_ID, "w2"))
        val streaming = TaoWire.weMessagePayload("", "w3").put("streaming", true)
        engine.receive(envelope(anna, sequence = 3), streaming.toString())
        assertFalse(engine.message(TaoWe.CHAT_ID, "w3")?.streaming ?: true)
    }

    @Test fun aRowPreviewInWeStartsWithTheAuthor() {
        val words = TaoPreviewWords(typing = "typing…", photo = "Photo", voice = "Voice", video = "Video", file = { it }, message = "Message",
            botStart = "Bot", sayHello = "Hi")
        val message = TaoMessage("c1", TaoWe.CHAT_ID, "Bread, anyone?", 1, 1, false, "received", authorId = boris)
        val preview = taoRowPreview(TaoChatSummary(TaoWe.contact(), message, 1, false), words, author = { if (it == boris) "Boris" else null })
        assertEquals("Boris: Bread, anyone?", preview.text)
    }
}
