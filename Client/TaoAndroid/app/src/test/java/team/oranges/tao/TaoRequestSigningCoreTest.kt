package team.oranges.tao

import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.util.Base64

/**
 * docs/protocol.md "Request canon v2" and "The device's clock" on Android, with tao-core itself: the
 * shared `request_v2` vectors signed by alice's keys here, and the server client against a stand-in
 * broker — v2 only once `server-info` lists `request-v2`, the query signed as it goes out, and one
 * more try, never two, after `400 clock_skew`.
 */
class TaoRequestSigningCoreTest {
    private val vectors = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText()).getJSONObject("request_v2")
    private val device = vectors.getString("device_id")

    /** key_bundle_v2.derivation: alice's seeds are bytes((1 + i) % 256) and bytes((101 + i) % 256). */
    private val alice: TaoIdentity by lazy {
        fun seed(start: Int) = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { ((start + it) % 256).toByte() })
        TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(1)).put("encryption_private_key", seed(101)).toString())
    }

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map(::getJSONObject)

    @Test fun theValidVectorsSignTheSameHereAndSplitAsSent() {
        assertEquals(vectors.getString("account_id"), alice.publicIdentity().accountId)
        val valid = vectors.getJSONArray("valid").objects()
        assertEquals(5, valid.size)
        for (case in valid) {
            assertEquals(case.getString("path") to case.getString("query"), taoSignedTarget(case.getString("url")))
            val signed = alice.signRequestV2(case.getString("method"), case.getString("path"), case.getString("query"),
                case.getString("body").toByteArray(Charsets.UTF_8), device, case.getLong("timestamp"), case.getString("nonce"))
            assertEquals(case.getString("name"), case.getString("signature"), signed.signature)
        }
    }

    @Test fun theTamperedVectorsAreNotWhatAliceSigns() {
        val invalid = vectors.getJSONArray("invalid").objects()
        assertEquals(4, invalid.size)
        for (case in invalid) {
            val body = case.getString("body").toByteArray(Charsets.UTF_8)
            // The request as it reached the broker, signed by alice: never the signature it carries.
            val asArrived = if (case.optString("signature_version") == "v2")
                alice.signRequestV2(case.getString("method"), case.getString("path"), case.getString("query"), body, device, case.getLong("timestamp"), case.getString("nonce"))
            else alice.signRequestAt(case.getString("method"), case.getString("path"), body, device, case.getLong("timestamp"))
            assertNotEquals(case.getString("name"), case.getString("signature"), asArrived.signature)
        }
    }

    // MARK: The server client against a stand-in broker

    private class Answer(val status: Int, val body: String)

    private class Connection(uri: URI, private val answer: Answer) : HttpURLConnection(uri.toURL()) {
        val sent = ByteArrayOutputStream()
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getResponseCode(): Int = answer.status
        override fun getContentType() = "application/json"
        override fun getErrorStream(): InputStream = ByteArrayInputStream(answer.body.toByteArray())
        override fun getInputStream(): InputStream = ByteArrayInputStream(answer.body.toByteArray())
        override fun getOutputStream(): OutputStream = sent
    }

    /** A client of a broker that answers `answers` in order, one per request; `requests` has each connection. */
    private class Broker(name: String, identity: TaoIdentity, device: String, private val answers: List<Answer>) {
        val requests = mutableListOf<Connection>()
        val memory = TaoAccountMemory()
        val client = TaoServerClient("https://$name.invalid", identity, device, memory, openConnection = { uri ->
            Connection(uri, answers.getOrElse(requests.size) { Answer(500, "{}") }).also { requests += it }
        })
    }

    private fun skew(serverTime: Long) = Answer(400, JSONObject().put("error", "clock_skew").put("server_time", serverTime).toString())

    @Test fun aClockSkewIsSignedAgainOnceWithTheCorrectedClockAndANewNonce() = runBlocking {
        val serverTime = System.currentTimeMillis() / 1000 + 3_600
        val broker = Broker("skew-once", alice, device, listOf(skew(serverTime), Answer(200, """{"devices":[]}""")))
        broker.client.devicesJson()
        assertEquals(2, broker.requests.size)
        val (first, second) = broker.requests
        assertNotEquals(first.getRequestProperty("x-tao-nonce"), second.getRequestProperty("x-tao-nonce"))
        val corrected = second.getRequestProperty("x-tao-timestamp").toLong()
        assertTrue("the second try is signed by the broker's clock", kotlin.math.abs(corrected - serverTime) < 5)
        assertTrue(kotlin.math.abs(broker.memory.clock.offsetSeconds - 3_600) < 5)
        // From then on, every request: its envelope times and the transfer QR read the same clock.
        assertTrue(kotlin.math.abs(broker.memory.clock.nowSeconds() - serverTime) < 5)
    }

    @Test fun aSecondClockSkewIsAnOrdinaryErrorNeverALoop() = runBlocking {
        val serverTime = System.currentTimeMillis() / 1000 - 7_200
        val broker = Broker("skew-twice", alice, device, listOf(skew(serverTime), skew(serverTime), Answer(200, "{}")))
        try {
            broker.client.devicesJson()
            fail("the second clock_skew is the request's answer")
        } catch (error: TaoServerException) {
            assertEquals(400, error.status)
            assertEquals("clock_skew", error.code)
            assertEquals(serverTime, error.serverTime)
        }
        assertEquals(2, broker.requests.size)
    }

    @Test fun v2OnlyOnceTheBrokerListsItAndOverTheQueryAsSent() = runBlocking {
        val now = System.currentTimeMillis() / 1000
        val info = { capabilities: List<String> ->
            Answer(200, JSONObject().put("name", "Test").put("server_time", now).put("capabilities", JSONArray(capabilities)).toString())
        }
        val history = Answer(200, """{"messages":[],"server_sequences":{}}""")
        val broker = Broker("v2-capability", alice, device, listOf(history, info(listOf("request-v2")), history, info(emptyList()), history))
        broker.client.historyAround("m-1", limit = 120)
        broker.client.serverInfoJson()
        broker.client.historyAround("m-1", limit = 120)
        broker.client.serverInfoJson()
        broker.client.historyAround("m-1", limit = 120)
        val (before, _, after, _, again) = broker.requests
        assertNull(before.getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
        assertEquals("v2", after.getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
        assertNull(again.getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
        assertEquals("limit=120", after.url.query)
        // What went out is what was signed: the v2 canon over its own path and raw query.
        val expected = alice.signRequestV2("GET", after.url.path, after.url.query, ByteArray(0), device,
            after.getRequestProperty("x-tao-timestamp").toLong(), after.getRequestProperty("x-tao-nonce"))
        assertEquals(expected.signature, after.getRequestProperty("x-tao-signature"))
        val v1 = alice.signRequestAt("GET", before.url.path, ByteArray(0), device, before.getRequestProperty("x-tao-timestamp").toLong())
        assertFalse(v1.signature == after.getRequestProperty("x-tao-signature"))
    }

    @Test fun aBrokerThatTakesOnlyV2GetsTheRequestAgainSignedV2() = runBlocking {
        val broker = Broker("v2-required", alice, device, listOf(Answer(400, """{"error":"request_v2_required"}"""), Answer(200, "{}")))
        broker.client.devicesJson()
        assertEquals(2, broker.requests.size)
        assertNull(broker.requests[0].getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
        assertEquals("v2", broker.requests[1].getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
    }

    @Test fun serverInfoSetsTheOffsetAgainAndASmallOneIsZero() = runBlocking {
        val now = System.currentTimeMillis() / 1000
        val info = { time: Long -> Answer(200, JSONObject().put("server_time", time).put("capabilities", JSONArray()).toString()) }
        val broker = Broker("offset", alice, device, listOf(info(now + 600), info(now + 20)))
        broker.client.serverInfoJson()
        assertTrue(kotlin.math.abs(broker.memory.clock.offsetSeconds - 600) < 5)
        broker.client.serverInfoJson()
        assertEquals(0L, broker.memory.clock.offsetSeconds)
    }

    @Test fun envelopesAndTransfersAreDatedByTheCorrectedClock() {
        val me = alice.publicIdentity()
        val envelope = alice.createMessageEnvelopeAt("pixel", me.accountId, me.encryptionPublicKey, "hello", null, null, 1_790_000_000_000)
        assertEquals(1_790_000_000_000, envelope.sentAt)
        val link = alice.transferLinkAt("pixel", "Pixel", "https://chat.example.org", "", 1_790_000_000uL)
        assertEquals(1_790_000_000uL, team.oranges.tao.core.readTransferPayloadAt(link, 1_790_000_060uL).createdAt)
    }
}
