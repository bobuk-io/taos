package team.oranges.tao

import android.content.Context
import android.content.SharedPreferences
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * What one account's sessions remember about its server and its people outside the database: the clock's
 * offset, the key chains, where the request key is bound, and which canons the server takes. Each account
 * has its own — two servers' clocks differ, and a server answers for its own accounts only.
 */
internal class TaoAccountMemory(
    val clock: TaoClock = TaoClock(), val keyChains: TaoKeyChains = TaoKeyChains(), val bindings: TaoDeviceBindings = TaoDeviceBindings(),
    /** Whose it is ([TaoAccountScope.slot]): what a server says of the app lock counts for its own account. */
    val slot: String = TaoAccountScope.PRIMARY
) {
    /** By address, as its last `GET /v1/server-info` said: one account's client may ask a new address before it moves there. */
    val requestV2Servers: MutableSet<String> = ConcurrentHashMap.newKeySet()
    /** The addresses whose broker lists `request-v3` and `device-keys-v2` (docs/protocol.md "Device request keys"). */
    val requestV3Servers: MutableSet<String> = ConcurrentHashMap.newKeySet()
    val deviceKeysV2Servers: MutableSet<String> = ConcurrentHashMap.newKeySet()
    /** The addresses whose broker lists `transfer-v2` (docs/protocol.md "Account transfer v2"). */
    val transferV2Servers: MutableSet<String> = ConcurrentHashMap.newKeySet()
    /** The addresses whose `GET /v1/server-info` was read in this process. */
    val capabilitiesKnown: MutableSet<String> = ConcurrentHashMap.newKeySet()
}

/**
 * Where one account lives on this device (docs/client.md "Several accounts", "The account space"): its
 * preferences, files, databases and Keystore entries, by its [slot]. The slot [PRIMARY] is the account of
 * the builds before spaces and keeps every name it had, so nothing of it moves and an older build still
 * opens it; any other slot is 16 random characters, which name neither its server nor its account.
 *
 * What belongs to the device — appearance, sounds, the app lock, the FCM token — is not here.
 */
internal class TaoAccountScope private constructor(val context: Context, val slot: String) {
    val isPrimary: Boolean get() = slot == PRIMARY
    val filesDir: File = if (isPrimary) context.filesDir else File(File(context.filesDir, SPACES), slot)
    val cacheDir: File = if (isPrimary) context.cacheDir else File(File(context.cacheDir, SPACES), slot)

    /** The preference file `name`, this space's own. */
    fun preferencesName(name: String): String = if (isPrimary) name else "$name.$slot"
    fun preferences(name: String): SharedPreferences = context.getSharedPreferences(preferencesName(name), Context.MODE_PRIVATE)

    /** The Keystore key that seals the account's keys, and the one that wraps the store key. */
    val identityAlias: String = if (isPrimary) TaoIdentityStore.KEY_ALIAS else "tao_identity.$slot"
    val storeAlias: String = if (isPrimary) TaoLocalStoreKey.KEYSTORE_ALIAS else "${TaoLocalStoreKey.KEYSTORE_ALIAS}.$slot"
    /** The space's store key: erasing the space is losing this key. */
    val storeKey = TaoLocalStoreKey({ preferences(TaoLocalStoreKey.PREFERENCES) }, storeAlias)

    /** The first database of the builds before spaces; only [PRIMARY] has one. */
    private val legacyDatabase: File = context.getDatabasePath("tao.db")

    /** The account's database: the primary space's by server and account, as ever ([TaoStoreScope]), any other space's one. */
    fun database(serverUrl: String, accountId: String): File =
        if (isPrimary) TaoStoreScope.database(legacyDatabase, serverUrl, accountId) else context.getDatabasePath("$DATABASE_PREFIX$slot.db")

    fun claimLegacyDatabase(serverUrl: String, accountId: String) { if (isPrimary) TaoStoreScope.claimLegacy(legacyDatabase, serverUrl, accountId) }
    fun preserveUnclaimedDatabase() { if (isPrimary) TaoStoreScope.preserveUnclaimedLegacy(legacyDatabase) }

    val memory = TaoAccountMemory(clock = TaoClock(lazy { preferences(TaoClock.PREFERENCES) }), slot = slot)
    val avatarVideos: TaoAvatarVideoFiles by lazy { TaoAvatarVideoFiles(File(filesDir, "avatar-videos")) }
    /** What this process's notifications for the account remember: who knocked, whose face is published. */
    val notifications = TaoNotifierMemory()
    val keptRecordings = TaoKeptRecordings(File(filesDir, TaoKeptRecordings.DIRECTORY)) { storeKey.sealer() }

    companion object {
        const val PRIMARY = "primary"
        const val SPACES = "spaces"
        const val DATABASE_PREFIX = "tao-s-"
        private val SLOT = Regex("[a-z0-9]{16}")
        private val scopes = ConcurrentHashMap<String, TaoAccountScope>()

        /** The one scope of `slot` in this process, so that its keys and its clock are read once. */
        fun of(context: Context, slot: String): TaoAccountScope {
            require(slot == PRIMARY || SLOT.matches(slot)) { "Not an account slot." }
            val app = context.applicationContext
            // One process has one application; tests make a new one for each.
            return checkNotNull(scopes.compute(slot) { _, known -> known?.takeIf { it.context === app } ?: TaoAccountScope(app, slot) })
        }

        fun isSlot(text: String): Boolean = SLOT.matches(text)

        fun primary(context: Context): TaoAccountScope = of(context, PRIMARY)

        /** The spaces that have files here: the primary one and every other's folder. */
        fun onDisk(context: Context): List<TaoAccountScope> =
            (listOf(PRIMARY) + File(context.applicationContext.filesDir, SPACES).list().orEmpty().filter(::isSlot).sorted()).map { of(context, it) }

        fun newSlot(): String {
            val letters = "abcdefghijklmnopqrstuvwxyz0123456789"
            val random = java.security.SecureRandom()
            return String(CharArray(16) { letters[random.nextInt(letters.length)] })
        }
    }
}
