package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * docs/client.md "Remote wipe" on Android: which signals count, what is erased, what is left (the
 * marker alone), and what the wiped screen and Settings › Devices read.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoWipeTest {
    @Test fun aWipePushCountsOnlyForThisDevice() {
        val push = TaoWipePush.from(mapOf("kind" to "wipe", "device_id" to "pixel-1", "by" to "account"))
        assertEquals(TaoWipePush("pixel-1", "account"), push)
        assertTrue(push!!.isFor("pixel-1"))
        // A push token can outlive the install that registered it.
        assertFalse(push.isFor("pixel-2"))
        assertFalse(push.isFor(null))
        assertEquals("admin", TaoWipePush.from(mapOf("kind" to "wipe", "device_id" to "d"))?.by)
        assertNull(TaoWipePush.from(mapOf("kind" to "wipe")))
        assertNull(TaoWipePush.from(mapOf("kind" to "message", "device_id" to "d")))
        // A wipe is no message to fetch.
        assertNull(TaoPushMessage.from(mapOf("kind" to "wipe", "device_id" to "d", "sender_account_id" to "x")))
    }

    @Test fun only403DeviceWipedIsAWipe() {
        assertEquals("admin", taoDeviceWiped(TaoServerException(403, "", "device_wiped", "admin")))
        assertEquals("account", taoDeviceWiped(TaoServerException(403, "", "device_wiped", "account")))
        assertEquals("admin", taoDeviceWiped(TaoServerException(403, "", "device_wiped")))
        assertNull(taoDeviceWiped(TaoServerException(403, "", "blocked")))
        assertNull(taoDeviceWiped(TaoServerException(410, "", "device_wiped")))
        assertNull(taoDeviceWiped(IllegalStateException("device_wiped")))
    }

    @Test fun theMarkerSaysWhoErasedIt() {
        assertTrue(TaoWipeMarker.fromJson(JSONObject("""{"by":"admin","at":5}"""))!!.byAdmin)
        assertFalse(TaoWipeMarker.fromJson(JSONObject("""{"by":"account","at":5}"""))!!.byAdmin)
        assertEquals(TaoWipeMarker("account", 5), TaoWipeMarker.fromJson(TaoWipeMarker("account", 5).toJson()))
    }

    /** Everything TaoS keeps goes — keys, databases, files, caches, preferences — and only the marker is left. */
    @Test fun aWipeLeavesOnlyTheMarker() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("tao_identity", Context.MODE_PRIVATE).edit()
            .putString("encrypted_identity", "sealed").putString("server_url", "https://chat.example.org").putString("device_id", "d1").commit()
        context.getSharedPreferences("tao_push", Context.MODE_PRIVATE).edit().putString("token", "t").commit()
        context.getSharedPreferences("tao-ui", Context.MODE_PRIVATE).edit().putInt("text_size", 2).commit()
        val database = context.getDatabasePath("tao-0123.db").apply { parentFile!!.mkdirs(); writeText("sealed rows") }
        val journal = File(database.path + "-wal").apply { writeText("wal") }
        val file = File(context.filesDir, "encrypted-files/blob").apply { parentFile!!.mkdirs(); writeText("ciphertext") }
        val cached = File(context.cacheDir, "shared/photo.jpg").apply { parentFile!!.mkdirs(); writeText("decrypted") }

        val failures = taoEraseDevice(context, TaoWipeMarker("account", 42))

        assertEquals(emptyList<String>(), failures.filter { it !in taoWipeAliases(emptyList()) })
        for (gone in listOf(database, journal, file, cached)) assertFalse(gone.path, gone.exists())
        val identity = context.getSharedPreferences("tao_identity", Context.MODE_PRIVATE)
        // The device id and the server address go too: a wiped device id is refused for good.
        assertNull(identity.getString("encrypted_identity", null))
        assertNull(identity.getString("server_url", null))
        assertNull(identity.getString("device_id", null))
        assertNull(context.getSharedPreferences("tao_push", Context.MODE_PRIVATE).getString("token", null))
        assertEquals(TaoWipeMarker("account", 42), TaoWipeMarker.read(context))
        TaoWipeMarker.clear(context)
        assertNull(TaoWipeMarker.read(context))
    }

    /** Every account's keys go, and the list's; another library's key does not. */
    @Test fun aWipeTakesEveryAccountsKeys() {
        val slot = "abcdefgh12345678"
        assertEquals(setOf("tao_identity_aes_gcm_v1", "tao_local_store", "tao_accounts", "tao_identity.$slot", "tao_local_store.$slot"),
            taoWipeAliases(listOf("tao_accounts", "tao_identity.$slot", "tao_local_store.$slot", "tao_local_store", "androidx_master_key")).toSet())
    }

    @Test fun theLibrariesKeepTheirOwnState() {
        val root = kotlin.io.path.createTempDirectory("tao-wipe").toFile()
        try {
            val databases = File(root, "databases").apply { mkdirs() }
            listOf("tao.db", "tao.db.owner", "tao-abc.db-wal", "androidx.work.workdb").forEach { File(databases, it).writeText("x") }
            val files = File(root, "files").apply { mkdirs(); File(this, "file-vault").mkdirs() }
            val cache = File(root, "cache").apply { mkdirs() }
            assertEquals(setOf("file-vault", "tao.db", "tao.db.owner", "tao-abc.db-wal"), taoWipeFiles(files, cache, databases).map { it.name }.toSet())
            val prefs = File(root, "shared_prefs").apply { mkdirs() }
            listOf("tao_identity.xml", "tao-ui.xml", "tao_wipe.xml", "androidx.work.util.preferences.xml", "com.google.android.gms.appid.xml")
                .forEach { File(prefs, it).writeText("x") }
            assertEquals(setOf("tao_identity", "tao-ui"), taoWipePreferences(prefs).toSet())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun theDeviceListNamesThisOneTheOthersAndTheErased() {
        val list = TaoDeviceList.fromJson(JSONObject("""
            {"devices":[
              {"device_id":"pixel","label":"Pixel","last_seen_at":1793280000000,"this_device":true,"wipe":null},
              {"device_id":"ipad","label":"Anna's iPad","last_seen_at":1793279000,"this_device":false,"wipe":{"state":"ordered","ordered_at":1793280000000,"by":"account"}},
              {"device_id":"mac","label":null,"last_seen_at":null,"this_device":false}
            ],
             "wiped":[{"device_id":"old","label":"Old phone","ordered_at":1793100000000,"acknowledged_at":1793100060000,"by":"admin"}]}
        """.trimIndent()))
        assertEquals("pixel", list.thisDevice?.deviceId)
        assertEquals(listOf("ipad", "mac"), list.others.map { it.deviceId })
        assertTrue(list.others[0].erasing)
        // Seconds or milliseconds, as everywhere in the protocol.
        assertEquals(1_793_279_000_000L, list.others[0].lastSeenAt)
        assertFalse(list.others[1].erasing)
        assertEquals("mac", list.others[1].label)
        assertNull(list.others[1].lastSeenAt)
        assertEquals(TaoErasedDevice("old", "Old phone", 1_793_100_060_000), list.erased.single())
    }
}
