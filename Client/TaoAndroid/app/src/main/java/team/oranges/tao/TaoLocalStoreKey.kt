package team.oranges.tao

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * One account's store key (docs/client.md "Local store encryption"): 32 random bytes wrapped by
 * the Keystore AES-256-GCM key `alias` — no user authentication, so background sync
 * opens the store — kept as `wrapped_key` in the account's `SharedPreferences("tao_local_store")`, which no
 * backup takes. Read once per process and kept in memory: there is one of these per account ([TaoAccountScope]).
 */
internal class TaoLocalStoreKey(private val preferences: () -> SharedPreferences, private val alias: String) {
    @Volatile private var cached: TaoLocalSealer? = null

    /**
     * The store key, made when there is none or when the one kept here no longer unwraps (its
     * Keystore key gone). Whatever was sealed under an old key then fails its tag where it is read,
     * and that store rebuilds from the server. A Keystore that only fails for now throws instead,
     * so a passing error never costs the drafts and the outbox.
     */
    fun sealer(): TaoLocalSealer = cached ?: synchronized(this) {
        cached ?: load().also { cached = it }
    }

    /**
     * Forgets the store key: the wrapped copy and its Keystore key. What was sealed under it can no
     * longer be opened by anyone (crypto-shredding, docs/client.md "Remote wipe"); the next
     * [sealer] makes a new one.
     */
    fun erase() = synchronized(this) {
        cached = null
        preferences().edit().clear().commit()
        runCatching { KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }.deleteEntry(alias) }
        Unit
    }

    private fun load(): TaoLocalSealer {
        val preferences = preferences()
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val wrapped = preferences.getString(WRAPPED_KEY, null)
        if (wrapped != null && keyStore.containsAlias(alias)) {
            val key = try {
                unwrap(keyStore, wrapped)
            } catch (error: Exception) {
                if (!error.meansKeyIsGone()) throw error
                null
            }
            if (key != null) return try { TaoLocalSealer(key) } finally { key.fill(0) }
        }
        // No key yet, or one that will never open again: a new one, under a new Keystore key.
        runCatching { keyStore.deleteEntry(alias) }
        val fresh = TaoLocalSealer.randomKey()
        try {
            check(preferences.edit().putString(WRAPPED_KEY, wrap(createWrappingKey(), fresh)).commit()) { "Could not save the local store key." }
            return TaoLocalSealer(fresh)
        } finally {
            fresh.fill(0)
        }
    }

    private fun Exception.meansKeyIsGone() = this is AEADBadTagException || this is UnrecoverableKeyException ||
        this is KeyPermanentlyInvalidatedException || this is IllegalArgumentException

    private fun unwrap(keyStore: KeyStore, wrapped: String): ByteArray? {
        val sealed = Base64.decode(wrapped, Base64.NO_WRAP)
        require(sealed.size == IV_SIZE + TaoLocalSealer.KEY_SIZE + TAG_BITS / 8) { "The wrapped store key has the wrong size." }
        val key = keyStore.getKey(alias, null) as? SecretKey ?: return null
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(TAG_BITS, sealed.copyOfRange(0, IV_SIZE)))
        return cipher.doFinal(sealed, IV_SIZE, sealed.size - IV_SIZE)
    }

    private fun wrap(wrapping: SecretKey, key: ByteArray): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, wrapping)
        val sealed = cipher.iv + cipher.doFinal(key)
        return try { Base64.encodeToString(sealed, Base64.NO_WRAP) } finally { sealed.fill(0) }
    }

    private fun createWrappingKey(): SecretKey = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE).apply {
        init(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build()
        )
    }.generateKey()

    companion object {
        const val KEYSTORE_ALIAS = "tao_local_store"
        const val PREFERENCES = "tao_local_store"
        const val WRAPPED_KEY = "wrapped_key"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val IV_SIZE = 12
        private const val TAG_BITS = 128
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
    }
}
