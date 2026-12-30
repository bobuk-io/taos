package team.oranges.tao

/*
 * docs/client.md "Device request keys": each device signs with a request key of its own once the broker
 * holds its certificate v2 ("bound"). The request key itself lives in the identity (TaoIdentityStore,
 * with the device key, never in a transfer); what is kept here is whether it is bound, per server
 * origin, account and device id — with the identity's preferences, which a wipe or a deleted account clears.
 */

/** `x-tao-signer` and the canon's `signer:` line (docs/protocol.md "Request canon v3"). */
internal const val TAO_SIGNER_DEVICE = "device"
internal const val TAO_SIGNER_ACCOUNT = "account"

/** docs/protocol.md "Request canon v3": the broker takes canon v3. */
internal const val TAO_REQUEST_V3 = "request-v3"

/** docs/protocol.md "Device request keys": the broker takes certificates v2 and binds devices. */
internal const val TAO_DEVICE_KEYS_V2 = "device-keys-v2"

/** Where the bindings are kept: [TaoIdentityStore] in the app; memory only when none is attached (JVM tests). */
internal interface TaoDeviceBindingStore {
    /** The `"origin device-id"` entries bound for `accountId`. */
    fun boundDevices(accountId: String): Set<String>
    fun saveBoundDevices(accountId: String, entries: Set<String>)
}

/** Which (origin, account, device) an account's request key is bound at; read by every [TaoServerClient] of the account. */
internal class TaoDeviceBindings {
    @Volatile var store: TaoDeviceBindingStore? = null
        set(value) { synchronized(this) { field = value; cache.clear() } }
    private val cache = HashMap<String, MutableSet<String>>()

    private fun entry(origin: String, deviceId: String) = "$origin $deviceId"

    private fun loaded(accountId: String): MutableSet<String> =
        cache.getOrPut(accountId) { store?.let { runCatching { it.boundDevices(accountId) }.getOrNull() }.orEmpty().toMutableSet() }

    fun isBound(origin: String, accountId: String, deviceId: String): Boolean = synchronized(this) { entry(origin, deviceId) in loaded(accountId) }

    /** Remembers (or forgets) the binding; a change goes to the store at once. */
    fun setBound(origin: String, accountId: String, deviceId: String, bound: Boolean) = synchronized(this) {
        val entries = loaded(accountId)
        val changed = if (bound) entries.add(entry(origin, deviceId)) else entries.remove(entry(origin, deviceId))
        if (changed) store?.let { runCatching { it.saveBoundDevices(accountId, entries.toSet()) } }
    }

    /** The account left this device (a wipe, a deletion): its entries went with its preferences; the cache follows. */
    fun forget(accountId: String) = synchronized(this) { cache.remove(accountId); Unit }

    /** The device was erased: nothing is bound any more. */
    fun clear() = synchronized(this) { cache.clear() }
}

/** What the start-up claim of `PUT /v1/devices/{own}/key` came to (docs/client.md "Device request keys"). */
internal enum class TaoDeviceClaim {
    /** The broker holds this device's certificate v2: its requests are signed with the request key. */
    BOUND,
    /** A broker without `device-keys-v2`: the v1 certificate went, as before. */
    LEGACY,
    /** Another installation bound this device's id first: the device stops and asks ([TaoDeviceKeyBoundNotice]). */
    TAKEN
}

/** Thrown by `POST /v1/devices` answered `409 device_key_bound`: another installation holds this id. */
internal class TaoDeviceKeyBoundException : IllegalStateException("Another installation registered this device's ID first.")

/** The notice (docs/client.md "Device request keys", "Another installation bound this id"): since when, and whether a move is under way. */
internal data class TaoDeviceKeyBoundNotice(val at: Long, val moving: Boolean = false)
