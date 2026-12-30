package team.oranges.tao

import android.content.Context
import android.util.Log
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.security.MessageDigest
import kotlin.random.Random

/**
 * A 200 MiB file in parts (docs/protocol.md "Big files in parts") through a real broker, on the
 * phone: it goes up read from a file a part at a time, and the repository opens it part by part into
 * the open cache, keeps every part, and pins it. Needs a broker the emulator reaches on the host:
 *
 *     TAO_BIND=127.0.0.1:18790 TAO_DB=… TAO_FILE_DIRECTORY=… Server/target/release/tao-silence-server
 *     ./gradlew connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=team.oranges.tao.TaoFilePartsAndroidTest \
 *         -Pandroid.testInstrumentationRunnerArguments.taoBroker=http://10.0.2.2:18790
 *
 * Skipped without `taoBroker`. The descriptor and the plaintext's SHA-256 go to the log (tag
 * TaoFileParts) for a check on the host that the bot library opens the same parts.
 */
class TaoFilePartsAndroidTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val identities = mutableListOf<TaoIdentity>()
    private val made = mutableListOf<File>()

    private fun clean() {
        TaoIdentityStore(TaoAccountScope.primary(context)).removeIdentity()
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }

    @After fun teardown() {
        made.forEach { it.delete() }
        clean()
        identities.forEach { it.close() }
    }

    @Test fun a200MiBFileGoesInPartsAndOpensOnThePhone() = runBlocking<Unit> {
        val broker = InstrumentationRegistry.getArguments().getString("taoBroker")
        assumeTrue("needs -e taoBroker http://10.0.2.2:<port>", broker != null)
        broker!!
        clean()
        val identity = TaoIdentity.generate().also { identities += it }
        val own = identity.publicIdentity().accountId
        TaoServerClient.registerAccount(broker, JSONObject(identity.registrationJson("Parts on Android")).apply {
            // A broker that takes nobody without one (`taoInvite`, README "Build and test").
            putOpt("invite_code", InstrumentationRegistry.getArguments().getString("taoInvite"))
        }.toString())
        val uploader = TaoServerClient(broker, identity, "parts-uploader")
        uploader.registerDevice("Parts uploader")

        // 200 MiB on disk, as a picked file or a prepared video is.
        val source = File(context.cacheDir, "parts-source.bin").also { made += it }
        val sourceDigest = MessageDigest.getInstance("SHA-256")
        val random = Random(20261110)
        source.outputStream().buffered().use { out ->
            val block = ByteArray(1 shl 20)
            repeat(200) { random.nextBytes(block); sourceDigest.update(block); out.write(block) }
        }
        val expected = sourceDigest.digest()
        val started = System.currentTimeMillis()
        val blob = source.inputStream().use { uploader.uploadFile(own, it, source.length(), TaoFileUploadMode.RAW) }
        Log.i("TaoFileParts", "upload ${System.currentTimeMillis() - started} ms")
        val full = 64L * 1024 * 1024
        assertEquals(listOf(full, full, full, 200L * 1024 * 1024 - 3 * (full - 28) + 28), blob.parts?.map { it.sizeBytes })
        assertEquals(200L * 1024 * 1024, blob.sizeBytes)
        val attachment = TaoAttachment("file", "big.bin", "application/octet-stream", blob = blob)
        // As a message carries it: the descriptor comes back the same.
        assertEquals(blob, TaoAttachment.fromJson(JSONObject(attachment.toJson().toString())).blob)

        // Another device of the account opens it: part by part from the broker into a file, never whole in memory.
        val repository = TaoRepository(TaoAccountScope.primary(context))
        repository.importAccount(identity.transferLink("parts-phone", "Parts phone", broker, ""))
        assertEquals(own, repository.state.value.accountId)
        // The first sync registers this device with the broker.
        repository.refresh()
        val message = TaoMessage("parts-message", own, "", 1, 1, false, "received", attachments = listOf(attachment))
        assertTrue(!repository.isAttachmentCached(attachment))
        val progress = mutableListOf<Long>()
        val opened = repository.attachmentOpenFile(message, attachment) { done, total -> assertEquals(blob.ciphertextBytes, total); progress += done }
        made += opened
        assertEquals(200L * 1024 * 1024, opened.length())
        val openedDigest = MessageDigest.getInstance("SHA-256")
        opened.inputStream().use { input -> val buffer = ByteArray(1 shl 20); while (true) { val n = input.read(buffer); if (n < 0) break; openedDigest.update(buffer, 0, n) } }
        assertArrayEquals(expected, openedDigest.digest())
        assertEquals(blob.ciphertextBytes, progress.last())
        assertTrue(progress.zipWithNext().all { (a, b) -> a <= b })
        // Every part is kept, and pinning keeps them all offline.
        assertTrue(repository.isAttachmentCached(attachment))
        repository.pinAttachment(attachment, true)
        assertTrue(repository.isAttachmentPinned(attachment))
        repository.pinAttachment(attachment, false)
        assertTrue(!repository.isAttachmentPinned(attachment))
        Log.i("TaoFileParts", "descriptor ${blob.toJson()}")
        Log.i("TaoFileParts", "account $own sha256 ${expected.joinToString("") { "%02x".format(it) }}")
    }
}
