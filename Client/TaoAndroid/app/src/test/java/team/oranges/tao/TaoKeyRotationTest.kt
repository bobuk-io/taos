package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "Key rotation" as the app reads the broker: `key_rotation_due` in the inbox, each
 * device's `device_key` and who a rotation would reach, and the erased screen of a device left out.
 * The chain, the package and the rotation themselves are tao-core's and run on the shared vectors
 * there (`cargo test`); without the native core the chain registry keeps nothing.
 */
class TaoKeyRotationTest {
    @Test
    fun the_inbox_says_when_the_keys_are_due() {
        val due = RemoteInbox.fromJson(JSONObject("""{"messages":[],"key_rotation_due":true}""")) { error("no envelopes") }
        assertTrue(due.keyRotationDue)
        val calm = RemoteInbox.fromJson(JSONObject("""{"messages":[]}""")) { error("no envelopes") }
        assertFalse(calm.keyRotationDue)
    }

    @Test
    fun a_rotation_reaches_the_other_devices_with_a_key_that_are_not_being_erased() {
        val list = TaoDeviceList.fromJson(JSONObject("""
            {"devices":[
              {"device_id":"here","label":"Pixel","this_device":true,"device_key":{"public_key":"a","signature":"b"}},
              {"device_id":"mac","label":"MacBook","device_key":{"public_key":"c","signature":"d"}},
              {"device_id":"old","label":"Old phone","device_key":null},
              {"device_id":"lost","label":"Lost","wipe":{"state":"ordered"},"device_key":{"public_key":"e","signature":"f"}}
            ],"wiped":[],"key_chain":[],"key_rotation_due":true}
        """.trimIndent()))
        assertEquals(listOf("mac"), list.keyRecipients.map { it.deviceId })
        // Erase… and Reissue Keys… name the ones left behind, but not the one being erased itself.
        assertEquals(listOf("old"), list.leftBehind().map { it.deviceId })
        assertTrue(list.leftBehind(erasing = list.devices.first { it.deviceId == "old" }).isEmpty())
        // One whose certificate the core does not trust is left behind too (docs/protocol.md "Late devices").
        val late = list.copy(leftOut = setOf("mac", "old"))
        assertTrue(late.keyRecipients.isEmpty())
        assertEquals(listOf("mac", "old"), late.leftBehind().map { it.deviceId })
        assertTrue(list.thisDevice!!.hasDeviceKey)
        assertFalse(list.devices.first { it.deviceId == "old" }.hasDeviceKey)
    }

    @Test
    fun a_device_left_out_shows_its_own_erased_screen() {
        val marker = TaoWipeMarker(TaoWipeMarker.BY_KEYS, 1L)
        assertTrue(marker.byKeys)
        assertFalse(marker.byAdmin)
        assertFalse(TaoWipeMarker(TaoWipeMarker.BY_ACCOUNT, 1L).byKeys)
        assertTrue(TaoWipeMarker(TaoWipeMarker.BY_ADMIN, 1L).byAdmin)
    }

    @Test
    fun a_device_left_out_keeps_its_data_and_asks_instead_of_erasing_itself() {
        // docs/client.md "Key rotation": no package (404) or one the core refuses is the notice, not a wipe.
        assertEquals(TaoKeyPackageFailure.LEFT_OUT, TaoKeyPackageFailure.of(TaoServerException(404, "", "key_package_not_found")))
        assertEquals(TaoKeyPackageFailure.LEFT_OUT, TaoKeyPackageFailure.of(team.oranges.tao.core.CoreException.Operation("bad package")))
        // Offline or a broker hiccup decides nothing.
        assertEquals(TaoKeyPackageFailure.TRANSIENT, TaoKeyPackageFailure.of(java.io.IOException("offline")))
        assertEquals(TaoKeyPackageFailure.TRANSIENT, TaoKeyPackageFailure.of(TaoServerException(500, "", "internal")))
        // "It was me" erases with the keys marker, which reads back as such (wiped_body_keys).
        assertTrue(TaoWipeMarker.fromJson(TaoWipeMarker(TaoWipeMarker.BY_KEYS, 1L).toJson())!!.byKeys)
    }

    @Test
    fun without_the_native_core_no_chain_is_kept() {
        val chains = TaoKeyChains()
        chains.register("account", """[{"generation":1,"signing_public_key":"k"}]""")
        assertNull(chains.chain("account"))
        assertFalse(chains.needsLookup("account", "k"))
    }
}
