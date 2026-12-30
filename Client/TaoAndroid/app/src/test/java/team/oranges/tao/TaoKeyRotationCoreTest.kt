package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.util.Base64

/**
 * docs/client.md "Key rotation" with tao-core itself: the body of `POST /v1/accounts/me/keys/rotate` names every
 * other active device that gets no package in `leave_out` — the broker refuses a rotation that skips one silently —
 * and never a device being erased or this one.
 */
class TaoKeyRotationCoreTest {
    private val alice: TaoIdentity by lazy {
        fun seed(start: Int) = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { ((start + it) % 256).toByte() })
        TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(1)).put("encryption_private_key", seed(101)).toString())
    }

    @Test fun theDevicesLeftOutAreNamed() {
        val devices = """
            {"devices":[
              {"device_id":"phone","wipe":null,"device_key":null},
              {"device_id":"old","wipe":null,"device_key":null},
              {"device_id":"lost","wipe":{"state":"ordered"},"device_key":null}
            ],"key_chain":[]}
        """.trimIndent()
        val rotation = alice.rotate(devices, "phone")
        try {
            val body = JSONObject(rotation.bodyJson)
            assertEquals(listOf("old"), rotation.leftOut)
            assertEquals(1, body.getJSONArray("leave_out").length())
            assertEquals("old", body.getJSONArray("leave_out").getString(0))
            assertEquals(0, body.getJSONArray("packages").length())
        } finally {
            rotation.identity.close()
        }
    }
}
