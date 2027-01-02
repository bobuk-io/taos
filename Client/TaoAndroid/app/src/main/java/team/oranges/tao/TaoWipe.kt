package team.oranges.tao

import android.content.Context
import android.webkit.CookieManager
import android.webkit.WebStorage
import android.webkit.WebView
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import androidx.work.WorkManager
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.KeyStore

/**
 * Who erased this device, and when (docs/client.md "Remote wipe"): the one thing a wipe leaves, in
 * `SharedPreferences("tao_wipe")`. The wiped screen reads it; its Continue removes it.
 */
internal data class TaoWipeMarker(val by: String, val at: Long) {
    /** The server's administrator ordered it (`wiped_body_admin`), else another device of the account (`wiped_body_account`). */
    val byAdmin: Boolean get() = by != BY_ACCOUNT && by != BY_KEYS
    /** docs/client.md "Key rotation": this device was left out when the keys were reissued (`wiped_body_keys`). */
    val byKeys: Boolean get() = by == BY_KEYS

    fun toJson(): JSONObject = JSONObject().put("by", by).put("at", at)

    companion object {
        const val PREFERENCES = "tao_wipe"
        private const val MARKER = "marker"
        const val BY_ADMIN = "admin"
        const val BY_ACCOUNT = "account"
        const val BY_KEYS = "keys"

        fun fromJson(json: JSONObject?): TaoWipeMarker? {
            json ?: return null
            val by = json.optString("by").takeIf { it == BY_ADMIN || it == BY_ACCOUNT || it == BY_KEYS } ?: BY_ADMIN
            return TaoWipeMarker(by, json.optLong("at"))
        }

        fun read(context: Context): TaoWipeMarker? =
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getString(MARKER, null)
                ?.let { runCatching { fromJson(JSONObject(it)) }.getOrNull() }

        fun write(context: Context, marker: TaoWipeMarker) {
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit().putString(MARKER, marker.toJson().toString()).commit()
        }

        fun clear(context: Context) {
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit().clear().commit()
        }
    }
}

/**
 * A wipe as FCM brings it (docs/protocol.md "What a push carries"): `{"kind":"wipe","device_id":…,"by":…}`,
 * and since "Signed orders" the signed `order` as a JSON string with the signer's `signing_public_key`.
 */
internal data class TaoWipePush(val deviceId: String, val by: String, val order: String? = null, val signingPublicKey: String? = null) {
    /** Only a wipe for this device counts: a push token can outlive the install that registered it. */
    fun isFor(ownDeviceId: String?): Boolean = ownDeviceId != null && deviceId == ownDeviceId

    /**
     * The wipe as the checks take it. The push has room for the signer's key only, so its chain is empty: an
     * order signed along a chain this device cannot see waits for the app's next `403`, which carries it.
     */
    fun signal(): TaoWipeSignal {
        val parsed = order?.let { runCatching { JSONObject(it) }.getOrNull() } ?: return TaoWipeSignal(by)
        val signer = signingPublicKey?.takeIf(String::isNotBlank)?.let { key ->
            JSONObject().put("account_id", parsed.optString("signer_account_id")).put("signing_public_key", key).put("key_chain", JSONArray())
        }
        return TaoWipeSignal(by, parsed, signer)
    }

    companion object {
        fun from(data: Map<String, String>): TaoWipePush? {
            if (data["kind"] != "wipe") return null
            val device = data["device_id"]?.takeIf(String::isNotBlank) ?: return null
            return TaoWipePush(device, if (data["by"] == TaoWipeMarker.BY_ACCOUNT) TaoWipeMarker.BY_ACCOUNT else TaoWipeMarker.BY_ADMIN,
                data["order"]?.takeIf(String::isNotBlank), data["signing_public_key"]?.takeIf(String::isNotBlank))
        }
    }
}

/**
 * `403 {"error":"device_wiped","by":…}` from any request (docs/protocol.md "Remote wipe"): who ordered
 * it, or null for any other answer. It is this device's own by construction: it signed the request.
 */
internal fun taoDeviceWiped(error: Throwable?): String? = taoWipeSignal(error)?.by

/** The same `403` with the signed order and its signer, when the broker gave them (docs/protocol.md "Signed orders"). */
internal fun taoWipeSignal(error: Throwable?): TaoWipeSignal? =
    (error as? TaoServerException)?.takeIf { it.status == 403 && it.code == "device_wiped" }
        ?.let { TaoWipeSignal(if (it.by == TaoWipeMarker.BY_ACCOUNT) TaoWipeMarker.BY_ACCOUNT else TaoWipeMarker.BY_ADMIN, it.order, it.signer) }

/**
 * What a wipe erases on Android (docs/client.md "Remote wipe"), besides the two Keystore keys and the
 * preference files ([taoWipePreferences]): every TaoS database with SQLite's files beside it, and
 * everything in `filesDir` and `cacheDir`. The libraries' own state (WorkManager's database, Firebase's
 * preferences) is no TaoS data and stays, so they keep working.
 */
internal fun taoWipeFiles(filesDir: File, cacheDir: File, databasesDir: File): List<File> =
    filesDir.listFiles().orEmpty().toList() + cacheDir.listFiles().orEmpty().toList() +
        databasesDir.listFiles().orEmpty().filter { it.name.startsWith("tao") }

/** TaoS's own preference files, by name: all of them but the wipe marker's. */
internal fun taoWipePreferences(sharedPrefsDir: File): List<String> =
    sharedPrefsDir.listFiles().orEmpty().map { it.name.removeSuffix(".xml") }
        .filter { (it.startsWith("tao_") || it.startsWith("tao-")) && it != TaoWipeMarker.PREFERENCES }

/** The Keystore entries a wipe deletes, of those there: every account's two keys and the account list's. */
internal fun taoWipeAliases(aliases: List<String>): List<String> =
    (aliases.filter { it.startsWith("tao_") } + listOf(TaoIdentityStore.KEY_ALIAS, TaoLocalStoreKey.KEYSTORE_ALIAS)).distinct()

/**
 * Erases what TaoS keeps on this device — the keys first, so nothing after them can be opened — and
 * writes the marker. Notifications go, and the queued work with them. Returns what could not be
 * deleted, for the Activity log; the rest still went.
 */
internal fun taoEraseDevice(context: Context, marker: TaoWipeMarker): List<String> {
    val app = context.applicationContext
    val failures = mutableListOf<String>()
    val keyStore = runCatching { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }.getOrNull()
    val slots = runCatching { taoSlotsOnDisk(app).map { it.slot } }.getOrDefault(emptyList()) + TaoAccountScope.PRIMARY
    for (alias in taoWipeAliases(runCatching { keyStore?.aliases()?.toList() }.getOrNull().orEmpty())) {
        runCatching { keyStore?.deleteEntry(alias) }.onFailure { failures += alias }
    }
    slots.distinct().forEach { TaoAccountScope.of(app, it).storeKey.erase() }
    val prefsDir = File(app.applicationInfo.dataDir, "shared_prefs")
    for (name in taoWipePreferences(prefsDir) + listOf("tao_identity", "tao_push", TaoLocalStoreKey.PREFERENCES, "tao-ui").distinct()) {
        runCatching {
            app.getSharedPreferences(name, Context.MODE_PRIVATE).edit().clear().commit()
            app.deleteSharedPreferences(name)
        }.onFailure { failures += name }
    }
    runCatching { TaoNotifier(TaoAccountScope.primary(app)).clearAll() }
    TaoShareTargets.forget(app)
    runCatching { WorkManager.getInstance(app).cancelAllWork() }
    for (file in taoWipeFiles(app.filesDir, app.cacheDir, app.getDatabasePath("tao.db").parentFile ?: File(app.applicationInfo.dataDir, "databases"))) {
        if (!file.deleteRecursively()) failures += file.name
    }
    TaoWipeMarker.write(app, marker)
    return failures
}

/** In the primary space's `filesDir` and not its own: the other spaces, the account list, and what Firebase keeps the phone's token by. */
private val NOT_THE_PRIMARY_SPACES = listOf(TaoAccountScope.SPACES, TaoAccountRegistry.FILE_NAME, "datastore", "generatefid.lock", "PersistedInstallation", "profileInstalled")

/**
 * Erases one account's space of several (docs/client.md "Several accounts", "One account leaves"): its keys
 * first, so nothing after them can be opened, then its preferences, files and databases. The other accounts
 * and what belongs to the device — appearance, the lock's unlock time, the phone's token — are not touched.
 * Returns what could not be deleted.
 */
internal fun taoEraseSpace(space: TaoAccountScope): List<String> {
    val app = space.context
    val failures = mutableListOf<String>()
    // Their ids say whose they are only in the file that goes now: all of them go, and the other accounts' come back.
    TaoShareTargets.forget(app)
    // The lock is the device's; its unlock time is sealed with the primary space's store key.
    val lock = TaoAppLockStorage(app)
    val unlocked = if (space.isPrimary) lock.mark() else null
    runCatching { KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(space.identityAlias) }.onFailure { failures += space.identityAlias }
    space.storeKey.erase()
    for (name in listOf(TaoIdentityStore.PREFERENCES, TaoLocalStoreKey.PREFERENCES, TaoClock.PREFERENCES, TaoOrderStore.PREFERENCES, TaoLiveShareStore.PREFERENCES)) {
        if (!space.preferences(name).edit().clear().commit()) failures += name
        if (!space.isPrimary) app.deleteSharedPreferences(space.preferencesName(name))
    }
    TaoPush(space).registered = null
    if (!space.isPrimary) app.deleteSharedPreferences(space.preferencesName(TaoPush.PREFERENCES))
    space.memory.run {
        keyChains.markStore = null
        keyChains.clear(); bindings.clear(); clock.forget()
    }
    space.notifications.forget()
    val databases = app.getDatabasePath("tao.db").parentFile?.listFiles().orEmpty()
    val files = if (space.isPrimary) {
        space.filesDir.listFiles().orEmpty().filter { file -> NOT_THE_PRIMARY_SPACES.none(file.name::startsWith) } +
            TaoLinkPreviewCache.directoryOf(space.cacheDir) +
            databases.filter { it.name.startsWith("tao") && !it.name.startsWith(TaoAccountScope.DATABASE_PREFIX) }
    } else listOf(space.filesDir, space.cacheDir) + databases.filter { it.name.startsWith("${TaoAccountScope.DATABASE_PREFIX}${space.slot}.") }
    for (file in files) if (!file.deleteRecursively()) failures += file.name
    // Opened copies do not say whose they were (docs/client.md "Decrypted temporary files").
    TaoLocalCaches.clearOpenFiles(app.cacheDir)
    unlocked?.let(lock::saveMark)
    return failures
}

/** The Mini Apps' WebView storage (docs/client.md "Remote wipe"): on the main thread, after the wipe or at the next start. */
internal fun taoEraseWebViewStorage() {
    if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) runCatching {
        ProfileStore.getInstance().allProfileNames.filter(TaoAccountScope::isSlot).forEach(::forgetWebProfile)
    }
    runCatching { WebStorage.getInstance().deleteAllData() }
    runCatching { CookieManager.getInstance().removeAllCookies(null); CookieManager.getInstance().flush() }
}

/**
 * The Mini Apps' storage of one account of several. The primary account's is the default profile's, any other's a
 * profile of its own; a web view without profiles has one for all, and it goes whole rather than stay.
 */
internal fun taoEraseWebViewStorage(space: TaoAccountScope) {
    if (space.isPrimary || !WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
        runCatching { WebStorage.getInstance().deleteAllData() }
        runCatching { CookieManager.getInstance().removeAllCookies(null); CookieManager.getInstance().flush() }
    } else runCatching { forgetWebProfile(space.slot) }
}

private fun forgetWebProfile(name: String) {
    val profile = ProfileStore.getInstance().getProfile(name) ?: return
    profile.webStorage.deleteAllData()
    profile.cookieManager.removeAllCookies(null)
    // One a web view of this process used stays until the next start, empty.
    runCatching { ProfileStore.getInstance().deleteProfile(name) }
}

/** The cookies and storage a Mini App's web view uses: its account's own, where the phone's web view can keep them apart. */
internal fun taoWebCookies(webView: WebView, space: TaoAccountScope): CookieManager {
    if (space.isPrimary || !WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return CookieManager.getInstance()
    val profile = ProfileStore.getInstance().getOrCreateProfile(space.slot)
    WebViewCompat.setProfile(webView, space.slot)
    return profile.cookieManager
}

/** The broker lets a device take itself off its account (docs/protocol.md "Signing out"). */
internal const val TAO_DEVICE_SIGN_OUT = "device-sign-out"

/** `403 device_signed_out`: this device is off its account for good. */
internal fun taoDeviceSignedOut(error: Throwable?): Boolean = error is TaoServerException && error.status == 403 && error.code == "device_signed_out"

/** Where Sign Out… stands (docs/client.md "Signing out"). */
internal sealed interface TaoSignOut {
    /** Asks; `only`: this is the account's only device, and without another the account is lost. */
    data class Confirm(val only: Boolean) : TaoSignOut
    /** The server cannot be reached: wait, or erase only this copy. */
    data object Offline : TaoSignOut
    data class Refused(val reason: String) : TaoSignOut
    data object Cancelled : TaoSignOut
    data object Done : TaoSignOut
}

/** One device of the account (docs/protocol.md "Remote wipe", `GET /v1/devices`). */
internal data class TaoDevice(val deviceId: String, val label: String, val lastSeenAt: Long?, val thisDevice: Boolean, val erasing: Boolean,
                               /** docs/protocol.md "Key rotation": it registered a device key, so a rotation reaches it. */
                               val hasDeviceKey: Boolean = false)

/** A device whose wipe it acknowledged in the last 30 days. */
internal data class TaoErasedDevice(val deviceId: String, val label: String, val erasedAt: Long?)

/** Settings › Privacy & Security › Devices: this device, the others, and the erased ones. */
internal data class TaoDeviceList(val devices: List<TaoDevice>, val erased: List<TaoErasedDevice>,
                                   /** The ids a rotation now would leave without the account's keys, as the core decides it. */
                                   val leftOut: Set<String> = emptySet()) {
    val thisDevice: TaoDevice? get() = devices.firstOrNull { it.thisDevice }
    val others: List<TaoDevice> get() = devices.filterNot { it.thisDevice }
    /** docs/client.md "Key rotation": the other devices a rotation now would reach — not being erased, with a device key the core trusts. */
    val keyRecipients: List<TaoDevice> get() = others.filter { !it.erasing && reached(it) }

    /** The other devices a rotation now would leave without the account's keys; [erasing] is the one about to be erased. */
    fun leftBehind(erasing: TaoDevice? = null): List<TaoDevice> =
        others.filter { !it.erasing && !reached(it) && it.deviceId != erasing?.deviceId }

    private fun reached(device: TaoDevice) = device.hasDeviceKey && device.deviceId !in leftOut

    companion object {
        fun fromJson(json: JSONObject, leftOut: Set<String> = emptySet()): TaoDeviceList {
            fun objects(array: JSONArray?) = (0 until (array?.length() ?: 0)).mapNotNull { array?.optJSONObject(it) }
            fun JSONObject.time(key: String) = if (isNull(key)) null else optLong(key).takeIf { it > 0 }?.let(::taoTimestampMillis)
            fun JSONObject.label(id: String) = optString("label").takeIf { has("label") && !isNull("label") && it.isNotBlank() } ?: id
            val devices = objects(json.optJSONArray("devices")).mapNotNull { device ->
                val id = device.optString("device_id").takeIf(String::isNotEmpty) ?: return@mapNotNull null
                TaoDevice(id, device.label(id), device.time("last_seen_at"), device.optBoolean("this_device"),
                    device.optJSONObject("wipe")?.optString("state") == "ordered", device.optJSONObject("device_key") != null)
            }
            val erased = objects(json.optJSONArray("wiped")).mapNotNull { device ->
                val id = device.optString("device_id").takeIf(String::isNotEmpty) ?: return@mapNotNull null
                TaoErasedDevice(id, device.label(id), device.time("acknowledged_at"))
            }
            return TaoDeviceList(devices, erased, leftOut)
        }
    }
}
