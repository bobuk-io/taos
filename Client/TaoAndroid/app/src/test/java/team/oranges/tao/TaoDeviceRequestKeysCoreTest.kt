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
import team.oranges.tao.core.requestOriginData
import team.oranges.tao.core.verifyDeviceKeyV2Data
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.util.Base64

/**
 * docs/protocol.md "Device request keys (schema 41)" and "Request canon v3", docs/client.md "Device request
 * keys" on Android, with tao-core itself: the shared `request_v3` and `device_key_v2` vectors, and the server
 * client against a stand-in broker — who signs (the request key once bound, the account's key before and for
 * `POST /v1/devices`), the one retry with the other signer, the start-up claim, the registration of a new
 * device with its certificate v2, and the rotation's filtering of certificates v2.
 */
class TaoDeviceRequestKeysCoreTest {
    private val vectors = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText())
    private val requestV3 = vectors.getJSONObject("request_v3")
    private val deviceKeyV2 = vectors.getJSONObject("device_key_v2")

    private fun seed(start: Int) = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { ((start + it) % 256).toByte() })

    /** device_key_v2.derivation: alice (s=1, 101) on alice-phone, whose request key is s=80 and package key s=60. */
    private fun alicePhone(): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(1))
        .put("encryption_private_key", seed(101)).put("request_private_key", seed(80)).put("device_private_key", seed(60)).toString())

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map(::getJSONObject)

    // MARK: The vectors

    @Test fun theRequestV3VectorsSignTheSameHere() {
        val alice = alicePhone()
        assertEquals(requestV3.getString("account_id"), alice.publicIdentity().accountId)
        assertEquals(requestV3.getString("device_request_public_key"), alice.requestPublicKey())
        val valid = requestV3.getJSONArray("valid").objects()
        assertEquals(5, valid.size)
        for (case in valid) {
            assertEquals(case.getString("path") to case.getString("query"), taoSignedTarget(case.getString("url")))
            assertEquals(case.getString("host"), requestOriginData(case.getString("host").uppercase().replace("HTTPS", "https") + ":443" + case.getString("url")))
            val signed = alice.signRequestV3(case.getString("host"), case.getString("signer"), case.getString("method"), case.getString("path"),
                case.getString("query"), case.getString("body").toByteArray(Charsets.UTF_8), case.getString("device_id"), case.getLong("timestamp"), case.getString("nonce"))
            assertEquals(case.getString("name"), case.getString("signature"), signed.signature)
        }
        // Each forgery, as it reached the broker, is not what alice's keys sign there.
        val invalid = requestV3.getJSONArray("invalid").objects()
        assertEquals(5, invalid.size)
        for (case in invalid) {
            val asArrived = alice.signRequestV3(case.getString("host"), case.getString("signer"), case.getString("method"), case.getString("path"),
                case.getString("query"), case.getString("body").toByteArray(Charsets.UTF_8), case.getString("device_id"), case.getLong("timestamp"), case.getString("nonce"))
            assertNotEquals(case.getString("name"), case.getString("signature"), asArrived.signature)
        }
    }

    @Test fun theDeviceKeyV2VectorsCheckAndThisDeviceMakesTheSameCertificate() {
        val account = deviceKeyV2.getString("account_id")
        val signer = deviceKeyV2.getString("account_signing_public_key")
        fun checks(case: JSONObject) = verifyDeviceKeyV2Data(account, case.getString("device_id"), case.get("device_key").toString(), signer, 0u)
        val valid = deviceKeyV2.getJSONArray("valid").objects()
        assertEquals(2, valid.size)
        valid.forEach { assertTrue(it.getString("why"), checks(it)) }
        val invalid = deviceKeyV2.getJSONArray("invalid").objects()
        assertEquals(10, invalid.size)
        invalid.forEach { assertFalse(it.getString("why"), checks(it)) }
        val phone = valid.first { it.getString("device_id") == "alice-phone" }.getJSONObject("device_key")
        val made = JSONObject(alicePhone().deviceKeyV2Json("alice-phone", phone.getLong("issued_at")))
        for (key in listOf("version", "request_public_key", "package_public_key", "key_generation", "issued_at", "signature", "request_signature"))
            assertEquals(key, phone.get(key).toString(), made.get(key).toString())
        assertEquals(phone.length(), made.length())
    }

    @Test fun aTransferCarriesNeitherTheDeviceKeyNorTheRequestKey() {
        val alice = alicePhone()
        val link = alice.transferLinkAt("alice-phone", "Phone", "https://chat.example.org", "", 1_790_000_000uL)
        val moved = TaoIdentity.importTransferQrAt(link, 1_790_000_060uL)
        assertFalse(moved.hasRequestKey())
        assertFalse(moved.hasDeviceKey())
        val fresh = moved.withRequestKey()
        assertTrue(fresh.hasRequestKey() && fresh.hasDeviceKey())
        assertNotEquals(alice.requestPublicKey(), fresh.requestPublicKey())
        assertTrue(JSONObject(alice.exportRawJson()).has("request_private_key"))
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

    /** A client of a broker (its own address, so nothing it learns reaches another test) answering `answers` in order. */
    private class Broker(name: String, val identity: TaoIdentity, val device: String, answers: List<Answer>) {
        val answers = answers.toMutableList()
        val requests = mutableListOf<Connection>()
        val url = "https://$name.invalid"
        val memory = TaoAccountMemory()
        val client = TaoServerClient(url, identity, device, memory, openConnection = { uri ->
            Connection(uri, this.answers.getOrElse(requests.size) { Answer(500, "{}") }).also { requests += it }
        })
        val account: String = identity.publicIdentity().accountId
        fun bound() = memory.bindings.isBound(url, account, device)
    }

    private fun info(vararg capabilities: String) =
        Answer(200, JSONObject().put("name", "Test").put("server_time", System.currentTimeMillis() / 1000).put("capabilities", JSONArray(capabilities.toList())).toString())

    private val v3Broker = arrayOf("request-v2", "request-v3", "device-keys-v2", "key-rotation")
    private fun error(status: Int, code: String) = Answer(status, JSONObject().put("error", code).toString())
    private val devices = Answer(200, """{"devices":[],"key_chain":[]}""")

    private fun Connection.signer() = getRequestProperty(TAO_SIGNER_HEADER)

    /** The request `connection` carried, signed again here with its own timestamp and nonce: the same signature, or it was not this signer's. */
    private fun Broker.signedBy(connection: Connection, signer: String) {
        assertEquals("v3", connection.getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
        assertEquals(signer, connection.signer())
        assertEquals(url, connection.getRequestProperty(TAO_HOST_HEADER))
        val again = identity.signRequestV3(url, signer, connection.requestMethod, connection.url.path, connection.url.query.orEmpty(), connection.sent.toByteArray(),
            device, connection.getRequestProperty("x-tao-timestamp").toLong(), connection.getRequestProperty("x-tao-nonce"))
        assertEquals(again.signature, connection.getRequestProperty("x-tao-signature"))
    }

    @Test fun theAccountSignsUntilTheClaimBindsThenTheRequestKey() = runBlocking {
        val broker = Broker("v3-claim", alicePhone(), "alice-phone", listOf(info(*v3Broker), devices, Answer(200, "{}"), devices, Answer(200, "{}")))
        broker.client.serverInfoJson()
        broker.client.devicesJson()
        assertEquals(TaoDeviceClaim.BOUND, broker.client.claimDeviceKey())
        broker.client.devicesJson()
        broker.client.registerDevice("Phone")
        val (_, before, claim, after, register) = broker.requests
        broker.signedBy(before, TAO_SIGNER_ACCOUNT)
        broker.signedBy(claim, TAO_SIGNER_ACCOUNT)
        val certificate = JSONObject(claim.sent.toString(Charsets.UTF_8)).getJSONObject("device_key")
        assertEquals(2, certificate.getInt("version"))
        assertTrue(verifyDeviceKeyV2Data(broker.account, "alice-phone", certificate.toString(), broker.identity.publicIdentity().signingPublicKey, 0u))
        assertTrue(broker.bound())
        broker.signedBy(after, TAO_SIGNER_DEVICE)
        // POST /v1/devices: always the account's key.
        broker.signedBy(register, TAO_SIGNER_ACCOUNT)
    }

    @Test fun deviceKeyRequiredIsSignedAgainOnceByTheRequestKey() = runBlocking {
        val broker = Broker("v3-required", alicePhone(), "alice-phone", listOf(info(*v3Broker), error(401, "device_key_required"), devices))
        broker.client.serverInfoJson()
        broker.client.devicesJson()
        assertEquals(3, broker.requests.size)
        broker.signedBy(broker.requests[1], TAO_SIGNER_ACCOUNT)
        broker.signedBy(broker.requests[2], TAO_SIGNER_DEVICE)
        assertTrue("the binding is remembered", broker.bound())
    }

    @Test fun deviceKeyUnknownIsSignedAgainOnceByTheAccountAndTheBindingForgotten() = runBlocking {
        val broker = Broker("v3-unknown", alicePhone(), "alice-phone", listOf(info(*v3Broker), error(401, "device_key_unknown"), devices))
        broker.memory.bindings.setBound(broker.url, broker.account, "alice-phone", true)
        broker.client.serverInfoJson()
        broker.client.devicesJson()
        broker.signedBy(broker.requests[1], TAO_SIGNER_DEVICE)
        broker.signedBy(broker.requests[2], TAO_SIGNER_ACCOUNT)
        assertFalse(broker.bound())
    }

    @Test fun aSecondSignerRefusalIsAnOrdinaryErrorNeverALoop() = runBlocking {
        val broker = Broker("v3-pingpong", alicePhone(), "alice-phone",
            listOf(info(*v3Broker), error(401, "device_key_required"), error(401, "device_key_unknown"), devices))
        broker.client.serverInfoJson()
        try {
            broker.client.devicesJson()
            fail("the second refusal is the request's answer")
        } catch (error: TaoServerException) {
            assertEquals("device_key_unknown", error.code)
        }
        assertEquals(3, broker.requests.size)
    }

    @Test fun aDeviceWithoutARequestKeyNeverSignsAsTheDevice() = runBlocking {
        val plain = TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(1)).put("encryption_private_key", seed(101)).toString())
        val broker = Broker("v3-plain", plain, "old-phone", listOf(info(*v3Broker), error(401, "device_key_required"), devices))
        broker.client.serverInfoJson()
        try { broker.client.devicesJson(); fail("nothing to sign with") } catch (error: TaoServerException) { assertEquals("device_key_required", error.code) }
        assertEquals(2, broker.requests.size)
        assertEquals(TAO_SIGNER_ACCOUNT, broker.requests[1].signer())
    }

    @Test fun withoutRequestV3TheCanonsAreTheOldOnes() = runBlocking {
        val broker = Broker("v2-only", alicePhone(), "alice-phone", listOf(info("request-v2", "key-rotation"), devices, Answer(200, "{}")))
        broker.client.serverInfoJson()
        broker.client.devicesJson()
        assertEquals("v2", broker.requests[1].getRequestProperty(TAO_SIGNATURE_VERSION_HEADER))
        assertNull(broker.requests[1].signer())
        // A broker without device-keys-v2 gets the v1 certificate, as before.
        assertEquals(TaoDeviceClaim.LEGACY, broker.client.claimDeviceKey())
        val sent = JSONObject(broker.requests[2].sent.toString(Charsets.UTF_8)).getJSONObject("device_key")
        assertFalse(sent.has("version"))
        assertTrue(sent.has("public_key") && sent.has("signature"))
        assertFalse(broker.bound())
    }

    @Test fun aClaimTheRequestKeyCannotAnswerMeansTheIdIsTaken() = runBlocking {
        val broker = Broker("v3-taken", alicePhone(), "alice-phone",
            listOf(info(*v3Broker), error(401, "device_key_required"), error(401, "invalid signature")))
        broker.client.serverInfoJson()
        assertEquals(TaoDeviceClaim.TAKEN, broker.client.claimDeviceKey())
        broker.signedBy(broker.requests[1], TAO_SIGNER_ACCOUNT)
        broker.signedBy(broker.requests[2], TAO_SIGNER_DEVICE)
    }

    @Test fun aBoundDeviceTheBrokerForgotClaimsAgainWithTheAccount() = runBlocking {
        val broker = Broker("v3-reclaim", alicePhone(), "alice-phone", listOf(info(*v3Broker), error(401, "device_key_unknown"), Answer(200, "{}")))
        broker.memory.bindings.setBound(broker.url, broker.account, "alice-phone", true)
        broker.client.serverInfoJson()
        assertEquals(TaoDeviceClaim.BOUND, broker.client.claimDeviceKey())
        broker.signedBy(broker.requests[1], TAO_SIGNER_DEVICE)
        broker.signedBy(broker.requests[2], TAO_SIGNER_ACCOUNT)
        assertTrue(broker.bound())
    }

    @Test fun aNewDeviceRegistersWithItsCertificateAndIsBound() = runBlocking {
        // No server-info read yet: the client asks for it, unsigned, before it registers.
        val broker = Broker("v3-new", alicePhone(), "alice-phone", listOf(info(*v3Broker), Answer(201, "{}"), devices))
        broker.client.registerDevice("Phone")
        assertNull(broker.requests[0].getRequestProperty("x-tao-signature"))
        val register = broker.requests[1]
        broker.signedBy(register, TAO_SIGNER_ACCOUNT)
        val body = JSONObject(register.sent.toString(Charsets.UTF_8))
        assertEquals("alice-phone", body.getString("device_id"))
        assertTrue(verifyDeviceKeyV2Data(broker.account, "alice-phone", body.getJSONObject("device_key").toString(),
            broker.identity.publicIdentity().signingPublicKey, 0u))
        assertTrue(broker.bound())
        broker.client.devicesJson()
        broker.signedBy(broker.requests[2], TAO_SIGNER_DEVICE)
    }

    @Test fun anIdBoundByAnotherInstallationIsSaidAndAnExistingOneIsDone() = runBlocking {
        val broker = Broker("v3-bound-elsewhere", alicePhone(), "alice-phone",
            listOf(info(*v3Broker), error(409, "device_key_bound"), Answer(409, """{"error":"device already exists"}""")))
        try { broker.client.registerDevice("Phone"); fail("taken") } catch (_: TaoDeviceKeyBoundException) { }
        assertFalse(broker.bound())
        broker.client.registerDevice("Phone")
    }

    @Test fun theRotationSealsOnlyToCurrentCertificatesAndRecertifiesThisDevice() {
        val alice = alicePhone()
        val mac = TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(1)).put("encryption_private_key", seed(101))
            .put("request_private_key", seed(70)).put("device_private_key", seed(50)).toString())
        val stale = JSONObject(mac.deviceKeyV2Json("alice-tablet", 1_795_000_000_000)).put("key_generation", 3)
        val answer = JSONObject().put("key_chain", JSONArray()).put("devices", JSONArray()
            .put(JSONObject().put("device_id", "alice-mac").put("wipe", JSONObject.NULL).put("device_key", JSONObject(mac.deviceKeyV2Json("alice-mac", 1_795_000_000_000))))
            .put(JSONObject().put("device_id", "alice-tablet").put("wipe", JSONObject.NULL).put("device_key", stale))
            .put(JSONObject().put("device_id", "alice-old").put("wipe", JSONObject.NULL).put("device_key", JSONObject(mac.deviceKeyJson("alice-old")))))
        val rotation = alice.rotate(answer.toString(), "alice-phone")
        try {
            val body = JSONObject(rotation.bodyJson)
            assertEquals(listOf("alice-tablet"), rotation.leftOut)
            assertEquals(listOf("alice-mac", "alice-old"), body.getJSONArray("packages").objects().map { it.getString("device_id") })
            val own = body.getJSONObject("device_key")
            assertEquals(1, own.getInt("key_generation"))
            assertTrue(verifyDeviceKeyV2Data(alice.publicIdentity().accountId, "alice-phone", own.toString(), rotation.identity.publicIdentity().signingPublicKey, 1u))
            assertEquals(alice.requestPublicKey(), rotation.identity.requestPublicKey())
        } finally {
            rotation.identity.close()
        }
    }
}
