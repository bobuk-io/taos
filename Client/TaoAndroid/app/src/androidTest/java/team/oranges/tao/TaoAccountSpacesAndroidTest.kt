package team.oranges.tao

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.security.KeyStore

/** docs/client.md "Several accounts": the account of the builds before spaces becomes the first of them, and two sessions live side by side. */
class TaoAccountSpacesAndroidTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val primary = TaoAccountScope.primary(context)
    private val second = TaoAccountScope.of(context, "abcdefgh12345678")
    private fun identity(seed: Int): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
        .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
        .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString()).withRequestKey()
    private val registry = File(context.filesDir, TaoAccountRegistry.FILE_NAME)

    private fun clean() {
        TaoAccountRegistry.of(context).erase()
        for (scope in listOf(primary, second)) {
            TaoNotifier(scope).clearAll()
            TaoIdentityStore(scope).removeIdentity()
            scope.preferences(TaoClock.PREFERENCES).edit().clear().commit(); scope.memory.clock.forget()
            scope.preferences(TaoPush.PREFERENCES).edit().clear().commit()
        }
        File(context.filesDir, TaoAccountScope.SPACES).deleteRecursively()
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }

    @Before fun setUp() { clean(); taoQuietApplication(context) }
    @After fun tearDown() = clean()

    /** All but `tao_push` — Firebase hands the phone's token over when it pleases — and the lock, which is the device's. */
    private fun shared() = File(context.applicationInfo.dataDir, "shared_prefs").listFiles()!!.filter { it.name.startsWith("tao") && !it.name.startsWith("tao_push") && !it.name.startsWith("tao_app_lock") }
    private fun private() = context.filesDir.walkBottomUp().filter { it.isFile && it.name != "profileInstalled" && it.parentFile?.name != "profileinstaller" }.toList()
    private fun databases() = context.getDatabasePath("tao.db").parentFile!!.listFiles()!!.filter { it.name.startsWith("tao") && !it.name.endsWith("-journal") }
    private fun rows(database: File): Map<String, List<String>> = SQLiteDatabase.openDatabase(database.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
        listOf("contacts", "messages", "outbox", "composers").associateWith { table ->
            db.rawQuery("SELECT * FROM $table", null).use { cursor ->
                buildList { while (cursor.moveToNext()) add((0 until cursor.columnCount).joinToString("|") { if (cursor.getType(it) == 4) cursor.getBlob(it).contentHashCode().toString() else cursor.getString(it).orEmpty() }) }
            }
        }
    }

    /** What the account of today keeps, in the names of the builds before spaces; the server is away, so nothing else changes it. */
    private fun account(own: TaoIdentity, anna: TaoIdentity) {
        val person = anna.publicIdentity()
        TaoIdentityStore(primary).run { saveServerUrl(AWAY); saveIdentity(own); deviceId() }
        TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), AWAY, own.publicIdentity().accountId).path).use { store ->
            store.commit(TaoChatChanges(contacts = listOf(TaoContact(person.accountId, "Anna", person.encryptionPublicKey, person.signingPublicKey, "person"))))
        }
        runBlocking {
            TaoRepository(primary).run {
                initialize(); openChat(person.accountId)
                sendComposer(person.accountId, null, "On its way")
                updateComposer(person.accountId, null) { it.copy(text = "A draft") }
                closeChat()
            }
        }
    }

    /** Byte for byte the same files, in the same places, and one new one. */
    @Test fun theFirstStartOnlyAddsTheList() = runBlocking<Unit> {
        val own = identity(1); val anna = identity(7)
        account(own, anna)
        Thread.sleep(500)
        val files = (shared() + private()).associate { it.path to it.readBytes().toList() }
        val database = databases().single { it.name.endsWith(".db") }
        val before = rows(database)
        assertTrue(before.getValue("outbox").isNotEmpty() && before.getValue("composers").isNotEmpty())

        val repository = TaoRepository(primary, TaoAccountRegistry.of(context))
        repository.initialize()
        assertEquals(own.publicIdentity().accountId, repository.state.value.accountId)
        assertEquals("A draft", repository.composer(anna.publicIdentity().accountId).text)
        Thread.sleep(500)

        val after = (shared() + private()).associate { it.path to it.readBytes().toList() }
        assertEquals(setOf(registry.path), after.keys - files.keys)
        assertEquals("changed", emptyList<String>(), files.keys.filter { files[it] != after[it] }.map { it.substringAfterLast('/') + ": " + String(files.getValue(it).toByteArray()).take(200) + " -> " + after[it]?.toByteArray()?.let(::String)?.take(200) })
        assertEquals(listOf(database.name), databases().filter { it.name.endsWith(".db") }.map { it.name })
        assertEquals(before, rows(database))
        val entry = TaoAccountRegistry.of(context).read().spaces.single()
        assertEquals(listOf("primary", AWAY, own.publicIdentity().accountId, TaoIdentityStore(primary).storedDeviceId()),
            listOf(entry.slot, entry.serverUrl, entry.accountId, entry.deviceId))
    }

    /** Keys that do not open are not "no account": nothing is written, nothing erased, and the next try finds it all. */
    @Test fun keysThatDoNotOpenWriteNothing() = runBlocking<Unit> {
        val own = identity(1)
        account(own, identity(7))
        val preferences = primary.preferences(TaoIdentityStore.PREFERENCES)
        val sealed = preferences.getString(TaoIdentityStore.IDENTITY_KEY, null)!!
        preferences.edit().putString(TaoIdentityStore.IDENTITY_KEY, sealed.reversed().replace("=", "A")).commit()
        val repository = TaoRepository(primary, TaoAccountRegistry.of(context))
        repository.initialize()
        assertTrue(repository.state.value.accountUnreadable)
        assertNull(repository.state.value.accountId)
        assertFalse(registry.exists())
        preferences.edit().putString(TaoIdentityStore.IDENTITY_KEY, sealed).commit()
        repository.initialize()
        assertEquals(own.publicIdentity().accountId, repository.state.value.accountId)
        assertTrue(registry.exists())
    }

    /** The Keystore key itself is gone: an error, and no new key takes its name. */
    @Test fun aMissingKeyIsNotReplacedByReading() = runBlocking<Unit> {
        account(identity(1), identity(7))
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        keys.deleteEntry(primary.identityAlias)
        val repository = TaoRepository(primary, TaoAccountRegistry.of(context))
        repository.initialize()
        assertTrue(repository.state.value.accountUnreadable)
        assertFalse(keys.containsAlias(primary.identityAlias))
        assertFalse(registry.exists())
    }

    /** A listed account whose keys are not here at all is a damaged one: never the first run. */
    @Test fun aListedAccountWithoutKeysIsNotAnEmptyDevice() = runBlocking<Unit> {
        account(identity(1), identity(7))
        TaoRepository(primary, TaoAccountRegistry.of(context)).initialize()
        TaoIdentityStore(primary).removeIdentity()
        val repository = TaoRepository(primary, TaoAccountRegistry.of(context))
        repository.initialize()
        assertTrue(repository.state.value.accountUnreadable)
        assertEquals(context.getString(R.string.space_damaged), repository.state.value.status)
    }

    /** Two servers whose clocks are ten minutes apart, at once: each session signs by its own server's. */
    @Test fun twoSessionsOnTwoServersWithTwoClocks() = runBlocking<Unit> {
        val anna = identity(7)
        val first = identity(1); val other = identity(60)
        TaoFakeAccountServer(first, listOf("Anna" to anna)).use { a -> TaoFakeAccountServer(other, listOf("Anna" to anna)).use { b ->
            a.clockAheadSeconds = -300; b.clockAheadSeconds = 300
            // Each refuses what is not signed by its clock, as a broker does (docs/protocol.md "The device's clock").
            for (server in listOf(a, b)) server.instead = { request ->
                val signedAt = request.headers["x-tao-timestamp"]?.toLong()
                if (signedAt == null || kotlin.math.abs(signedAt - server.now / 1000) < 60) null
                else TaoFakeBroker.Answer(400, JSONObject().put("error", "clock_skew").put("server_time", server.now / 1000).toString())
            }
            TaoIdentityStore(primary).run { saveServerUrl(a.url); saveIdentity(first) }
            TaoIdentityStore(second).run { saveServerUrl(b.url); saveIdentity(other) }
            val accounts = TaoAccountRegistry.of(context)
            val sessions = listOf(TaoRepository(primary, accounts), TaoRepository(second, accounts))
            sessions.forEach { it.initialize() }
            a.arrives(anna, "To the first"); b.arrives(anna, "To the second")
            repeat(3) { sessions.forEach { assertTrue(it.syncInBackground()) } }
            fun last(repository: TaoRepository) = repository.state.value.chats.first { it.contact.accountId == anna.publicIdentity().accountId }.lastMessage?.text
            assertEquals(listOf("To the first", "To the second"), sessions.map(::last))
            assertEquals(-300.0, primary.memory.clock.offsetSeconds.toDouble(), 3.0)
            assertEquals(300.0, second.memory.clock.offsetSeconds.toDouble(), 3.0)
            // Neither server was asked anything in the other account's name.
            for ((server, own) in listOf(a to first, b to other))
                assertEquals(setOf(own.publicIdentity().accountId), server.broker.requests.mapNotNull { it.headers["x-tao-account-id"] }.toSet())
            assertEquals(2, accounts.read().spaces.map { it.pushTag }.toSet().size)
        } }
    }

    /** One of two goes: every byte of the other stays, whichever it is (docs/client.md "One account leaves"). */
    @Test fun erasingOneSpaceLeavesTheOther() = runBlocking<Unit> {
        for (gone in listOf(second, primary)) {
            clean()
            val stays = if (gone === second) primary else second
            val accounts = TaoAccountRegistry.of(context)
            for ((space, seed) in listOf(primary to 1, second to 60)) {
                TaoIdentityStore(space).run { saveServerUrl(AWAY); saveIdentity(identity(seed)); deviceId() }
                TaoRepository(space, accounts).initialize()
                File(space.filesDir, "encrypted-files").mkdirs()
                File(space.filesDir, "encrypted-files/blob").writeText("ciphertext")
            }
            Thread.sleep(500)
            fun own(space: TaoAccountScope, file: File) = when {
                file.path == registry.path || file.path.contains("/datastore/") || file.name.startsWith("generatefid") -> false
                else -> file.path.contains(second.slot) == (space === second)
            }
            fun left(space: TaoAccountScope) = (shared() + private() + databases()).filter { own(space, it) && it.isFile }
            val before = left(stays).associate { it.path to it.readBytes().contentHashCode() }
            assertTrue(before.size >= 4)

            assertEquals(emptyList<String>(), taoEraseSpace(gone))

            assertEquals(before, left(stays).associate { it.path to it.readBytes().contentHashCode() })
            assertEquals(emptyList<String>(), left(gone).filter { it.length() > 70 }.map { it.name })
            val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            assertFalse(keys.containsAlias(gone.identityAlias) || keys.containsAlias(gone.storeAlias))
            assertTrue(keys.containsAlias(stays.identityAlias) && keys.containsAlias(stays.storeAlias))
            assertFalse(TaoIdentityStore(gone).hasIdentity())
            assertTrue(TaoIdentityStore(stays).loadIdentity() != null)
        }
    }

    private companion object { const val AWAY = "http://127.0.0.1:9" }
}
