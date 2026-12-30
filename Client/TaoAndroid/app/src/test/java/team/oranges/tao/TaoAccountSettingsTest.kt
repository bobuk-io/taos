package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * docs/protocol.md "Account Settings" on Android: the shared merge vectors (`settings_merge` of
 * Client/tao-core/tests/vectors/link_preview.json), and the self-sync delegations kept as settings entries
 * (docs/client.md "Delegated Self-Sync").
 */
class TaoAccountSettingsTest {
    private val vectors = JSONObject(File("../../tao-core/tests/vectors/link_preview.json").readText()).getJSONObject("settings_merge")

    @Test fun theSharedMergeVectorsHold() {
        val cases = vectors.getJSONArray("cases")
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val own = case.getString("own_account")
            var entries = emptyMap<String, TaoSettingEntry>()
            val envelopes = case.getJSONArray("envelopes")
            for (e in 0 until envelopes.length()) {
                val envelope = envelopes.getJSONObject(e)
                if (envelope.getString("sender_account_id") != own) continue
                entries = TaoAccountSettings.merge(entries, envelope.optJSONObject("settings"), envelope.getString("sender_device_id"))
            }
            val expect = case.getJSONObject("expect")
            assertEquals(case.getString("name"), expect.keys().asSequence().toSet(), entries.keys)
            for (key in expect.keys()) {
                val want = expect.getJSONObject(key)
                val got = entries.getValue(key)
                assertEquals(case.getString("name"), TaoSettingEntry(want.get("value"), want.getLong("updated_at"), want.getString("device")), got)
            }
        }
    }

    @Test fun aDelegationIsABooleanEntryOfItsOwn() {
        val key = TaoAccountSettings.delegateKey("bot")
        var entries = TaoAccountSettings.set(emptyMap(), key, true, "phone", now = 1_000L)
        assertEquals(setOf("bot"), TaoAccountSettings.delegates(entries))
        // A value that is not a boolean is malformed; a later false revokes; an older true does not bring it back.
        entries = TaoAccountSettings.merge(entries, JSONObject().put(TaoAccountSettings.delegateKey("other"), JSONObject().put("value", "yes").put("updated_at", 5)), "mac")
        assertEquals(setOf("bot"), TaoAccountSettings.delegates(entries))
        entries = TaoAccountSettings.merge(entries, JSONObject().put(key, JSONObject().put("value", false).put("updated_at", 2_000)), "mac")
        assertTrue(TaoAccountSettings.delegates(entries).isEmpty())
        entries = TaoAccountSettings.merge(entries, JSONObject().put(key, JSONObject().put("value", true).put("updated_at", 1_500)), "zz")
        assertTrue(TaoAccountSettings.delegates(entries).isEmpty())
    }

    @Test fun everyEntryIsSentAndKept() {
        val entries = TaoAccountSettings.merge(emptyMap(), JSONObject()
            .put("future_thing", JSONObject().put("value", JSONObject().put("level", 3)).put("updated_at", 7))
            .put(TaoAccountSettings.LINK_PREVIEWS, JSONObject().put("value", false).put("updated_at", 8)), "mac")
        val changed = TaoAccountSettings.set(entries, TaoAccountSettings.delegateKey("bot"), true, "phone", now = 9L)
        val payload = TaoAccountSettings.payload(changed)
        assertEquals("v1", payload.getString("version"))
        assertEquals(TaoAccountSettings.KIND, payload.getString("kind"))
        val settings = payload.getJSONObject("settings")
        assertEquals(setOf("future_thing", TaoAccountSettings.LINK_PREVIEWS, "self_sync_delegate:bot"), settings.keys().asSequence().toSet())
        assertEquals(3, settings.getJSONObject("future_thing").getJSONObject("value").getInt("level"))
        // The payload decodes as settings, never a message; what is kept reads back the same.
        assertTrue(TaoWire.decode(payload.toString()) is TaoPayload.Settings)
        val (back, pending) = TaoAccountSettings.decode(TaoAccountSettings.encode(changed, pendingSend = true))
        assertEquals(changed, back)
        assertTrue(pending)
        // What an earlier version kept says nothing of the history: it is read once more before any link preview.
        assertFalse(TaoAccountSettings.decode(TaoAccountSettings.encode(changed, pendingSend = true)).historyRead)
        assertTrue(TaoAccountSettings.decode(TaoAccountSettings.encode(changed, pendingSend = false, historyRead = true)).historyRead)
        assertEquals(TaoKeptSettings(), TaoAccountSettings.decode("not json"))
    }
}
