package team.oranges.tao

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import team.oranges.tao.core.CoreException
import team.oranges.tao.core.TaoIdentity
import team.oranges.tao.core.TaoTransferJoin
import team.oranges.tao.core.TaoTransferOffer
import team.oranges.tao.core.readTransferPayloadAt
import team.oranges.tao.core.transferV2IsLink
import team.oranges.tao.core.transferV2ParseLink
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.security.MessageDigest
import java.util.Base64

/**
 * docs/protocol.md "Account transfer v2" on Android, with tao-core itself: the shared vectors
 * (`Bot/tests/transfer_v2_vectors.json`), both sides' rounds through a stand-in rendezvous — the join, the
 * proof A checks, the code both show, the sealed payload N opens and reads as any transfer — and the
 * broker's refusals as each side says them.
 */
class TaoTransferV2CoreTest {
    private val v = JSONObject(File("../../../Bot/tests/transfer_v2_vectors.json").readText())
    private fun JSONObject.objects(name: String) = getJSONArray(name).let { array -> (0 until array.length()).map(array::getJSONObject) }
    private val b64 = Base64.getUrlEncoder().withoutPadding()

    // MARK: The vectors

    @Test fun linksReadAsTheVectorsSay() {
        for (case in v.getJSONObject("links").objects("valid")) {
            val link = transferV2ParseLink(case.getString("link"))
            assertEquals(v.getString("server"), link.server)
            assertEquals(v.getString("transfer_id"), link.transferId)
        }
        for (case in v.getJSONObject("links").objects("invalid")) {
            try {
                transferV2ParseLink(case.getString("link"))
                fail(case.getString("why"))
            } catch (_: CoreException.Operation) {
            }
        }
        assertTrue(transferV2IsLink(v.getString("link")))
        assertFalse(transferV2IsLink("taos://transfer-account?payload=x"))
        assertEquals(TaoQrPayload.Transfer(v.getString("link")), TaoQrPayload.parse(v.getString("link")))
    }

    @Test fun theOfferMakesTheLinkChecksTheProofAndSealsAsTheVectors() {
        val offer = TaoTransferOffer.fromKeys(v.getString("offer_private_key"), v.getString("secret"))
        val t = v.getString("transfer_id")
        assertEquals(v.getString("offer_public_key"), offer.publicKey())
        assertEquals(v.getString("link"), offer.link(v.getString("server"), t))
        assertTrue(offer.verifyJoin(t, v.getString("join_public_key"), v.getString("label"), v.getString("proof")))
        for (case in v.objects("bad_proofs"))
            assertFalse(case.getString("why"), offer.verifyJoin(t, case.getString("public_key"), case.getString("label"), case.getString("proof")))
        assertEquals("090718", offer.code(v.getString("join_public_key")))
        // The bare base64url body of the payload, as tao-core reads a transfer.
        assertEquals(v.getString("sealed"), offer.sealTransferLinkWithNonce(t, v.getString("join_public_key"), v.getString("plaintext"), v.getString("nonce")))
        assertEquals(v.getString("sealed"),
            offer.sealTransferLinkWithNonce(t, v.getString("join_public_key"), "taos://transfer-account?payload=" + v.getString("plaintext"), v.getString("nonce")))
    }

    @Test fun theJoinAnswersShowsTheCodeAndOpensThePayload() {
        val join = TaoTransferJoin.fromKeys(v.getString("link"), v.getString("join_private_key"), v.getString("fetch_token"))
        assertEquals(v.getString("server"), join.server())
        assertEquals(v.getString("join_public_key"), join.publicKey())
        assertEquals(v.getString("fetch_token_hash"), join.fetchTokenHash())
        assertEquals(v.getString("proof"), join.proof(v.getString("label")))
        val body = JSONObject(join.joinBodyJson(v.getString("label")))
        assertEquals(setOf("public_key", "label", "fetch_token_hash", "proof"), body.keys().asSequence().toSet())
        assertEquals(v.getString("label"), body.getString("label"))
        assertEquals(v.getString("code"), join.code())
        val payload = join.openPayload(v.getString("sealed"))
        assertEquals(v.getString("plaintext"), payload)
        val info = readTransferPayloadAt(payload, v.getLong("check_at").toULong())
        assertEquals(v.getString("server"), info.serverUrl)
        TaoIdentity.importTransferQrAt(payload, v.getLong("check_at").toULong()).close()
    }

    @Test fun badSealedPayloadsNeverOpen() {
        val offer = TaoTransferOffer.fromKeys(v.getString("offer_private_key"), v.getString("secret"))
        for (case in v.objects("bad_sealed")) {
            val join = TaoTransferJoin.fromKeys(offer.link(v.getString("server"), case.getString("transfer_id")), v.getString("join_private_key"), v.getString("fetch_token"))
            try {
                join.openPayload(case.getString("sealed"))
                fail(case.getString("why"))
            } catch (_: CoreException.Operation) {
            }
        }
    }

    // MARK: Both sides through a stand-in rendezvous

    /** The broker's rendezvous as docs/protocol.md says it, in memory: one transfer. */
    private class Rendezvous(val id: String = "rv_1") {
        var state = "waiting"
        var key: String? = null
        var label: String? = null
        var proof: String? = null
        var tokenHash: String? = null
        var sealed: String? = null
        var cancels = 0

        private fun refuse(status: Int, code: String): Nothing = throw TaoServerException(status, "HTTP $status", code)

        private fun open() {
            when (state) {
                "cancelled" -> refuse(410, "transfer_cancelled")
                "delivered" -> refuse(410, "transfer_delivered")
                "expired" -> refuse(410, "transfer_expired")
            }
        }

        val offerApi = object : TaoTransferOfferApi {
            override suspend fun status(transferId: String): TaoTransferStatus {
                if (state == "expired") refuse(410, "transfer_expired")
                return TaoTransferStatus(state, label, key, proof)
            }
            override suspend fun putPayload(transferId: String, sealed: String) {
                open()
                if (state != "joined") refuse(409, "transfer_not_joined")
                this@Rendezvous.sealed = sealed
                state = "sealed"
            }
            override suspend fun cancel(transferId: String) {
                cancels++
                if (state != "delivered") { state = "cancelled"; sealed = null }
            }
        }

        val joinApi = object : TaoTransferJoinApi {
            override suspend fun join(transferId: String, bodyJson: String) {
                if (transferId != id) refuse(404, "transfer_not_found")
                open()
                val body = JSONObject(bodyJson)
                if (key != null && key != body.getString("public_key")) refuse(409, "transfer_taken")
                key = body.getString("public_key"); label = body.getString("label"); proof = body.getString("proof")
                tokenHash = body.getString("fetch_token_hash")
                state = "joined"
            }
            override suspend fun fetch(transferId: String, token: String): JSONObject {
                open()
                val hash = MessageDigest.getInstance("SHA-256").digest(token.toByteArray()).joinToString("") { "%02x".format(it) }
                if (hash != tokenHash) refuse(403, "transfer_token_invalid")
                if (state != "sealed") return JSONObject().put("state", state)
                state = "delivered"
                return JSONObject().put("state", "sealed").put("sealed", sealed).also { sealed = null }
            }
        }
    }

    private val payloadLink = "taos://transfer-account?payload=" + v.getString("plaintext")

    private fun offered(rendezvous: Rendezvous, server: String = v.getString("server"), payload: String = payloadLink): TaoTransferOfferV2 {
        val offer = TaoTransferOffer()
        return TaoTransferOfferV2(rendezvous.id, offer.link(server, rendezvous.id), Long.MAX_VALUE, offer, rendezvous.offerApi,
            payload = { payload }, pollMillis = 1, now = { 0L })
    }

    @Test fun theAccountMovesWhenTheCodesMatchAndAddIsPressed() = runBlocking {
        val rendezvous = Rendezvous()
        val offer = offered(rendezvous)
        val receive = TaoTransferReceiveV2(TaoTransferJoin(offer.link), rendezvous.joinApi, pollMillis = 1)
        val code = receive.join("Pixel 9")
        assertEquals("Pixel 9", rendezvous.label)
        // A sees the join, checks its proof and shows the same code.
        val polling = launch(Dispatchers.Default) { offer.run() }
        val asking = asked(offer)
        assertEquals(code, asking.code)
        assertEquals("Pixel 9", asking.label)
        offer.add()
        assertEquals("sealed", rendezvous.state)
        val payload = receive.payload()
        assertEquals(v.getString("plaintext"), payload)
        polling.join()
        assertEquals(TaoTransferOfferV2.Phase.Delivered("Pixel 9"), offer.phase.value)
        assertEquals(0, rendezvous.cancels)
    }

    /** The question A asks, once its polling has seen the join (at most 5 s). */
    private suspend fun asked(offer: TaoTransferOfferV2): TaoTransferOfferV2.Phase.Asking =
        withTimeout(5_000) { offer.phase.first { it is TaoTransferOfferV2.Phase.Asking } as TaoTransferOfferV2.Phase.Asking }

    @Test fun aJoinWhoseProofFailsIsSomebodyElsesAndNothingIsSent() = runBlocking {
        val rendezvous = Rendezvous()
        val offer = offered(rendezvous)
        // Somebody who has the transfer id but not the secret: the proof is not the secret's.
        val other = TaoTransferJoin(TaoTransferOffer().link(v.getString("server"), rendezvous.id))
        rendezvous.joinApi.join(rendezvous.id, other.joinBodyJson("Thief"))
        offer.run()
        assertEquals(TaoTransferOfferV2.Phase.Ended(TaoTransferV2Failure.BAD_PROOF), offer.phase.value)
        assertEquals(1, rendezvous.cancels)
        assertNull(rendezvous.sealed)
    }

    @Test fun theSecondJoinIsTakenAndCancelAndExpiryAreSaid() = runBlocking {
        val rendezvous = Rendezvous()
        val offer = offered(rendezvous)
        TaoTransferReceiveV2(TaoTransferJoin(offer.link), rendezvous.joinApi).join("First")
        try {
            TaoTransferReceiveV2(TaoTransferJoin(offer.link), rendezvous.joinApi).join("Second")
            fail("a second join")
        } catch (error: TaoTransferV2Exception) {
            assertEquals(TaoTransferV2Failure.TAKEN, error.failure)
        }
        // A's Cancel: the waiting side hears it.
        val waiting = TaoTransferReceiveV2(TaoTransferJoin.fromKeys(offer.link, Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { 7 }), "t"), rendezvous.joinApi)
        offer.cancel()
        assertEquals(TaoTransferOfferV2.Phase.Ended(null), offer.phase.value)
        try {
            waiting.payload()
            fail("cancelled")
        } catch (error: TaoTransferV2Exception) {
            assertEquals(TaoTransferV2Failure.CANCELLED, error.failure)
        }
        // Past its ten minutes, by A's own clock: the rendezvous is cancelled and the code goes.
        val late = Rendezvous()
        val expired = TaoTransferOfferV2(late.id, "link", 10L, TaoTransferOffer(), late.offerApi, payload = { payloadLink }, pollMillis = 1, now = { 11L })
        expired.run()
        assertEquals(TaoTransferOfferV2.Phase.Ended(TaoTransferV2Failure.EXPIRED), expired.phase.value)
        assertEquals(1, late.cancels)
        assertEquals(TaoTransferV2Failure.EXPIRED, TaoTransferV2Failure.of(TaoServerException(404, "x", "transfer_not_found")))
    }

    @Test fun aPayloadForAnotherServerThanTheLinkDoesNotComeThrough() = runBlocking {
        val rendezvous = Rendezvous()
        // The link names another server than the payload's server_url.
        val offer = offered(rendezvous, server = "https://other.example.org")
        val receive = TaoTransferReceiveV2(TaoTransferJoin(offer.link), rendezvous.joinApi, pollMillis = 1)
        receive.join("Pixel")
        val polling = launch(Dispatchers.Default) { offer.run() }
        asked(offer)
        offer.add()
        try {
            receive.payload()
            fail("another server")
        } catch (error: TaoTransferV2Exception) {
            assertEquals(TaoTransferV2Failure.NOT_OPENED, error.failure)
        }
        polling.cancelAndJoin()
    }

    // MARK: The broker's routes as the client sends them

    private class Connection(uri: URI, private val status: Int, private val body: String) : HttpURLConnection(uri.toURL()) {
        val sent = ByteArrayOutputStream()
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getResponseCode(): Int = status
        override fun getErrorStream(): InputStream = ByteArrayInputStream(body.toByteArray())
        override fun getInputStream(): InputStream = ByteArrayInputStream(body.toByteArray())
        override fun getOutputStream(): OutputStream = sent
    }

    @Test fun theJoiningRoutesAreUnsignedAndTheirRefusalsAreRead() = runBlocking {
        val connections = mutableListOf<Connection>()
        val answers = ArrayDeque(listOf(200 to "{}", 200 to """{"state":"joined"}""", 409 to """{"error":"transfer_taken"}"""))
        val api = TaoServerClient.transferJoinApi("https://chat.example.org") { uri ->
            val (status, body) = answers.removeFirst()
            Connection(uri, status, body).also { connections += it }
        }
        api.join("rv_1", """{"label":"x"}""")
        assertEquals("joined", api.fetch("rv_1", "tok-en_1").getString("state"))
        try {
            api.join("rv_1", "{}")
            fail("taken")
        } catch (error: TaoServerException) {
            assertEquals(TaoTransferV2Failure.TAKEN, TaoTransferV2Failure.of(error))
        }
        assertEquals("https://chat.example.org/v1/transfers/rv_1/join", connections[0].url.toString())
        assertEquals("POST", connections[0].requestMethod)
        assertEquals("""{"label":"x"}""", connections[0].sent.toString(Charsets.UTF_8))
        assertNull(connections[0].getRequestProperty("x-tao-signature"))
        assertEquals("https://chat.example.org/v1/transfers/rv_1/payload?token=tok-en_1", connections[1].url.toString())
        assertEquals("GET", connections[1].requestMethod)
    }

    @Test fun theV1CodeIsOfferedOnlyWhereTheBrokerHasNoTransferV2() {
        assertEquals(true, taoOffersTransferV2(setOf("request-v3", TAO_TRANSFER_V2)))
        assertEquals(false, taoOffersTransferV2(setOf("request-v3")))
        assertNull(taoOffersTransferV2(null))
        assertEquals("090 718", taoTransferCodeShown("090718"))
        assertEquals("Pixel", taoTransferLabel("Pi\u0007xel\n"))
        val long = "😀".repeat(70)
        assertEquals(64, taoTransferLabel(long).let { it.codePointCount(0, it.length) })
        assertEquals("Android", taoTransferLabel("\u0000"))
    }
}
