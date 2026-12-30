package team.oranges.tao

import org.json.JSONObject
import team.oranges.tao.core.ChainReplacement
import team.oranges.tao.core.KeyBundleData
import team.oranges.tao.core.chainReplacementData
import team.oranges.tao.core.accountIdForSigningPublicKeyData
import team.oranges.tao.core.keyChainSigningKeysData
import team.oranges.tao.core.safetyCodeData
import team.oranges.tao.core.verifyKeyBundleSignatureData
import team.oranges.tao.core.verifyKeyBundleV2Data
import team.oranges.tao.core.verifyKeyChainData

/**
 * docs/client.md "Key rotation": the key chains one account's sessions have seen, by account id, as its broker
 * sent them (JSON arrays). Only a chain that holds for its account — checked by the core — is kept,
 * so nothing here is the broker's word alone. Memory only: after a launch a contact whose stored key
 * does not name its account is looked up again ([needsLookup]), which brings its chain back.
 */
/** The capability of brokers with key rotation (docs/protocol.md "Key rotation and device keys"). */
internal const val TAO_KEY_ROTATION = "key-rotation"

/** The capability of brokers that keep signed key bundles (docs/protocol.md "Key bundle v2"): keys without one are not taken on first sight. */
internal const val TAO_KEY_BUNDLE_V2 = "key-bundle-v2"

internal class TaoKeyChains {
    private val chains = java.util.concurrent.ConcurrentHashMap<String, Pair<String, List<String>>>()
    /**
     * docs/protocol.md "Retired keys": a chain that holds but does not continue the held one — two chains for one
     * account. The held one stays; this one waits for the person (the changed-key notice), by account id.
     */
    private val conflicts = java.util.concurrent.ConcurrentHashMap<String, String>()

    /**
     * docs/client.md "Retired keys": when this device first learned of each record of each chain it holds, in Unix ms,
     * keyed `account id`, `generation`, `signing_public_key` ([markKey]). Set once, never moved; kept by [markStore]
     * (the identity's preferences, per own account) — null keeps them in memory only (a hermetic launch, a JVM test).
     */
    private val marks = java.util.concurrent.ConcurrentHashMap<String, Long>()
    @Volatile var markStore: TaoKeyChainMarkStore? = null
        set(value) {
            synchronized(this) {
                field = value
                marks.clear()
                value?.let { store -> runCatching { store.load() }.getOrNull()?.let(marks::putAll) }
            }
        }

    /** Told once per chain set aside ([conflict]), with its account id: the repository's Activity line for the own account. */
    @Volatile var onConflict: ((accountId: String) -> Unit)? = null

    /** What [register] decides between a held chain and an offered one; the core's `chain_replacement` unless a test says otherwise. */
    @Volatile var replacement: (heldJson: String, offeredJson: String) -> ChainReplacement = { held, offered -> chainReplacementData(held, offered) }

    /**
     * Keeps `chainJson` for `accountId` when it holds for its own last key and continues the chain held here
     * (docs/protocol.md "Retired keys": `replace`); the same or a shorter one changes nothing (`keep`); any other is a
     * `conflict`, held aside ([conflict]). An empty or malformed one changes nothing (null). Every record of the chain
     * kept gets its `learned_at` mark now unless it has one.
     */
    fun register(accountId: String, chainJson: String?, now: Long = System.currentTimeMillis()): ChainReplacement? {
        val array = try { org.json.JSONArray(chainJson ?: return null) } catch (_: Exception) { return null }
        if (array.length() == 0) return null
        val last = array.optJSONObject(array.length() - 1)?.optString("signing_public_key")?.takeIf(String::isNotEmpty) ?: return null
        return try {
            if (!verifyKeyChainData(accountId, chainJson, last, null)) return null
            val keys = keyChainSigningKeysData(chainJson, last)
            var outcome: ChainReplacement = ChainReplacement.REPLACE
            chains.compute(accountId) { _, known ->
                outcome = if (known == null) ChainReplacement.REPLACE else replacement(known.first, chainJson)
                if (outcome == ChainReplacement.REPLACE) chainJson to keys else known
            }
            when (outcome) {
                ChainReplacement.REPLACE -> { conflicts.remove(accountId); mark(accountId, chainJson, now) }
                ChainReplacement.CONFLICT -> if (conflicts.put(accountId, chainJson) != chainJson) onConflict?.invoke(accountId)
                ChainReplacement.KEEP -> chains[accountId]?.let { mark(accountId, it.first, now) }
            }
            outcome
        } catch (_: LinkageError) {
            // No native core (a JVM unit test): nothing can be checked, so nothing is kept.
            null
        }
    }

    /** The chain's JSON and its signing keys (oldest first, the current one last), or null. */
    fun chain(accountId: String): Pair<String, List<String>>? = chains[accountId]

    /** The chain offered for `accountId` that does not continue the held one (docs/protocol.md "Retired keys"), or null. */
    fun conflict(accountId: String): String? = conflicts[accountId]

    /**
     * The person accepted `accountId`'s changed keys, `signingPublicKey` (docs/client.md "Retired keys", Chains): the
     * chain held aside, when it ends in that key, replaces the held one.
     */
    fun acceptConflict(accountId: String, signingPublicKey: String?, now: Long = System.currentTimeMillis()) {
        val offered = conflicts[accountId] ?: return
        val array = try { org.json.JSONArray(offered) } catch (_: Exception) { return }
        val last = array.optJSONObject(array.length() - 1)?.optString("signing_public_key")?.takeIf(String::isNotEmpty) ?: return
        if (last != signingPublicKey) return
        conflicts.remove(accountId, offered)
        try {
            chains[accountId] = offered to keyChainSigningKeysData(offered, last)
            mark(accountId, offered, now)
        } catch (_: LinkageError) { }
    }

    /**
     * The `learned_at` marks of `chainJson`'s records (docs/client.md "Retired keys"), by generation, as the core's
     * `envelope_key_verdict` takes them; a record without one is marked `now` here first.
     */
    fun learnedAt(accountId: String, chainJson: String, now: Long = System.currentTimeMillis()): Map<UInt, Long> {
        mark(accountId, chainJson, now)
        val array = try { org.json.JSONArray(chainJson) } catch (_: Exception) { return emptyMap() }
        return (0 until array.length()).mapNotNull { index ->
            val record = array.optJSONObject(index) ?: return@mapNotNull null
            val generation = record.optLong("generation", -1L).takeIf { it >= 0 } ?: return@mapNotNull null
            marks[markKey(accountId, generation, record.optString("signing_public_key"))]?.let { generation.toUInt() to it }
        }.toMap()
    }

    /** Marks every record of `chainJson` not marked yet with `now`, and keeps the marks when one was added. */
    private fun mark(accountId: String, chainJson: String, now: Long) {
        val array = try { org.json.JSONArray(chainJson) } catch (_: Exception) { return }
        var added = false
        for (index in 0 until array.length()) {
            val record = array.optJSONObject(index) ?: continue
            val generation = record.optLong("generation", -1L).takeIf { it >= 0 } ?: continue
            if (marks.putIfAbsent(markKey(accountId, generation, record.optString("signing_public_key")), now) == null) added = true
        }
        if (added) synchronized(this) { markStore?.let { store -> runCatching { store.save(HashMap(marks)) } } }
    }

    /** Whether `signingKey` cannot be checked for `accountId` without asking the broker: it does not name the account and no chain here has it. */
    fun needsLookup(accountId: String, signingKey: String): Boolean {
        val named = try { accountIdForSigningPublicKeyData(signingKey) } catch (_: Exception) { null } catch (_: LinkageError) { return false }
        if (named == accountId) return false
        return chains[accountId]?.second?.contains(signingKey) != true
    }

    /** The chains and the conflicts go; the marks stay with [markStore] (setting it, null included, reloads them). */
    fun clear() { chains.clear(); conflicts.clear() }

    companion object {
        fun markKey(accountId: String, generation: Long, signingPublicKey: String) = "$accountId $generation $signingPublicKey"
    }
}

/** Where [TaoKeyChains] keeps its `learned_at` marks (docs/client.md "Retired keys"): the identity's preferences. */
internal interface TaoKeyChainMarkStore {
    fun load(): Map<String, Long>
    fun save(marks: Map<String, Long>)
}

/** docs/protocol.md "Key bundle v2": an account's checkable signature over its two keys and when it was made (ms). */
internal data class TaoKeyBundle(val version: Int, val issuedAt: Long, val signature: String) {
    fun toJson(): JSONObject = JSONObject().put("version", version).put("issued_at", issuedAt).put("signature", signature)
    fun toCore() = KeyBundleData(version.toUInt(), issuedAt, signature)

    companion object {
        fun fromJson(json: JSONObject?): TaoKeyBundle? {
            if (json == null) return null
            val signature = json.optString("signature").takeIf(String::isNotEmpty) ?: return null
            return TaoKeyBundle(json.optInt("version"), json.optLong("issued_at"), signature)
        }
        fun fromCore(data: KeyBundleData) = TaoKeyBundle(data.version.toInt(), data.issuedAt, data.signature)
    }
}

/**
 * Keys the broker offered that differ from the pinned ones, held aside with when they came (docs/client.md "Key pinning").
 * [unsigned]: the first keys of an account with no signed bundle, on a broker that lists `key-bundle-v2` — stored, but
 * held like a change: nobody vouched for the encryption key, so nothing is sealed to it until the person decides.
 */
internal data class TaoPendingKeys(val signingPublicKey: String?, val encryptionPublicKey: String, val keyBundle: TaoKeyBundle?, val seenAt: Long,
                                   val unsigned: Boolean = false) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("signing_public_key", signingPublicKey ?: JSONObject.NULL)
        put("encryption_public_key", encryptionPublicKey)
        put("key_bundle", keyBundle?.toJson() ?: JSONObject.NULL)
        put("seen_at", seenAt)
        if (unsigned) put("unsigned", true)
    }

    companion object {
        fun fromJson(json: JSONObject?): TaoPendingKeys? {
            if (json == null) return null
            val encryption = json.optString("encryption_public_key").takeIf(String::isNotEmpty) ?: return null
            val signing = if (json.isNull("signing_public_key")) null else json.optString("signing_public_key").takeIf(String::isNotEmpty)
            return TaoPendingKeys(signing, encryption, TaoKeyBundle.fromJson(json.optJSONObject("key_bundle")), json.optLong("seen_at"),
                unsigned = json.optBoolean("unsigned", false))
        }
    }
}

/**
 * Whether the keys offered for an account are its own (docs/client.md "Key pinning and the safety code",
 * step 1): the Rust core's math, or a stand-in for the JVM tests, which have no native library.
 */
internal fun interface TaoKeyCheck {
    fun check(accountId: String, signingPublicKey: String, encryptionPublicKey: String, bundle: TaoKeyBundle?): Outcome

    /**
     * [CONFLICT]: the keys are bound only by a chain that holds but does not continue the one held here
     * (docs/protocol.md "Retired keys", [TaoKeyChains.conflict]) — the changed-key path, never taken as they are.
     */
    enum class Outcome { VERIFIED, UNBOUND, KEY_NAMES_ANOTHER_ACCOUNT, BUNDLE_INVALID, CONFLICT }

    companion object {
        /**
         * tao-core: the id must be the hash of the signing key — or the account's chain ([TaoKeyChains], docs/client.md
         * "Key rotation") must hold for the id and both keys; the bundle, when there is one, must verify under the key.
         */
        fun core(keyChains: TaoKeyChains) = TaoKeyCheck { accountId, signing, encryption, bundle ->
            try {
                val chain = keyChains.chain(accountId)
                val named = try { accountIdForSigningPublicKeyData(signing) } catch (_: Exception) { null }
                val aside = keyChains.conflict(accountId)
                when {
                    named != accountId && (chain == null || !verifyKeyChainData(accountId, chain.first, signing, encryption)) ->
                        if (aside != null && verifyKeyChainData(accountId, aside, signing, encryption)) Outcome.CONFLICT
                        else Outcome.KEY_NAMES_ANOTHER_ACCOUNT
                    bundle == null -> Outcome.UNBOUND
                    named == accountId && verifyKeyBundleV2Data(accountId, signing, encryption, bundle.toCore()) -> Outcome.VERIFIED
                    named != accountId && verifyKeyBundleSignatureData(signing, encryption, bundle.toCore()) -> Outcome.VERIFIED
                    else -> Outcome.BUNDLE_INVALID
                }
            } catch (_: LinkageError) {
                // No native core (a JVM unit test): nothing can be checked, so only the keys are compared.
                Outcome.UNBOUND
            }
        }
    }
}

/**
 * docs/client.md "Key pinning and the safety code", step 2: what to do with the keys a payload offers for
 * a contact, given what is pinned. Pure, so the engine's one write of a contact asks it and the tests can.
 */
internal object TaoKeyPinning {
    sealed class Decision {
        /** Store these: the first keys, the same keys (with a bundle not held before), or a rotation the account signed. */
        data class Apply(val signingPublicKey: String?, val encryptionPublicKey: String, val keyBundle: TaoKeyBundle?) : Decision()
        /** Keep the pinned keys, hold these aside and tell the person. */
        data class Hold(val pending: TaoPendingKeys) : Decision()
        /**
         * docs/client.md "Key pinning and the safety code": the first keys of an account with no signed bundle on a
         * broker that lists `key-bundle-v2`. Stored — the signing key names the account, so its messages are read —
         * with [pending] (`unsigned`) set, so sending waits until a signed bundle comes or the person accepts the key.
         */
        data class Unsigned(val signingPublicKey: String, val encryptionPublicKey: String, val pending: TaoPendingKeys) : Decision()
        /** Nobody's keys: store nothing of them. */
        data class Refuse(val reason: String) : Decision()
    }

    const val KEY_NAMES_ANOTHER_ACCOUNT = "the signing key is not the one the account id names"
    const val BUNDLE_INVALID = "the key bundle is malformed or does not verify under the signing key"

    /**
     * `bundleRequired`: the broker lists `key-bundle-v2`, so an account without a signed bundle is no longer taken on
     * first sight. `chained`: the account has a key chain that holds ([TaoKeyChains]), which binds its encryption key
     * as a bundle does. An unsigned pin (its pending keys `unsigned`) counts as no pin.
     */
    fun decide(pinned: TaoContact?, offered: TaoContact, now: Long = System.currentTimeMillis(), check: TaoKeyCheck,
               bundleRequired: Boolean = false, chained: Boolean = false): Decision {
        var verified = false
        val signing = offered.signingPublicKey.takeIf(String::isNotEmpty)
        if (signing != null) when (check.check(offered.accountId, signing, offered.encryptionPublicKey, offered.keyBundle)) {
            TaoKeyCheck.Outcome.KEY_NAMES_ANOTHER_ACCOUNT -> return Decision.Refuse(KEY_NAMES_ANOTHER_ACCOUNT)
            TaoKeyCheck.Outcome.BUNDLE_INVALID -> return Decision.Refuse(BUNDLE_INVALID)
            TaoKeyCheck.Outcome.VERIFIED -> verified = true
            TaoKeyCheck.Outcome.UNBOUND -> Unit
            // docs/protocol.md "Retired keys": two chains for one account — the pin stays, the person decides.
            TaoKeyCheck.Outcome.CONFLICT -> return Decision.Hold(TaoPendingKeys(signing, offered.encryptionPublicKey, offered.keyBundle, now))
        }
        val signingKey = signing ?: pinned?.signingPublicKey?.takeIf(String::isNotEmpty)
        val unsignedPin = pinned?.pendingKeys?.unsigned == true
        // docs/client.md "Key pinning and the safety code": on a broker with `key-bundle-v2`, keys nobody signed are not
        // taken on first sight — stored with sending paused, until a signed bundle (or a chain) binds them.
        val bound = verified || (chained && signing != null)
        if (bundleRequired && !bound && signingKey != null && (unsignedPin || (pinned == null && signing != null))) {
            val held = pinned?.pendingKeys?.takeIf { unsignedPin && taoSameKey(it.encryptionPublicKey, offered.encryptionPublicKey) }
            return Decision.Unsigned(signingKey, offered.encryptionPublicKey,
                held ?: TaoPendingKeys(signingKey, offered.encryptionPublicKey, null, now, unsigned = true))
        }
        if (pinned == null || unsignedPin) return Decision.Apply(signingKey, offered.encryptionPublicKey, if (verified) offered.keyBundle else null)
        if (taoSameKey(pinned.encryptionPublicKey, offered.encryptionPublicKey)) {
            // The same keys; a verified bundle newer than the one held is worth keeping.
            val bundle = if (verified && (pinned.keyBundle?.issuedAt ?: 0L) < (offered.keyBundle?.issuedAt ?: 0L)) offered.keyBundle else pinned.keyBundle
            return Decision.Apply(signingKey, offered.encryptionPublicKey, bundle)
        }
        // Another encryption key: signed by the account itself and newer than what is pinned it is a rotation; anything else waits.
        val bundle = offered.keyBundle
        if (verified && bundle != null && (pinned.keyBundle?.issuedAt ?: 0L) < bundle.issuedAt) return Decision.Apply(signingKey, offered.encryptionPublicKey, bundle)
        return Decision.Hold(TaoPendingKeys(signing, offered.encryptionPublicKey, offered.keyBundle, now))
    }

    /** `taos://safety-code/{own account id}/{contact account id}/{60 digits}`: the Baukode of Contact Info. */
    fun link(ownAccountId: String, contactAccountId: String, digits: String) = "taos://safety-code/$ownAccountId/$contactAccountId/$digits"

    /** The 60 digits as three lines of four groups of five. */
    fun formatted(digits: String): String = digits.chunked(5).chunked(4).joinToString("\n") { it.joinToString(" ") }
}

/** A contact whose offered key was held aside, or whose keys were refused, by the engine's last writes. */
internal data class TaoKeyNotice(val accountId: String, val displayName: String, val refusedReason: String?, val unsigned: Boolean = false)

/** docs/protocol.md "Safety code": the 60 digits two people compare, the same from either side; null for keys that are not keys. */
internal fun taoSafetyCode(aSigning: String, aEncryption: String, bSigning: String, bEncryption: String): String? =
    try { safetyCodeData(aSigning, aEncryption, bSigning, bEncryption) } catch (_: Exception) { null } catch (_: LinkageError) { null }
