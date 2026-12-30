package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

/** Deleting the account (docs/client.md "Deleting the account"): what a 410 means, and what leaving the account takes. */
class TaoAccountDeletionTest {
    @get:Rule val folder = TemporaryFolder()

    private val url = "https://taos.example"
    private val gone = "A".repeat(43)
    private val other = "B".repeat(43)
    private val vaultId = "V".repeat(43)

    @Test fun onlyA410SaysTheAccountIsDeleted() {
        assertTrue(taoAccountDeleted(TaoServerException(410, "Tao server returned HTTP 410: {\"error\":\"account deleted\"}", "account deleted")))
        assertTrue(taoAccountDeleted(TaoServerException(410, "Tao server returned HTTP 410")))
        // A deleted contact is an unknown account and a removed device an unknown device: 404, never this.
        listOf(400, 401, 403, 404, 409, 429, 500, 503).forEach {
            assertFalse("$it", taoAccountDeleted(TaoServerException(it, "Tao server returned HTTP $it", "account not found")))
        }
        assertFalse(taoAccountDeleted(IOException("Failed to connect")))
        assertFalse(taoAccountDeleted(IllegalStateException("account deleted")))
        assertFalse(taoAccountDeleted(null))
    }

    @Test fun leavingAnAccountTakesItsFilesAndKeepsEveryoneElses() {
        val root = folder.root
        val legacy = File(root, "databases/tao.db")
        val blobs = File(root, "encrypted-files")
        val vault = File(root, "file-vault")
        fun store(account: String, server: String = url) = TaoStoreScope.database(legacy, server, account)
        fun touch(file: File) = file.apply { parentFile?.mkdirs(); writeText("x") }
        val store = store(gone)
        // What the account keeps: its store and SQLite's files beside it, its file cache, its vault ledgers.
        val taken = listOf(store, File(store.path + "-wal"), File(store.path + "-shm"), File(store.path + "-journal"),
            File(TaoBlobCache.directoryOf(blobs, url, gone), "file-1.enc"), File(TaoBlobCache.directoryOf(blobs, url, gone), "cache.properties"),
            taoVaultDeviceFile(vault, url, gone, "phone"), taoVaultJournalFile(vault, url, gone, "phone", vaultId),
            // and the plain ledgers an older version kept, if any are left.
            taoVaultLegacyFile(taoVaultDeviceFile(vault, url, gone, "phone")), taoVaultLegacyFile(taoVaultJournalFile(vault, url, gone, "phone", vaultId))).map(::touch)
        // Another account here, the same id on another server, the old unclaimed database, the device's own settings.
        val kept = listOf(store(other), File(store(other).path + "-wal"), File(TaoBlobCache.directoryOf(blobs, url, other), "file-2.enc"),
            taoVaultDeviceFile(vault, url, other, "phone"), taoVaultJournalFile(vault, url, other, "phone", vaultId),
            store(gone, "https://elsewhere.example"), legacy, File(root, "shared_prefs/tao_identity.xml")).map(::touch)

        taoAccountFiles(store, blobs, vault, url, gone, "phone", setOf(vaultId)).forEach { it.deleteRecursively() }

        taken.forEach { assertFalse(it.path, it.exists()) }
        assertFalse(TaoBlobCache.directoryOf(blobs, url, gone).exists())
        kept.forEach { assertTrue(it.path, it.exists()) }
    }

    @Test fun theOldDatabaseGoesWithTheAccountThatClaimedIt() {
        val legacy = File(folder.root, "databases/tao.db").apply { parentFile?.mkdirs(); writeText("history") }
        TaoStoreScope.claimLegacy(legacy, url, gone)
        val store = TaoStoreScope.database(legacy, url, gone)
        assertEquals(legacy, store)

        taoAccountFiles(store, File(folder.root, "encrypted-files"), File(folder.root, "file-vault"), url, gone, "phone", emptySet())
            .forEach { it.deleteRecursively() }

        assertFalse(legacy.exists())
        // The claim stays: the old database never passes to another account.
        assertTrue(File(legacy.path + ".owner").exists())
        assertEquals(File(legacy.parentFile, "tao-${TaoStoreScope.key(url, other)}.db"), TaoStoreScope.database(legacy, url, other))
    }

    @Test fun leavingAnAccountForgetsItsKeysNameAndPhotoButNotTheDevice() {
        val keys = TaoIdentityStore.accountKeys(gone)
        assertEquals(listOf("encrypted_identity", "profile_name:$gone", "profile_avatar:$gone", "profile_avatar_video:$gone",
            "profile_name_unpublished:$gone", "profile_avatar_unpublished:$gone", "onboarding:$gone", "mini_apps:$gone",
            "blocked:$gone", "frozen:$gone", "keys_left_out:$gone", "account_settings:$gone", "device_key_bound:$gone", "device_key_taken:$gone",
            // docs/client.md "Retired keys": the learned_at marks go with the account.
            "key_chain_learned_at:$gone",
            // docs/client.md "Signing out": that it was asked for is the account's too.
            "sign_out_asked:$gone"), keys)
        assertFalse(keys.any { it in setOf("server_url", "device_id", "device_registered") || it.endsWith(other) })
    }
}
