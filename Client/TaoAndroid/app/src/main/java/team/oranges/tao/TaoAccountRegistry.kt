package team.oranges.tao

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.security.KeyStore
import java.security.SecureRandom
import java.security.UnrecoverableKeyException
import java.util.Base64
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** How many accounts one device holds (docs/client.md "Several accounts"). */
internal const val TAO_MAX_ACCOUNTS = 5

/**
 * One account of this device in the registry: its [slot] ([TaoAccountScope]), whose it is, and the random
 * [pushTag] its server puts into every push for it (docs/protocol.md "Push tags and extra pushes").
 * [accountId] is empty for a slot found on disk whose keys were not opened yet.
 */
internal data class TaoAccountEntry(
    val slot: String, val serverUrl: String, val accountId: String, val deviceId: String, val pushTag: String, val order: Int,
    /** The person's own name for the account, which stays on this device. */
    val name: String? = null,
    /** It is being erased: a process that died in the middle goes on at the next start. */
    val erasing: Boolean = false
) {
    fun toJson(): JSONObject = JSONObject().put("slot", slot).put("server_url", serverUrl).put("account_id", accountId).put("device_id", deviceId)
        .put("push_tag", pushTag).put("order", order).putOpt("name", name).apply { if (erasing) put("erasing", true) }

    companion object {
        fun fromJson(json: JSONObject) = TaoAccountEntry(json.getString("slot"), json.getString("server_url"), json.getString("account_id"),
            json.getString("device_id"), json.getString("push_tag"), json.optInt("order"),
            if (json.isNull("name")) null else json.getString("name"), json.optBoolean("erasing"))

        /** 16 random bytes: Apple and Google see it, and learn from it only that two pushes are for the same account. */
        fun newPushTag(): String = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(16).also(SecureRandom()::nextBytes))
    }
}

/** The accounts of this device in their order, and which one is shown. */
internal data class TaoAccountList(val active: String = TaoAccountScope.PRIMARY, val spaces: List<TaoAccountEntry> = emptyList()) {
    operator fun get(slot: String): TaoAccountEntry? = spaces.firstOrNull { it.slot == slot }

    /** `slot` was opened as this account: a new entry, or the one there brought up to date. A different account in the slot gets a tag of its own. */
    fun opened(slot: String, serverUrl: String, accountId: String, deviceId: String, tag: () -> String = TaoAccountEntry::newPushTag): TaoAccountList {
        val known = get(slot)
        val same = known != null && (known.accountId.isEmpty() || known.accountId == accountId)
        val entry = if (known != null && same) known.copy(serverUrl = serverUrl, accountId = accountId, deviceId = deviceId, erasing = false)
            else TaoAccountEntry(slot, serverUrl, accountId, deviceId, tag(), known?.order ?: ((spaces.maxOfOrNull { it.order } ?: -1) + 1))
        return copy(spaces = if (known == null) spaces + entry else spaces.map { if (it.slot == slot) entry else it })
    }

    fun edit(slot: String, change: (TaoAccountEntry) -> TaoAccountEntry) = copy(spaces = spaces.map { if (it.slot == slot) change(it) else it })

    /** `slot` one place up or down among them. */
    fun moved(slot: String, down: Boolean): TaoAccountList {
        val ordered = spaces.sortedBy { it.order }.toMutableList()
        val from = ordered.indexOfFirst { it.slot == slot }
        val to = if (down) from + 1 else from - 1
        if (from < 0 || to !in ordered.indices) return this
        ordered.add(to, ordered.removeAt(from))
        return copy(spaces = ordered.mapIndexed { index, entry -> entry.copy(order = index) })
    }

    /** Without `slot`; when it was the one shown, the next in order is. */
    fun without(slot: String): TaoAccountList {
        val left = spaces.filter { it.slot != slot }
        return TaoAccountList(if (active != slot) active else left.minByOrNull { it.order }?.slot ?: TaoAccountScope.PRIMARY, left)
    }

    fun toJson(): JSONObject = JSONObject().put("version", 1).put("active", active).put("spaces", JSONArray(spaces.map { it.toJson() }))

    companion object {
        fun fromJson(json: JSONObject): TaoAccountList {
            val spaces = json.getJSONArray("spaces")
            return TaoAccountList(json.getString("active"), (0 until spaces.length()).map { TaoAccountEntry.fromJson(spaces.getJSONObject(it)) })
        }
    }
}

/** The key the registry was sealed with is gone for good: what it said is read from the slots on disk instead. */
internal class TaoRegistryKeyLost(cause: Throwable? = null) : Exception("The key of the account list is gone.", cause)

/** Seals the registry. [open] throws [TaoRegistryKeyLost] for one that never opens again, anything else when it does not open now. */
internal interface TaoRegistryCipher {
    fun seal(plain: ByteArray): ByteArray
    fun open(sealed: ByteArray): ByteArray
    fun erase()
}

/** The Keystore key `tao_accounts`, of its own: it must open when one account's keys are erased. */
internal object TaoKeystoreRegistryCipher : TaoRegistryCipher {
    const val ALIAS = "tao_accounts"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val IV_SIZE = 12

    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    override fun seal(plain: ByteArray): ByteArray {
        val key = keyStore().getKey(ALIAS, null) as? SecretKey ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).setRandomizedEncryptionRequired(true).build())
        }.generateKey()
        return Cipher.getInstance(TRANSFORMATION).run { init(Cipher.ENCRYPT_MODE, key); iv + doFinal(plain) }
    }

    override fun open(sealed: ByteArray): ByteArray = try {
        val key = keyStore().getKey(ALIAS, null) as? SecretKey ?: throw TaoRegistryKeyLost()
        if (sealed.size <= IV_SIZE) throw TaoRegistryKeyLost()
        Cipher.getInstance(TRANSFORMATION).run { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed, 0, IV_SIZE)); doFinal(sealed, IV_SIZE, sealed.size - IV_SIZE) }
    } catch (lost: AEADBadTagException) { throw TaoRegistryKeyLost(lost)
    } catch (lost: UnrecoverableKeyException) { throw TaoRegistryKeyLost(lost)
    } catch (lost: KeyPermanentlyInvalidatedException) { throw TaoRegistryKeyLost(lost) }

    override fun erase() { runCatching { keyStore().deleteEntry(ALIAS) } }
}

/**
 * The accounts of this device (docs/client.md "Several accounts", "The registry"): one sealed file, the only
 * thing kept for them outside their spaces. No file means a device from before it, or one without an account.
 * It is written the first time an account opens and never when one does not: keys that cannot be read now
 * are no reason to believe there are none.
 */
internal class TaoAccountRegistry(private val file: File, private val cipher: TaoRegistryCipher, private val onDisk: () -> List<TaoAccountEntry> = { emptyList() }) {
    private val mutableList = MutableStateFlow<TaoAccountList?>(null)
    /** The list as last read or written here; null before, and after [erase]. */
    val list: StateFlow<TaoAccountList?> = mutableList.asStateFlow()

    /** Empty when there is no registry. Throws when there is one that does not open now. */
    @Synchronized fun read(): TaoAccountList = mutableList.value ?: load().also { mutableList.value = it }

    private fun load(): TaoAccountList {
        if (!file.exists()) return withFound(TaoAccountList())
        val list = try {
            TaoAccountList.fromJson(JSONObject(cipher.open(file.readBytes()).toString(Charsets.UTF_8)))
        } catch (_: TaoRegistryKeyLost) {
            return withFound(TaoAccountList(), all = true)
        }
        return withFound(list)
    }

    /**
     * A slot whose keys are on disk and which the list lacks — the process died between the two — is an account all
     * the same. The primary one adds itself when it opens (`all`: the list itself is lost, so it too).
     */
    private fun withFound(list: TaoAccountList, all: Boolean = false): TaoAccountList {
        val found = onDisk()
        // Slots without any list are a lost one too: only a device that never had more than one account has none.
        val lost = all || list.spaces.isEmpty() && found.any { it.slot != TaoAccountScope.PRIMARY }
        val missing = found.filter { list[it.slot] == null && (lost || it.slot != TaoAccountScope.PRIMARY) }
        val next = (list.spaces.maxOfOrNull { it.order } ?: -1) + 1
        val spaces = list.spaces + missing.mapIndexed { index, entry -> entry.copy(order = next + index) }
        return list.copy(active = if (spaces.isEmpty() || spaces.any { it.slot == list.active }) list.active else spaces.minBy { it.order }.slot, spaces = spaces)
    }

    @Synchronized fun update(change: (TaoAccountList) -> TaoAccountList): TaoAccountList {
        val before = read()
        val after = change(before)
        if (after != before || !file.exists()) write(after)
        mutableList.value = after
        return after
    }

    private fun write(list: TaoAccountList) {
        val whole = File(file.path + ".new")
        FileOutputStream(whole).use { out ->
            out.write(cipher.seal(list.toJson().toString().toByteArray()))
            out.fd.sync()
        }
        check(whole.renameTo(file)) { "Could not save the list of accounts." }
    }

    /** With the last account: nothing of the list is left. */
    @Synchronized fun erase() {
        cipher.erase()
        file.delete(); File(file.path + ".new").delete()
        mutableList.value = null
    }

    companion object {
        const val FILE_NAME = "accounts.sealed"

        private val opened = java.util.concurrent.ConcurrentHashMap<File, TaoAccountRegistry>()

        /** One for the process: changes to the file are made one after another, and [list] tells of every one. */
        fun of(context: Context): TaoAccountRegistry = context.applicationContext.let { app ->
            opened.getOrPut(File(app.filesDir, FILE_NAME)) { TaoAccountRegistry(File(app.filesDir, FILE_NAME), TaoKeystoreRegistryCipher) { taoSlotsOnDisk(app) } }
        }
    }
}

/** The slots that hold an account's keys here, by their preference files; whose they are is known once they open. */
internal fun taoSlotsOnDisk(context: Context): List<TaoAccountEntry> {
    val prefix = "${TaoIdentityStore.PREFERENCES}."
    val slots = File(context.applicationInfo.dataDir, "shared_prefs").list().orEmpty().map { it.removeSuffix(".xml") }
        .filter { it.startsWith(prefix) }.map { it.removePrefix(prefix) }.filter(TaoAccountScope::isSlot).sorted()
    return (listOf(TaoAccountScope.PRIMARY) + slots).mapNotNull { slot ->
        val store = TaoIdentityStore(TaoAccountScope.of(context, slot))
        if (!store.hasIdentity()) null
        else TaoAccountEntry(slot, store.serverUrl().orEmpty(), "", store.storedDeviceId().orEmpty(), TaoAccountEntry.newPushTag(), 0)
    }
}
