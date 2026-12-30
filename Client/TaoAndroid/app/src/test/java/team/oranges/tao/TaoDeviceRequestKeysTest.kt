package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "Device request keys" without the core: which refusal is signed again by the other signer,
 * which route the account always signs, and where the bindings are kept.
 */
class TaoDeviceRequestKeysTest {
    private val account = TaoSigning(3, TAO_SIGNER_ACCOUNT)
    private val device = TaoSigning(3, TAO_SIGNER_DEVICE)

    private fun refusal(status: Int, code: String) = TaoServerException(status, "HTTP $status", code)

    @Test fun theOtherSignerOnceForEachRefusal() {
        assertEquals(TaoRetry.DEVICE, taoRetryFor(refusal(401, "device_key_required"), account, canSignAsDevice = true))
        assertEquals(TaoRetry.DEVICE, taoRetryFor(refusal(401, "device_key_required"), TaoSigning(2), canSignAsDevice = true))
        assertNull("no request key, or POST /v1/devices", taoRetryFor(refusal(401, "device_key_required"), account, canSignAsDevice = false))
        assertNull("the device signed already", taoRetryFor(refusal(401, "device_key_required"), device, canSignAsDevice = true))
        assertEquals(TaoRetry.ACCOUNT, taoRetryFor(refusal(401, "device_key_unknown"), device, canSignAsDevice = true))
        assertNull(taoRetryFor(refusal(401, "device_key_unknown"), account, canSignAsDevice = true))
        assertNull(taoRetryFor(refusal(401, "invalid signature"), device, canSignAsDevice = true))
        // The two signer changes share one go; the clock and the canon keep theirs.
        assertEquals(TaoRetry.DEVICE.budget, TaoRetry.ACCOUNT.budget)
        assertTrue(setOf(TaoRetry.CLOCK.budget, TaoRetry.V2.budget, TaoRetry.DEVICE.budget).size == 3)
        assertEquals(TaoRetry.V2, taoRetryFor(refusal(400, "request_v2_required"), TaoSigning(1)))
        assertNull(taoRetryFor(refusal(400, "request_v2_required"), account))
    }

    @Test fun onlyRegisteringADeviceIsAlwaysTheAccounts() {
        assertTrue(taoAccountSignedRoute("POST", "/v1/devices"))
        assertFalse(taoAccountSignedRoute("GET", "/v1/devices"))
        assertFalse(taoAccountSignedRoute("PUT", "/v1/devices/phone/key"))
        assertFalse(taoAccountSignedRoute("POST", "/v1/devices/phone/wiped"))
    }

    @Test fun bindingsArePerOriginAccountAndDeviceAndKeptInTheStore() {
        val kept = HashMap<String, Set<String>>()
        val bindings = TaoDeviceBindings()
        bindings.store = object : TaoDeviceBindingStore {
            override fun boundDevices(accountId: String) = kept[accountId].orEmpty()
            override fun saveBoundDevices(accountId: String, entries: Set<String>) { kept[accountId] = entries }
        }
        bindings.setBound("https://a.example", "alice", "phone", true)
        assertTrue(bindings.isBound("https://a.example", "alice", "phone"))
        assertFalse(bindings.isBound("https://b.example", "alice", "phone"))
        assertFalse(bindings.isBound("https://a.example", "bob", "phone"))
        assertFalse(bindings.isBound("https://a.example", "alice", "mac"))
        assertEquals(setOf("https://a.example phone"), kept["alice"])
        // A relaunch reads them back from the store.
        bindings.store = bindings.store
        assertTrue(bindings.isBound("https://a.example", "alice", "phone"))
        bindings.setBound("https://a.example", "alice", "phone", false)
        assertEquals(emptySet<String>(), kept["alice"])
        // An account that left: its entries went with its preferences.
        bindings.setBound("https://a.example", "alice", "phone", true)
        kept.remove("alice")
        bindings.forget("alice")
        assertFalse(bindings.isBound("https://a.example", "alice", "phone"))
    }

    /** A `key_rotated` for a generation already held only renews the certificate; it needs no chain ("Signed orders"). */
    @Test fun aKeyRotatedForAHeldGenerationOnlyMeansAStaleCertificate() {
        val stale = taoServerErrorOf(401, """{"error":"key_rotated","key_generation":2,"key_chain":[]}""")
        assertEquals(2L, stale.keyGeneration)
        assertTrue(taoCertificateOnlyStale(stale.keyGeneration, held = 2, hasRequestKey = true))
        assertFalse("new keys: the package", taoCertificateOnlyStale(3, held = 2, hasRequestKey = true))
        assertFalse("no request key, no certificate", taoCertificateOnlyStale(2, held = 2, hasRequestKey = false))
        assertFalse(taoCertificateOnlyStale(null, held = 2, hasRequestKey = true))
        assertFalse(taoCertificateOnlyStale(0, held = 2, hasRequestKey = true))
        assertNull(taoServerErrorOf(401, """{"error":"key_rotated"}""").keyGeneration)
    }
}
