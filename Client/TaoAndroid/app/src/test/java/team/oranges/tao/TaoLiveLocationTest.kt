package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Live locations (docs/protocol.md "Live locations"): the start, the updates, the stop and the phone's cadence. */
class TaoLiveLocationTest {
    private val me = "me-account"
    private val peer = "peer-account"
    private val hour = 60L * 60 * 1000

    private fun engine() = TaoChatEngine(me).apply {
        load(contacts = listOf(TaoContact(peer, "Peer", "peer-key", "peer-sign", "person"), TaoContact(me, "Saved Messages", "me-key", "me-sign", "system")),
            messages = emptyList())
    }

    private var counter = 0
    private fun envelope(sender: String, recipient: String = me) =
        RemoteEnvelope("env-${++counter}", sender, "device", recipient, 1_800_000_000_000L + counter, "nonce", "cipher", "sig", counter.toLong(), null)

    private fun start(id: String, until: Long, syncRecipient: String? = null) = JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE)
        .put("client_message_id", id).put("text", "📍 Live location: 50.45010, 30.52410")
        .put("location", JSONObject().put("latitude", 50.4501).put("longitude", 30.5241).put("captured_at", System.currentTimeMillis())
            .put("live", JSONObject().put("until", until)))
        .apply { syncRecipient?.let { put("sync_recipient_account_id", it) } }.toString()

    private fun move(target: String, seq: Long?, latitude: Double = 50.46, syncRecipient: String? = null) =
        TaoLocationUpdate(target, seq, false, TaoLocation(latitude, 30.53, capturedAt = System.currentTimeMillis())).toJson(syncRecipient).toString()

    private fun stop(target: String, syncRecipient: String? = null) = TaoLocationUpdate(target, null, true, null).toJson(syncRecipient).toString()

    private fun TaoChatEngine.receive(plaintext: String, sender: String = peer, recipient: String = me) =
        ingest(envelope(sender, recipient), TaoWire.decode(plaintext), live = false)

    @Test fun theStartCarriesItsEndAndNeverLastsADay() {
        val json = JSONObject("""{"latitude":50.4501,"longitude":30.5241,"captured_at":1793280000000,"heading_deg":270,"speed_mps":1.3,
            |"live":{"until":1793600000000}}""".trimMargin())
        val start = TaoLocation.fromJson(json)!!
        assertEquals(1793280000000 + TaoLiveLocation.MAX_DURATION_MS, start.live!!.until)
        assertEquals(270.0, start.headingDeg!!, 0.0)
        assertEquals(1.3, start.speedMps!!, 0.0)
        assertTrue(start.isLive(1793280000000))
        assertFalse(start.isLive(1793280000000 + TaoLiveLocation.MAX_DURATION_MS))
        // A broken `live` is an ordinary location; bad motion reads as absent.
        for (broken in listOf(JSONObject().put("until", "soon"), JSONObject())) {
            assertNull(TaoLocation.fromJson(JSONObject().put("latitude", 1).put("longitude", 2).put("live", broken))!!.live)
        }
        val odd = TaoLocation.fromJson(JSONObject().put("latitude", 1).put("longitude", 2).put("heading_deg", 360).put("speed_mps", -1).put("stationary", "yes"))!!
        assertNull(odd.headingDeg); assertNull(odd.speedMps); assertNull(odd.stationary)
    }

    @Test fun theStartGoesOutWithoutTheDevicesOwnRecord() {
        val start = TaoLocation(50.4501, 30.5241, accuracyM = 8.0, live = TaoLiveLocation(1793283600000))
        assertEquals("""{"until":1793283600000}""", start.toJson().getJSONObject("live").toString())
        assertEquals("📍 Live location: 50.45010, 30.52410 (±8 m)", start.fallbackText())
        // seq and stopped are kept with the message and read back from the store.
        val kept = start.copy(live = TaoLiveLocation(1793283600000, seq = 4, stopped = true))
        assertEquals(kept.live, TaoLocation.fromJson(kept.toJson())!!.live)
        val forwarded = kept.forwarded()
        assertNull(forwarded.live)
        assertEquals("📍 50.45010, 30.52410 (±8 m)", forwarded.fallbackText())
    }

    @Test fun anUpdateIsQuietAndSupersedesOnTheBrokerAndTheStopIsNot() {
        val update = TaoLocationUpdate("live-1", 3, false, TaoLocation(50.46, 30.53, live = TaoLiveLocation(5), title = "x"))
        val payload = update.toJson()
        assertEquals("update", payload.getString("state"))
        assertFalse(payload.getJSONObject("location").has("live"))
        assertFalse(payload.getJSONObject("location").has("title"))
        val envelope = TaoWire.withDeletionKeys(JSONObject(), payload)
        assertEquals("live-1", envelope.getString("target_client_message_id"))
        assertEquals("location", envelope.getString("supersede"))
        val stopped = TaoWire.withDeletionKeys(JSONObject(), TaoLocationUpdate("live-1", 4, true, null).toJson())
        assertEquals("live-1", stopped.getString("target_client_message_id"))
        assertFalse(stopped.has("supersede"))
        // What a receiver cannot apply is skipped like an unknown kind.
        assertTrue(TaoWire.decode("""{"version":"v1","kind":"tao-silence-location","target_client_message_id":"l","seq":1,"state":"update"}""") is TaoPayload.Ignored)
        assertTrue(TaoWire.decode("""{"version":"v1","kind":"tao-silence-location","target_client_message_id":"l","state":"update","location":{"latitude":1,"longitude":2}}""") is TaoPayload.Ignored)
        assertTrue(TaoWire.decode("""{"version":"v1","kind":"tao-silence-location","target_client_message_id":"l","seq":1,"state":"paused","location":{"latitude":1,"longitude":2}}""") is TaoPayload.Ignored)
    }

    @Test fun aLiveLocationMovesWithItsAuthorsUpdatesInOrderUntilTheStop() {
        val engine = engine()
        engine.receive(start("live-1", System.currentTimeMillis() + hour))
        engine.receive(move("live-1", 2, latitude = 50.47))
        engine.receive(move("live-1", 1, latitude = 50.46))
        var row = engine.messages(peer).single()
        assertEquals(50.47, row.location!!.latitude, 0.0)
        assertEquals(2L, row.location!!.live!!.seq)
        assertTrue(row.location!!.isLive())
        engine.receive(stop("live-1"))
        engine.receive(move("live-1", 3, latitude = 50.48))
        row = engine.messages(peer).single()
        assertTrue(row.location!!.live!!.stopped)
        assertEquals(50.47, row.location!!.latitude, 0.0)
        assertFalse(row.location!!.isLive())
    }

    @Test fun nobodyButTheAuthorMovesItAndASelfSyncedStopEndsThePhonesShare() {
        val engine = engine()
        val stoppedHere = mutableListOf<String>()
        engine.onOwnLiveLocationStopped = { stoppedHere += it }
        engine.receive(start("mine", System.currentTimeMillis() + hour, syncRecipient = peer), sender = me, recipient = me)
        engine.receive(move("mine", 5))
        engine.receive(stop("mine"))
        var row = engine.messages(peer).single()
        assertTrue(row.outgoing)
        assertEquals(50.4501, row.location!!.latitude, 0.0)
        assertTrue(row.location!!.isLive())
        assertNotNull(engine.ownLiveLocation(peer))
        assertTrue(stoppedHere.isEmpty())
        // Another device of mine stopped it.
        engine.receive(stop("mine", syncRecipient = peer), sender = me, recipient = me)
        row = engine.messages(peer).single()
        assertTrue(row.location!!.live!!.stopped)
        assertEquals(listOf("mine"), stoppedHere)
        assertNull(engine.ownLiveLocation(peer))
    }

    @Test fun aPhoneSendsWhenItMovedOrWaitedLongEnough() {
        val now = 1_793_280_000_000L
        val here = TaoLocation(50.4501, 30.5241, accuracyM = 10.0)
        val near = TaoLocation(50.4502, 30.5241, accuracyM = 10.0)
        val far = TaoLocation(50.4505, 30.5241, accuracyM = 10.0)
        assertTrue(TaoLiveLocation.shouldSend(here, null, null, now))
        assertFalse(TaoLiveLocation.shouldSend(far, here, now - 10_000, now))
        assertTrue(TaoLiveLocation.shouldSend(far, here, now - 20_000, now))
        assertFalse(TaoLiveLocation.shouldSend(near, here, now - 60_000, now))
        assertTrue(TaoLiveLocation.shouldSend(near.copy(stationary = true), here, now - 60_000, now))
        assertTrue(TaoLiveLocation.shouldSend(near, here, now - 301_000, now))
        assertFalse(TaoLiveLocation.shouldSend(far.copy(accuracyM = 100.0), here, now - 60_000, now))
    }

    @Test fun previewsAndNotificationsSayLiveWithoutThePoint() {
        val message = TaoMessage("live-1", peer, "📍 Live location: 50.45010, 30.52410", 1L, 1L, false, "received",
            location = TaoLocation(50.4501, 30.5241, live = TaoLiveLocation(System.currentTimeMillis() + hour)))
        val words = TaoNotificationWords("Photo", "Video", "Voice", "File", { "Contact: $it" }, "📍 Location", { "📍 $it" }, "Secret", "New message")
        assertEquals("📍 Live location", taoNotificationText(message, words))
    }
}
