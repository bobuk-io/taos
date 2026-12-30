package team.oranges.tao

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.edit
import org.json.JSONObject
import team.oranges.tao.core.TaoIdentity
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class TaoIdentityStore(private val space: TaoAccountScope) : TaoDeviceBindingStore {
    private val preferences = space.preferences(PREFERENCES)
    private val keyAlias = space.identityAlias

    init { space.memory.bindings.store = this }

    /**
     * The account's keys, or null when none are kept here. Kept but not opened — the Keystore does not answer,
     * its key is gone — is an error, never "no account": only the key that is there is asked, none is made.
     */
    fun loadIdentity(): TaoIdentity? {
        val encoded = preferences.getString(IDENTITY_KEY, null) ?: return null
        val sealed = Base64.decode(encoded, Base64.NO_WRAP)
        require(sealed.size > GCM_IV_LENGTH) { "Saved account data is invalid." }
        val iv = sealed.copyOfRange(0, GCM_IV_LENGTH)
        val ciphertext = sealed.copyOfRange(GCM_IV_LENGTH, sealed.size)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, checkNotNull(existingKey()) { "The key that seals this account is missing." }, GCMParameterSpec(GCM_TAG_LENGTH_BITS, iv))
        val rawKeyBytes = cipher.doFinal(ciphertext)
        return try {
            val identity = TaoIdentity.importRawJson(String(rawKeyBytes, StandardCharsets.UTF_8))
            // docs/client.md "Key rotation", "Device request keys": an identity an older build stored gets this
            // device's own keys — its device key and its request key — once.
            if (identity.hasDeviceKey() && identity.hasRequestKey()) identity
            else identity.withRequestKey().also { saveIdentity(it); identity.close() }
        } finally {
            rawKeyBytes.fill(0)
            sealed.fill(0)
            ciphertext.fill(0)
            iv.fill(0)
        }
    }

    fun saveIdentity(identity: TaoIdentity) {
        val rawKeyBytes = identity.exportRawJson().toByteArray(StandardCharsets.UTF_8)
        var iv: ByteArray? = null
        var ciphertext: ByteArray? = null
        var sealedBytes: ByteArray? = null
        try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
            val initializationVector = cipher.iv
            iv = initializationVector
            val encryptedBytes = cipher.doFinal(rawKeyBytes)
            ciphertext = encryptedBytes
            sealedBytes = initializationVector + encryptedBytes
            check(
                preferences.edit()
                    .putString(IDENTITY_KEY, Base64.encodeToString(sealedBytes, Base64.NO_WRAP))
                    .commit()
            ) {
                "Could not securely save the Tao account."
            }
        } finally {
            rawKeyBytes.fill(0)
            iv?.fill(0)
            ciphertext?.fill(0)
            sealedBytes?.fill(0)
        }
    }

    /** Whether account keys are kept here, without opening them. */
    fun hasIdentity(): Boolean = preferences.contains(IDENTITY_KEY)

    fun removeIdentity() {
        preferences.edit { remove(IDENTITY_KEY) }
    }

    /**
     * Leaves `accountId` on this device (docs/client.md "Deleting the account"): its keys and what is
     * kept here for it go at once, so no relaunch finds them; the server URL and the device id stay.
     */
    fun forgetAccount(accountId: String) {
        val editor = preferences.edit()
        accountKeys(accountId).forEach(editor::remove)
        check(editor.commit()) { "Could not remove the Tao account." }
        space.memory.bindings.forget(accountId)
        space.memory.keyChains.markStore = null
    }

    /**
     * The server this install talks to, or null before an invitation or a transfer brought one: no
     * client has a built-in server (docs/client.md "The server's address").
     */
    fun serverUrl(): String? = preferences.getString(SERVER_URL_KEY, null)?.takeIf(String::isNotBlank)

    fun saveServerUrl(value: String) {
        check(preferences.edit().putString(SERVER_URL_KEY, value.trim().trimEnd('/')).commit()) { "Could not save the server address." }
    }

    /**
     * docs/client.md "The server's address", existing installs, once at the first launch of this
     * version: an address the install stored is kept; an install with an account but none relied on the
     * built-in default of older builds, and gets it written once. Only whoever published those builds has
     * such a default (`taoFormerServer` in the build); without one this does nothing. An install without
     * an account stores nothing and shows the first run.
     */
    fun migrateServerAddress(formerDefault: String = BuildConfig.FORMER_SERVER_URL) {
        if (formerDefault.isEmpty() || preferences.contains(SERVER_URL_KEY) || !preferences.contains(IDENTITY_KEY)) return
        check(preferences.edit().putString(SERVER_URL_KEY, formerDefault).commit()) { "Could not save the server address." }
    }

    /** This install's device id when it has one, without making one: what a wipe push is checked against. */
    fun storedDeviceId(): String? = preferences.getString(DEVICE_ID_KEY, null)

    fun deviceId(): String = preferences.getString(DEVICE_ID_KEY, null) ?: UUID.randomUUID().toString().also {
        preferences.edit { putString(DEVICE_ID_KEY, it) }
    }

    /**
     * docs/client.md "Device request keys", Move to a New ID: this install takes a new device id; the
     * old one stays one of the account's devices on the server, for the person to erase.
     */
    fun replaceDeviceId(deviceId: String) {
        check(preferences.edit().putString(DEVICE_ID_KEY, deviceId).commit()) { "Could not save the new device ID." }
    }

    /** docs/client.md "Device request keys": where this device's request key is bound, `"origin device-id"` per entry. */
    override fun boundDevices(accountId: String): Set<String> =
        preferences.getStringSet(DEVICE_KEY_BOUND_PREFIX + accountId, null)?.toSet().orEmpty()

    override fun saveBoundDevices(accountId: String, entries: Set<String>) {
        preferences.edit(commit = true) { if (entries.isEmpty()) remove(DEVICE_KEY_BOUND_PREFIX + accountId) else putStringSet(DEVICE_KEY_BOUND_PREFIX + accountId, entries) }
    }

    /**
     * docs/client.md "Device request keys": the flag kept with an account whose device id another
     * installation bound first, so a relaunch shows the notice and stays off the network; its value is when.
     */
    fun deviceKeyBound(accountId: String): TaoDeviceKeyBoundNotice? =
        if (preferences.contains(DEVICE_KEY_TAKEN_PREFIX + accountId)) TaoDeviceKeyBoundNotice(preferences.getLong(DEVICE_KEY_TAKEN_PREFIX + accountId, 0L)) else null

    fun saveDeviceKeyBound(accountId: String, at: Long?) {
        preferences.edit(commit = true) { if (at == null) remove(DEVICE_KEY_TAKEN_PREFIX + accountId) else putLong(DEVICE_KEY_TAKEN_PREFIX + accountId, at) }
    }

    /**
     * This device asked its server to sign it out and may not have heard the answer (docs/client.md "Signing out"):
     * only then is a `403 device_signed_out` its own doing, and followed.
     */
    fun signOutAsked(accountId: String): Boolean = preferences.getBoolean(SIGN_OUT_ASKED_PREFIX + accountId, false)

    fun saveSignOutAsked(accountId: String, asked: Boolean) {
        val editor = preferences.edit()
        check((if (asked) editor.putBoolean(SIGN_OUT_ASKED_PREFIX + accountId, true) else editor.remove(SIGN_OUT_ASKED_PREFIX + accountId)).commit()) {
            "Could not save the sign-out."
        }
    }

    /** Our profile name as we last saw or set it, per account: what the IAM tells people. */
    fun profileName(accountId: String): String? = preferences.getString(PROFILE_NAME_PREFIX + accountId, null)

    fun saveProfileName(accountId: String, name: String) {
        preferences.edit { putString(PROFILE_NAME_PREFIX + accountId, name) }
    }

    /** Our profile photo, per account, at display scale (TaoProfileAvatar): what the IAM carries and Settings shows. */
    fun profileAvatar(accountId: String): TaoAttachment? = preferences.getString(PROFILE_AVATAR_PREFIX + accountId, null)
        ?.let { json -> runCatching { TaoAttachment.fromJson(JSONObject(json)) }.getOrNull() }

    fun saveProfileAvatar(accountId: String, avatar: TaoAttachment?) {
        preferences.edit {
            if (avatar == null) remove(PROFILE_AVATAR_PREFIX + accountId) else putString(PROFILE_AVATAR_PREFIX + accountId, avatar.toJson().toString())
        }
    }

    /** Our video avatar, per account (docs/protocol.md "Video avatars"): its description; the file is in [TaoAccountScope.avatarVideos]. */
    fun profileAvatarVideo(accountId: String): TaoAvatarVideo? = preferences.getString(PROFILE_AVATAR_VIDEO_PREFIX + accountId, null)
        ?.let { json -> runCatching { TaoAvatarVideo.fromJson(JSONObject(json)) }.getOrNull() }

    fun saveProfileAvatarVideo(accountId: String, video: TaoAvatarVideo?) {
        preferences.edit {
            if (video == null) remove(PROFILE_AVATAR_VIDEO_PREFIX + accountId) else putString(PROFILE_AVATAR_VIDEO_PREFIX + accountId, video.toJson().toString())
        }
    }

    /**
     * What we chose for our profile and the broker has not taken yet (docs/client.md "Profile
     * Publishing"): while a mark is set, what the broker says does not replace it.
     */
    fun ownProfile(accountId: String): TaoOwnProfile = TaoOwnProfile(profileName(accountId), profileAvatar(accountId), profileAvatarVideo(accountId),
        preferences.getBoolean(PROFILE_NAME_UNPUBLISHED_PREFIX + accountId, false), preferences.getBoolean(PROFILE_AVATAR_UNPUBLISHED_PREFIX + accountId, false))

    /** The whole profile in one write, so a mark never parts from what it marks. */
    fun saveOwnProfile(accountId: String, profile: TaoOwnProfile) {
        fun android.content.SharedPreferences.Editor.keep(key: String, value: String?) { if (value == null) remove(key) else putString(key, value) }
        fun android.content.SharedPreferences.Editor.mark(key: String, value: Boolean) { if (value) putBoolean(key, true) else remove(key) }
        preferences.edit {
            keep(PROFILE_NAME_PREFIX + accountId, profile.name)
            keep(PROFILE_AVATAR_PREFIX + accountId, profile.avatar?.toJson()?.toString())
            keep(PROFILE_AVATAR_VIDEO_PREFIX + accountId, profile.video?.toJson()?.toString())
            mark(PROFILE_NAME_UNPUBLISHED_PREFIX + accountId, profile.nameUnpublished)
            mark(PROFILE_AVATAR_UNPUBLISHED_PREFIX + accountId, profile.avatarUnpublished)
        }
    }

    /**
     * The block list as earlier builds kept it here, in plain preferences; it is sealed into
     * [TaoBlockList] now and read only once, to move it there.
     */
    fun legacyBlocked(accountId: String): Set<String> = preferences.getStringSet(BLOCKED_PREFIX + accountId, null)?.toSet().orEmpty()

    fun removeLegacyBlocked(accountId: String) {
        if (preferences.contains(BLOCKED_PREFIX + accountId)) preferences.edit { remove(BLOCKED_PREFIX + accountId) }
    }

    /**
     * docs/client.md "Frozen accounts": the flag kept with the account while it is frozen, so a relaunch
     * shows the notice before any network answer; its value is `frozen_at` (0 when not known yet).
     */
    fun frozen(accountId: String): TaoFrozenNotice? =
        if (preferences.contains(FROZEN_PREFIX + accountId)) TaoFrozenNotice(preferences.getLong(FROZEN_PREFIX + accountId, 0L).takeIf { it > 0 }) else null

    fun saveFrozen(accountId: String, frozenAt: Long?) {
        preferences.edit { putLong(FROZEN_PREFIX + accountId, frozenAt ?: 0L) }
    }

    fun clearFrozen(accountId: String) {
        if (preferences.contains(FROZEN_PREFIX + accountId)) preferences.edit { remove(FROZEN_PREFIX + accountId) }
    }

    /**
     * docs/client.md "Key rotation": the flag kept with an account another device reissued the keys of
     * without this one, so a relaunch shows the notice and stays off the network; its value is when.
     */
    fun keysLeftOut(accountId: String): TaoKeysLeftOutNotice? =
        if (preferences.contains(KEYS_LEFT_OUT_PREFIX + accountId)) TaoKeysLeftOutNotice(preferences.getLong(KEYS_LEFT_OUT_PREFIX + accountId, 0L)) else null

    /** docs/client.md "Account settings": the account's merged entries and whether a change has not gone yet ([TaoAccountSettings.encode]). */
    fun accountSettings(accountId: String): String? = preferences.getString(ACCOUNT_SETTINGS_PREFIX + accountId, null)

    fun saveAccountSettings(accountId: String, text: String) {
        preferences.edit(commit = true) { putString(ACCOUNT_SETTINGS_PREFIX + accountId, text) }
    }

    /**
     * docs/client.md "Retired keys": the `learned_at` marks of the key chains this account's device holds, kept in the
     * identity's preferences (a wipe clears them, leaving the account removes them) as one JSON object.
     */
    fun chainMarks(accountId: String): TaoKeyChainMarkStore = object : TaoKeyChainMarkStore {
        override fun load(): Map<String, Long> {
            val json = try { org.json.JSONObject(preferences.getString(KEY_CHAIN_MARKS_PREFIX + accountId, null) ?: return emptyMap()) }
                catch (_: Exception) { return emptyMap() }
            return json.keys().asSequence().associateWith { json.optLong(it) }.filterValues { it > 0 }
        }
        override fun save(marks: Map<String, Long>) {
            preferences.edit(commit = true) { putString(KEY_CHAIN_MARKS_PREFIX + accountId, org.json.JSONObject(marks).toString()) }
        }
    }

    fun saveKeysLeftOut(accountId: String, at: Long) {
        preferences.edit(commit = true) { putLong(KEYS_LEFT_OUT_PREFIX + accountId, at) }
    }

    /** Whether the server last said it runs Mini Apps, per account: the Apps tab is there from launch, before any sync. */
    fun miniAppsAdvertised(accountId: String): Boolean = preferences.getBoolean(MINI_APPS_PREFIX + accountId, false)

    fun saveMiniAppsAdvertised(accountId: String, advertised: Boolean) {
        if (miniAppsAdvertised(accountId) != advertised) preferences.edit { putBoolean(MINI_APPS_PREFIX + accountId, advertised) }
    }

    /** The onboarding pages an account set up here has still ahead of it; none for an account set up before they existed. */
    fun onboardingStage(accountId: String): TaoOnboardingStage? =
        preferences.getString(ONBOARDING_PREFIX + accountId, null)?.let { stage -> TaoOnboardingStage.entries.firstOrNull { it.name == stage } }

    fun saveOnboardingStage(accountId: String, stage: TaoOnboardingStage?) {
        preferences.edit { if (stage == null) remove(ONBOARDING_PREFIX + accountId) else putString(ONBOARDING_PREFIX + accountId, stage.name) }
    }

    fun isDeviceRegistered(): Boolean = preferences.getBoolean(DEVICE_REGISTERED_KEY, false)

    fun markDeviceRegistered() {
        check(preferences.edit().putBoolean(DEVICE_REGISTERED_KEY, true).commit()) {
            "Could not save the Tao device registration state."
        }
    }

    private fun existingKey(): SecretKey? = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }.getKey(keyAlias, null) as? SecretKey

    private fun getOrCreateKey(): SecretKey {
        existingKey()?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                keyAlias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build()
        )
        return generator.generateKey()
    }

    internal companion object {
        /** The preferences that belong to `accountId`: the keys of the account here, its name, photo and onboarding, and its Mini Apps flag. */
        fun accountKeys(accountId: String): List<String> =
            listOf(IDENTITY_KEY, PROFILE_NAME_PREFIX + accountId, PROFILE_AVATAR_PREFIX + accountId, PROFILE_AVATAR_VIDEO_PREFIX + accountId,
                PROFILE_NAME_UNPUBLISHED_PREFIX + accountId, PROFILE_AVATAR_UNPUBLISHED_PREFIX + accountId, ONBOARDING_PREFIX + accountId,
                MINI_APPS_PREFIX + accountId, BLOCKED_PREFIX + accountId, FROZEN_PREFIX + accountId, KEYS_LEFT_OUT_PREFIX + accountId,
                ACCOUNT_SETTINGS_PREFIX + accountId, DEVICE_KEY_BOUND_PREFIX + accountId, DEVICE_KEY_TAKEN_PREFIX + accountId,
                KEY_CHAIN_MARKS_PREFIX + accountId, SIGN_OUT_ASKED_PREFIX + accountId)

        const val PREFERENCES = "tao_identity"
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        /** The Keystore key the account keys are sealed with (a wipe deletes it, docs/client.md "Remote wipe"). */
        const val KEY_ALIAS = "tao_identity_aes_gcm_v1"
        const val GCM_IV_LENGTH = 12
        const val GCM_TAG_LENGTH_BITS = 128
        const val IDENTITY_KEY = "encrypted_identity"
        const val SERVER_URL_KEY = "server_url"
        const val DEVICE_ID_KEY = "device_id"
        const val DEVICE_REGISTERED_KEY = "device_registered"
        const val PROFILE_NAME_PREFIX = "profile_name:"
        const val PROFILE_AVATAR_PREFIX = "profile_avatar:"
        const val PROFILE_AVATAR_VIDEO_PREFIX = "profile_avatar_video:"
        const val PROFILE_NAME_UNPUBLISHED_PREFIX = "profile_name_unpublished:"
        const val PROFILE_AVATAR_UNPUBLISHED_PREFIX = "profile_avatar_unpublished:"
        const val ONBOARDING_PREFIX = "onboarding:"
        const val MINI_APPS_PREFIX = "mini_apps:"
        const val BLOCKED_PREFIX = "blocked:"
        const val FROZEN_PREFIX = "frozen:"
        const val KEYS_LEFT_OUT_PREFIX = "keys_left_out:"
        const val ACCOUNT_SETTINGS_PREFIX = "account_settings:"
        const val DEVICE_KEY_BOUND_PREFIX = "device_key_bound:"
        const val DEVICE_KEY_TAKEN_PREFIX = "device_key_taken:"
        const val SIGN_OUT_ASKED_PREFIX = "sign_out_asked:"
        const val KEY_CHAIN_MARKS_PREFIX = "key_chain_learned_at:"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
    }
}
