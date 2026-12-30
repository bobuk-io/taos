package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoWireTest {
    @Test fun plainTextAndForeignJsonAreText() {
        assertEquals("hello", (TaoWire.decode("hello") as TaoPayload.Message).text)
        assertEquals("""{"a":1}""", (TaoWire.decode("""{"a":1}""") as TaoPayload.Message).text)
        assertEquals(TaoPayload.Ignored, TaoWire.decode("""{"version":"v1","kind":"tao-silence-future"}"""))
        assertEquals(TaoPayload.FileGrant, TaoWire.decode("""{"kind":"tao-silence-file-grant"}"""))
    }

    @Test fun aMalformedAttachmentDropsOnlyItself() {
        val payload = JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "caption")
            .put("attachments", JSONArray().put(JSONObject().put("filename", "no kind"))
                .put(JSONObject().put("kind", "file").put("filename", "ok.txt").put("mime_type", "text/plain").put("data", "AA")))
        val message = TaoWire.decode(payload.toString()) as TaoPayload.Message
        assertEquals("caption", message.text)
        assertEquals(listOf("ok.txt"), message.attachments.map { it.filename })
    }

    @Test fun updatesNameTheirTargetAndChat() {
        val reaction = TaoWire.decode(TaoWire.reaction("t", "🔥", add = false, syncRecipientAccountId = "chat", now = 1).toString()) as TaoPayload.Update
        assertEquals(TaoUpdate.Reaction("t", "🔥", add = false, reactedAt = 1), reaction.update)
        assertEquals("chat", reaction.syncRecipientAccountId)
        val edit = TaoWire.decode(TaoWire.edit("t", "fixed", now = 2).toString()) as TaoPayload.Update
        assertEquals(TaoUpdate.Edit("t", "fixed", editedAt = 2), edit.update)
        val read = TaoWire.decode(TaoWire.readReceipt(listOf("a", "b")).toString()) as TaoPayload.Update
        assertEquals(TaoUpdate.Read(listOf("a", "b")), read.update)
    }

    @Test fun aSelfSyncCopyCarriesItsChatAndOriginalSequence() {
        val payload = TaoWire.messagePayload("Hi", "client-1")
        val copy = TaoWire.selfSyncCopy(payload, "peer", 41)
        assertEquals("peer", copy.getString("sync_recipient_account_id"))
        assertEquals(41L, copy.getLong("sync_server_sequence"))
        assertTrue(!payload.has("sync_recipient_account_id"))
        val decoded = TaoWire.decode(copy.toString()) as TaoPayload.Message
        assertEquals("client-1", decoded.clientMessageId)
        assertEquals(41L, decoded.syncServerSequence)
    }

    @Test fun aSendersWordAgainstALinkPreviewTravelsWithTheMessage() {
        fun read(payload: JSONObject) = (TaoWire.decode(payload.toString()) as TaoPayload.Message).noLinkPreview
        val payload = TaoWire.messagePayload("https://example.org", "c", noLinkPreview = true)
        assertEquals(false, payload.get("link_preview"))
        assertTrue(read(payload)); assertTrue(read(TaoWire.selfSyncCopy(payload, "peer", 1)))
        // A forward into a group or We copies it, though nobody makes a preview there.
        assertTrue(read(TaoWire.weMessagePayload("x", "c", noLinkPreview = true))); assertTrue(read(TaoWire.groupMessagePayload("g", "x", "c", emptyList(), noLinkPreview = true)))
        assertFalse(TaoWire.messagePayload("x", "c").has("link_preview"))
        listOf(true, "false", 0, JSONObject.NULL).forEach { assertFalse(read(TaoWire.messagePayload("x", "c").put("link_preview", it))) }
    }

    @Test fun aButtonReplyAndAMiniAppActionTravelInThePayload() {
        val reply = TaoWire.messagePayload("yes", "c", button = TaoMessageButton("Yes", "Yes", "yes"))
        assertEquals("Yes", reply.getJSONObject("button").getString("chat_text"))
        val withApp = JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "Open")
            .put("mini_app_action", JSONObject().put("type", "mini_app").put("title", "Todo").put("instance_id", "abcdefgh12"))
        val decoded = TaoWire.decode(withApp.toString()) as TaoPayload.Message
        assertEquals("abcdefgh12", TaoParsedMessage.parse(decoded.text).buttons.single().miniAppInstanceId)
    }

    @Test fun aButtonPressShowsItsChatTextWhereverItIsDecoded() {
        val pressed = TaoWire.messagePayload("!call keep 4d2547557ca2", "c",
            button = TaoMessageButton("Keep", "Сохрани запись", "!call keep 4d2547557ca2"))
        // The self-sync copy on the account's other devices, and the same payload replayed from history.
        val copy = TaoWire.decode(TaoWire.selfSyncCopy(pressed, "bot", 7).toString()) as TaoPayload.Message
        assertEquals("Сохрани запись", copy.text)
        assertEquals("bot", copy.syncRecipientAccountId)
        val blank = TaoWire.messagePayload("yes", "d", button = TaoMessageButton("Yes", " ", "yes"))
        assertEquals("yes", (TaoWire.decode(blank.toString()) as TaoPayload.Message).text)
        val noChatText = JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "no")
            .put("button", JSONObject().put("title", "No").put("message_text", "no"))
        assertEquals("no", (TaoWire.decode(noChatText.toString()) as TaoPayload.Message).text)
    }

    @Test fun aSecretRequestNeedsItsIdAndPrompt() {
        val request = TaoWire.decode("""{"version":"v1","kind":"tao-silence-secret-request","request_id":"r","prompt":"PIN","placeholder":"0000"}""") as TaoPayload.Message
        assertEquals(TaoSecretRequest("r", "PIN", "0000"), request.secretRequest)
        assertEquals(TaoPayload.Ignored, TaoWire.decode(TaoWire.secretResponse("r", "").toString()))
    }

    /** docs/protocol.md "Messages" (schema 27): a message's envelope names the encrypted files it points at, nothing else does. */
    @Test fun aMessageEnvelopeCarriesTheFileIdsOfItsAttachments() {
        val fileId = "0123456789abcdef0123456789abcdef"
        val blob = TaoBlobDescriptor(fileId, "a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2U", "0".repeat(64), 10)
        val payload = TaoWire.messagePayload("See this", "c1", listOf(TaoAttachment("image", "p.jpg", "image/jpeg", blob = blob),
            TaoAttachment("file", "doc.pdf", "application/pdf", "ZGF0YQ")))
        assertEquals(listOf(fileId), TaoWire.fileIds(payload))
        val envelope = TaoWire.withDeletionKeys(JSONObject().put("message_id", "m1"), payload)
        assertEquals(fileId, envelope.getJSONArray("file_ids").getString(0))
        assertEquals("c1", envelope.getString("client_message_id"))
        assertFalse(envelope.has("push_preview"))
        assertFalse(TaoWire.withDeletionKeys(JSONObject(), TaoWire.messagePayload("Hi", "c2")).has("file_ids"))
        assertEquals(emptyList<String>(), TaoWire.fileIds(TaoWire.readReceipt(listOf("c1"))))
    }

    @Test fun aVideoTravelsWithItsPosterLengthAndSize() {
        val blob = TaoBlobDescriptor("0123456789abcdef0123456789abcdef", TaoBlobCrypto.encode(ByteArray(32)), "c".repeat(64), 7_340_032)
        val video = TaoAttachment("video", "video.mp4", "video/mp4", blob = blob, poster = TaoPoster("image/jpeg", "AAAA"),
            durationMs = 12_480, width = 1280, height = 720)
        val payload = TaoWire.messagePayload("Look", "c1", listOf(video))
        val wire = payload.getJSONArray("attachments").getJSONObject(0)
        assertEquals("", wire.getString("data"))
        assertEquals("image/jpeg", wire.getJSONObject("poster").getString("mime_type"))
        assertEquals(12_480L, wire.getLong("duration_ms"))
        assertEquals(1280, wire.getInt("width"))
        assertEquals(720, wire.getInt("height"))
        assertEquals(video, (TaoWire.decode(payload.toString()) as TaoPayload.Message).attachments.single())
        // An old video (or any file) has none of them, and none go out.
        val plain = TaoAttachment("video", "old.mov", "video/quicktime", "AAAA")
        val plainWire = TaoAttachment.encode(listOf(plain)).getJSONObject(0)
        assertTrue(listOf("poster", "duration_ms", "width", "height").none(plainWire::has))
        assertEquals(plain, TaoAttachment.fromJson(plainWire))
        // A forward is a copy: everything above stays (docs/protocol.md "Video attachments").
        assertEquals(video.copy(blob = null, data = "BBBB"), TaoAttachment.fromJson(video.copy(blob = null, data = "BBBB").toJson()))
    }

    @Test fun videoFieldsThatMakeNoSenseAreLeftOutNotTheVideo() {
        fun decode(extra: JSONObject.() -> Unit) = TaoAttachment.fromJson(JSONObject().put("kind", "video").put("filename", "v.mp4")
            .put("mime_type", "video/mp4").put("data", "").apply(extra))
        val odd = decode {
            put("poster", JSONObject().put("mime_type", "image/jpeg").put("data", ""))
            put("duration_ms", -5); put("width", 0); put("height", "720")
        }
        assertEquals(TaoAttachment("video", "v.mp4", "video/mp4"), odd)
        // A "poster" the size of a photo is no poster.
        assertNull(decode { put("poster", JSONObject().put("data", "A".repeat(TaoPoster.MAX_BYTES / 3 * 4 + 8))) }.poster)
        assertEquals(TaoPoster("image/jpeg", "AAAA"), decode { put("poster", JSONObject().put("data", "AAAA")) }.poster)
        assertEquals(720, decode { put("width", 1280); put("height", 720.0) }.height)
    }

    @Test fun anIamNamesAVideoAvatarButNeverCarriesIt() {
        val video = TaoAvatarVideo("video/mp4", "d".repeat(64), 812_345)
        val iam = TaoWire.iam("Alice", TaoAttachment("image", "avatar.jpg", "image/jpeg", "AAAA"), video)
        assertEquals(setOf("mime_type", "sha256", "size_bytes"), iam.getJSONObject("avatar_video").keys().asSequence().toSet())
        assertEquals(video, (TaoWire.decode(iam.toString()) as TaoPayload.Iam).avatarVideo)
        assertTrue(!TaoWire.iam("Alice", null).has("avatar_video"))
        // Anything but an MP4 of at most 4 MiB named by a SHA-256 is no video avatar.
        for (bad in listOf(video.copy(mimeType = "video/quicktime"), video.copy(sha256 = "D".repeat(64)), video.copy(sha256 = "d".repeat(63)),
                video.copy(sizeBytes = 0), video.copy(sizeBytes = TaoAvatarVideo.MAX_BYTES + 1L))) {
            assertNull(bad.toString(), (TaoWire.decode(TaoWire.iam("Alice", null, bad).toString()) as TaoPayload.Iam).avatarVideo)
        }
    }
}
