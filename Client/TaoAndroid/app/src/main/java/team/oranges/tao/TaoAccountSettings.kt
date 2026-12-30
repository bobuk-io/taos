package team.oranges.tao

import org.json.JSONObject

/** One account setting as this device holds it (docs/protocol.md "Account Settings"): its JSON value, when it was set, and by which device. */
internal data class TaoSettingEntry(val value: Any, val updatedAt: Long, val device: String) {
    override fun equals(other: Any?): Boolean =
        other is TaoSettingEntry && updatedAt == other.updatedAt && device == other.device && valueText == other.valueText
    override fun hashCode(): Int = (valueText.hashCode() * 31 + updatedAt.hashCode()) * 31 + device.hashCode()

    /** The value as JSON text, for comparing and storing. */
    val valueText: String get() = JSONObject().put("v", value).toString()
}

/**
 * docs/protocol.md "Account Settings", docs/client.md "Account settings": the settings that belong to the account,
 * sent to its own devices as `tao-silence-settings` in a self-sync envelope and merged entry by entry: link previews,
 * YouTube in the app, and the self-sync delegations this account granted (`self_sync_delegate:<id>`, docs/client.md
 * "Delegated Self-Sync"). Every other entry is kept as it is, so it goes on unchanged.
 */
internal object TaoAccountSettings {
    const val KIND = "tao-silence-settings"
    const val LINK_PREVIEWS = "link_previews"
    const val YOUTUBE_IN_APP = "youtube_in_app"
    /** `self_sync_delegate:<delegate account id>`: true while this account lets that bot write its own side of their chat. */
    const val DELEGATE_PREFIX = "self_sync_delegate:"

    /** A key whose value must be a boolean; an entry with another type is malformed and skipped. */
    fun isBooleanKey(key: String): Boolean = key == LINK_PREVIEWS || key == YOUTUBE_IN_APP || key.startsWith(DELEGATE_PREFIX)

    /** A setting's value: as held, or on, the default of both switches. */
    fun isOn(entries: Map<String, TaoSettingEntry>, key: String): Boolean = entries[key]?.value as? Boolean ?: (key == LINK_PREVIEWS || key == YOUTUBE_IN_APP)

    fun delegateKey(accountId: String) = DELEGATE_PREFIX + accountId

    /** The delegates this account granted, as the entries say now. */
    fun delegates(entries: Map<String, TaoSettingEntry>): Set<String> =
        entries.filter { (key, entry) -> key.startsWith(DELEGATE_PREFIX) && entry.value == true }
            .keys.mapNotNullTo(LinkedHashSet()) { it.removePrefix(DELEGATE_PREFIX).takeIf(String::isNotEmpty) }

    private fun wholeNumber(raw: Any?): Long? = when (raw) {
        is Int -> raw.toLong()
        is Long -> raw
        else -> null
    }?.takeIf { it >= 0 }

    /** Whether `device` sorts after `held` byte by byte in UTF-8. */
    private fun sortsAfter(device: String, held: String): Boolean {
        val a = held.toByteArray(Charsets.UTF_8)
        val b = device.toByteArray(Charsets.UTF_8)
        for (i in 0 until minOf(a.size, b.size)) {
            val x = a[i].toInt() and 0xFF
            val y = b[i].toInt() and 0xFF
            if (x != y) return y > x
        }
        return b.size > a.size
    }

    /** One envelope's `settings` merged into `entries` (the shared vectors' `settings_merge`). The caller checks the envelope is the account's own. */
    fun merge(entries: Map<String, TaoSettingEntry>, settings: JSONObject?, device: String): Map<String, TaoSettingEntry> {
        settings ?: return entries
        val merged = LinkedHashMap(entries)
        for (key in settings.keys()) {
            val entry = settings.optJSONObject(key) ?: continue
            if (!entry.has("value")) continue
            val updatedAt = wholeNumber(entry.opt("updated_at")) ?: continue
            val value = entry.get("value")
            if (isBooleanKey(key) && value !is Boolean) continue
            val held = merged[key]
            if (held != null && !(updatedAt > held.updatedAt || (updatedAt == held.updatedAt && sortsAfter(device, held.device)))) continue
            merged[key] = TaoSettingEntry(value, updatedAt, device)
        }
        return merged
    }

    /** A person's change: the entry set now (or one later than the one held), by this device. */
    fun set(entries: Map<String, TaoSettingEntry>, key: String, value: Boolean, device: String, now: Long = System.currentTimeMillis()): Map<String, TaoSettingEntry> =
        entries + (key to TaoSettingEntry(value, maxOf(now, (entries[key]?.updatedAt ?: 0L) + 1), device))

    /** The `tao-silence-settings` payload with every entry held. */
    fun payload(entries: Map<String, TaoSettingEntry>): JSONObject = JSONObject().put("version", "v1").put("kind", KIND).put("settings",
        JSONObject().apply { for ((key, entry) in entries) put(key, JSONObject().put("value", entry.value).put("updated_at", entry.updatedAt)) })

    /** What the device keeps: the entries with who set them, whether a change has not gone yet, and whether the account's history was read here once. */
    fun encode(entries: Map<String, TaoSettingEntry>, pendingSend: Boolean, historyRead: Boolean = false): String = JSONObject()
        .put("entries", JSONObject().apply {
            for ((key, entry) in entries) put(key, JSONObject().put("value", entry.value).put("updated_at", entry.updatedAt).put("device", entry.device))
        })
        .put("pending_send", pendingSend).put("history_read", historyRead).toString()

    fun decode(text: String?): TaoKeptSettings {
        val json = try { JSONObject(text ?: return TaoKeptSettings()) } catch (_: Exception) { return TaoKeptSettings() }
        val rows = json.optJSONObject("entries") ?: JSONObject()
        val entries = LinkedHashMap<String, TaoSettingEntry>()
        for (key in rows.keys()) {
            val row = rows.optJSONObject(key) ?: continue
            if (!row.has("value")) continue
            val updatedAt = wholeNumber(row.opt("updated_at")) ?: continue
            entries[key] = TaoSettingEntry(row.get("value"), updatedAt, row.optString("device"))
        }
        return TaoKeptSettings(entries, json.optBoolean("pending_send", false), json.optBoolean("history_read", false))
    }
}

/** The account's settings as this device kept them ([TaoAccountSettings.encode]). */
internal data class TaoKeptSettings(
    val entries: Map<String, TaoSettingEntry> = emptyMap(),
    /** A change made here has not gone to the account's other devices yet. */
    val pendingSend: Boolean = false,
    /** This device read the account's history once since the account arrived on it: until then it cannot know that previews are off. */
    val historyRead: Boolean = false
)
