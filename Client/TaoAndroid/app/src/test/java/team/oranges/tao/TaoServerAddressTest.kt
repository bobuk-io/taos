package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files

/**
 * docs/client.md "The server's address": what an address is, as tao-core and the broker read one; the
 * broker's `public_url`; what moves when it changes; and the one step for installs from before it.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoServerAddressTest {
    @Test fun anHttpsOriginIsNormalized() {
        mapOf(
            "https://chat.example.org" to "https://chat.example.org",
            "https://Chat.Example.ORG/" to "https://chat.example.org",
            "HTTPS://chat.example.org:443" to "https://chat.example.org",
            "https://chat.example.org:8443" to "https://chat.example.org:8443",
            "  https://chat.example.org  " to "https://chat.example.org",
            "https://[2001:DB8::1]" to "https://[2001:db8::1]",
        ).forEach { (input, expected) -> assertEquals(input, expected, TaoServerAddress.normalize(input, allowLocalHttp = false)) }
    }

    @Test fun anythingButAnOriginIsRefused() {
        listOf(
            "", "chat.example.org", "ftp://chat.example.org", "http://chat.example.org", "https://chat.example.org/taos",
            "https://chat.example.org?x=1", "https://chat.example.org#x", "https://user@chat.example.org", "https://chat.example.org:0",
            "https://chat.example.org:99999", "https://chat.example.org:", "https://", "https://chat example.org", "https://.example.org",
            "https://[::1",
        ).forEach { assertNull(it, TaoServerAddress.normalize(it, allowLocalHttp = true)) }
    }

    @Test fun plainHttpOnlyForTheDevelopmentStackInADebugBuild() {
        for (local in listOf("http://localhost:8000", "http://127.0.0.1", "http://[::1]:8000", "http://10.0.2.2:8000")) {
            assertEquals(local, TaoServerAddress.normalize(local, allowLocalHttp = true))
            assertNull(local, TaoServerAddress.normalize(local, allowLocalHttp = false))
        }
        assertEquals("http://localhost", TaoServerAddress.normalize("http://localhost:80/", allowLocalHttp = true))
        assertNull(TaoServerAddress.normalize("http://10.0.2.3", allowLocalHttp = true))
    }

    @Test fun addressesCompareNormalized() {
        assertTrue(TaoServerAddress.same("https://Chat.example.org:443/", "https://chat.example.org"))
        assertFalse(TaoServerAddress.same("https://chat.example.org", "https://chat.example.org:8443"))
        assertFalse(TaoServerAddress.same("not a server", "not a server"))
        assertEquals("chat.example.org:8443", TaoServerAddress.displayHost("https://chat.example.org:8443/"))
    }

    @Test fun aBrokerNamesItsAddressOnlyWhenItHasOne() {
        assertEquals("https://chat.example.org", taoPublicUrl(JSONObject("""{"public_url":"https://Chat.example.org/"}""")))
        assertNull(taoPublicUrl(JSONObject("""{"name":"tao"}""")))
        assertNull(taoPublicUrl(JSONObject("""{"public_url":null}""")))
        assertNull(taoPublicUrl(JSONObject("""{"public_url":"https://chat.example.org/taos"}""")))
        assertNull(taoPublicUrl(JSONObject("""{"public_url":"http://localhost:8000"}"""), allowLocalHttp = false))
        assertEquals(setOf("blocks", "reports"), taoCapabilities(JSONObject("""{"capabilities":["blocks","reports"]}""")))
    }

    /** Step 3: the database, SQLite's files beside it and the file cache take the new address's names, the database last. */
    @Test fun aMoveTakesTheStoreAndTheFileCacheToTheNewAddress() {
        val root = Files.createTempDirectory("tao-move").toFile()
        try {
            val legacy = File(root, "tao.db")
            val blobs = File(root, "encrypted-files")
            val old = "https://taos.example"
            val new = "https://chat.example.org"
            val oldDatabase = TaoStoreScope.database(legacy, old, "acct")
            oldDatabase.writeText("history")
            File(oldDatabase.path + "-wal").writeText("wal")
            TaoBlobCache.directoryOf(blobs, old, "acct").apply { mkdirs(); File(this, "file").writeText("cached") }
            val newDatabase = TaoStoreScope.database(legacy, new, "acct")
            val moves = taoServerScopeMoves(oldDatabase, newDatabase, blobs, old, new, "acct")
            assertEquals(oldDatabase to newDatabase, moves.last())
            taoMoveFiles(moves)
            assertEquals("history", newDatabase.readText())
            assertEquals("wal", File(newDatabase.path + "-wal").readText())
            assertEquals("cached", File(TaoBlobCache.directoryOf(blobs, new, "acct"), "file").readText())
            assertFalse(oldDatabase.exists())
            assertFalse(TaoBlobCache.directoryOf(blobs, old, "acct").exists())
            // Run again, nothing is left to move and nothing breaks.
            taoMoveFiles(moves)
            assertEquals("history", newDatabase.readText())
        } finally {
            root.deleteRecursively()
        }
    }

    /** A file-vault ledger is sealed under its own name: it is opened under the old one and sealed anew. */
    @Test fun aVaultLedgerIsSealedAnewUnderItsNewName() {
        val root = Files.createTempDirectory("tao-vault-move").toFile()
        try {
            val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
            val from = taoVaultDeviceFile(root, "https://taos.example", "acct", "device")
            val to = taoVaultDeviceFile(root, "https://chat.example.org", "acct", "device")
            TaoFileVaultDeviceState(from, sealer).desire(true, "vault", emptyList())
            val before = TaoFileVaultDeviceState(from, sealer).snapshot().toString()
            taoMoveVaultLedger(from, to, sealer)
            assertFalse(from.exists())
            assertEquals(before, TaoFileVaultDeviceState(to, sealer).snapshot().toString())
        } finally {
            root.deleteRecursively()
        }
    }

    /** Existing installs: a stored address is kept; an account without one gets the old default once; no account, nothing. */
    @Test fun anInstallFromBeforeKeepsItsServer() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val preferences = context.getSharedPreferences("tao_identity", Context.MODE_PRIVATE)
        preferences.edit().clear().commit()
        val store = TaoIdentityStore(TaoAccountScope.primary(context))
        val former = "https://former.example.org"
        store.migrateServerAddress(former)
        assertNull(store.serverUrl())
        preferences.edit().putString(TaoIdentityStore.IDENTITY_KEY, "sealed").commit()
        store.migrateServerAddress("") // a build with no former default
        assertNull(store.serverUrl())
        store.migrateServerAddress(former)
        assertEquals(former, store.serverUrl())
        preferences.edit().putString(TaoIdentityStore.SERVER_URL_KEY, "https://chat.example.org").commit()
        store.migrateServerAddress(former)
        assertEquals("https://chat.example.org", store.serverUrl())
        preferences.edit().clear().commit()
    }
}
