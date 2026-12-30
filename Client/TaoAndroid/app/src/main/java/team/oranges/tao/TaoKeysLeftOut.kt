package team.oranges.tao

import org.json.JSONObject

/*
 * docs/client.md "Key rotation", a device left out: another device reissued the account's keys and
 * this one got no package (or one that does not check). It does not erase itself: it stops talking
 * to the broker, keeps its data and its old keys, and asks the person — "It was me" erases it as a
 * remote wipe does (`wiped_body_keys`), "It wasn't me" says what to do from another device.
 */

/**
 * The notice (docs/client-ui.md §4.22.8): since when, and whether "It wasn't me" was tapped. Since "Signed
 * orders" (§4.22.13) the same notice says an order the broker gave without a signature: an unconfirmed wipe
 * (with the `by` the broker named) or an unconfirmed deletion. `kept`: Keep hid it until the next launch.
 */
internal data class TaoKeysLeftOutNotice(val at: Long, val notMe: Boolean = false, val kind: TaoNoticeKind = TaoNoticeKind.LEFT_OUT,
                                         val by: String? = null, val kept: Boolean = false) {
    val unconfirmed: Boolean get() = kind != TaoNoticeKind.LEFT_OUT
    /** Whether it covers the app now: always, but an unconfirmed order the person chose to keep for this launch. */
    val covers: Boolean get() = !kept

    /** The flag's JSON: what comes back at the next launch (not `notMe` or `kept`, which last a launch). */
    fun encode(): String = JSONObject().put("at", at).put("kind", kind.name).put("by", by ?: JSONObject.NULL).toString()

    companion object {
        fun decode(text: String): TaoKeysLeftOutNotice? = try {
            val json = JSONObject(text)
            val kind = TaoNoticeKind.entries.firstOrNull { it.name == json.optString("kind") } ?: TaoNoticeKind.LEFT_OUT
            TaoKeysLeftOutNotice(json.optLong("at"), kind = kind, by = if (json.isNull("by")) null else json.optString("by").takeIf(String::isNotEmpty))
        } catch (_: Exception) { null }
    }
}

/** What a failed `GET /v1/devices/{own}/key-package` means for this device. */
internal enum class TaoKeyPackageFailure {
    /** No package for this device, or one that does not check: the keys went on without it. */
    LEFT_OUT,
    /** Offline, a broker error: nothing is decided, the next `key_rotated` asks again. */
    TRANSIENT;

    companion object {
        /** `404 key_package_not_found` (or another `key_rotated` while asking) and a package the core refuses are [LEFT_OUT]; anything else is [TRANSIENT]. */
        fun of(error: Throwable): TaoKeyPackageFailure = when (error) {
            is TaoServerException -> if (error.status == 404 || error.code == "key_rotated") LEFT_OUT else TRANSIENT
            is team.oranges.tao.core.CoreException -> LEFT_OUT
            else -> TRANSIENT
        }
    }
}

/** Thrown by every request of a client whose account was left out: nothing leaves the device while the notice stands. */
internal class TaoNetworkStoppedException : IllegalStateException("This device stopped connecting: the account's keys were reissued on another device.")
