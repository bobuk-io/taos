package team.oranges.tao

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Properties

internal data class TaoCacheSettings(val maxAgeDays: Long = 30, val maxBytes: Long = 1024L * 1024 * 1024) {
    init { require(maxAgeDays in 0..36500 && maxBytes >= 0) }
}

/** Only remotely retrievable ciphertext enters this cache; never legacy or unsent inline bytes. */
internal class TaoBlobCache(root: File, serverUrl: String, accountId: String, private val now: () -> Long = System::currentTimeMillis) {
    private val directory = directoryOf(root, serverUrl, accountId).apply { mkdirs() }
    private val metadataFile = File(directory, "cache.properties")
    private val metadata = Properties().apply { if (metadataFile.exists()) metadataFile.inputStream().use(::load) }
    @Synchronized fun settings() = TaoCacheSettings(metadata.getProperty("age", "30").toLong(), metadata.getProperty("budget", "1073741824").toLong())
    @Synchronized fun setSettings(settings: TaoCacheSettings) {
        metadata.setProperty("age", settings.maxAgeDays.toString())
        metadata.setProperty("budget", settings.maxBytes.toString())
        saveMetadata()
        cleanup()
    }
    /**
     * A file in parts (docs/protocol.md "Big files in parts") is kept part by part, each under its own
     * id: what asks about the whole file asks about every part.
     */
    private fun id(blob: TaoBlobDescriptor): String { blob.validate(); return blob.fileId + "-" + blob.sha256 }
    @Synchronized fun isPinned(blob: TaoBlobDescriptor): Boolean = if (blob.parts != null) blob.partDescriptors().all(::isPinned)
        else metadata.getProperty(id(blob) + ".pin") == "true" && File(directory, id(blob) + ".enc").exists()
    @Synchronized fun read(blob: TaoBlobDescriptor): ByteArray? {
        require(blob.parts == null) { "A file in parts is read part by part" }
        return load(blob)?.let { (bytes, plaintext) -> plaintext.fill(0); bytes }
    }
    /**
     * The plaintext of a cached file: the one decryption that checks the bytes on disk is the one
     * the caller gets, not a second of the same file (docs/client.md "File transfer"). A file in
     * parts opens when every part is here.
     */
    @Synchronized fun open(blob: TaoBlobDescriptor): ByteArray? {
        if (blob.parts == null) return load(blob)?.second
        // Every part is on disk at its full size, so `sizeBytes` is bytes that are here, not a sender's claim.
        if (!contains(blob) || runCatching { blob.validate() }.isFailure) return null
        val plaintext = ByteArray(Math.toIntExact(blob.sizeBytes))
        var offset = 0
        for (part in blob.partDescriptors()) {
            val bytes = load(part)?.second ?: run { plaintext.fill(0); return null }
            bytes.copyInto(plaintext, offset); offset += bytes.size; bytes.fill(0)
        }
        return plaintext
    }
    /** A cached file's ciphertext and its plaintext; null, and the file gone, when it no longer opens with `blob`. */
    private fun load(blob: TaoBlobDescriptor): Pair<ByteArray, ByteArray>? {
        val id = id(blob)
        val file = File(directory, "$id.enc")
        if (!file.exists()) return null
        if (file.length() != blob.sizeBytes + 28) { file.delete(); metadata.remove("$id.pin"); saveMetadata(); return null }
        val bytes = file.readBytes()
        val plaintext = try { TaoBlobCrypto.decrypt(blob, bytes) } catch (_: Exception) { file.delete(); metadata.remove("$id.pin"); saveMetadata(); return null }
        metadata.setProperty("$id.access", now().toString())
        saveMetadata()
        return bytes to plaintext
    }
    /**
     * `verified`: the caller has just decrypted `bytes` with `blob` — a download it opened — or sealed
     * them into it — an upload the broker's receipt matched — so they are not decrypted once more.
     */
    @Synchronized fun put(blob: TaoBlobDescriptor, bytes: ByteArray, pin: Boolean = false, verified: Boolean = false) {
        require(blob.parts == null) { "A file in parts is cached part by part" }
        if (verified) require(bytes.size.toLong() == blob.sizeBytes + 28) { "Encrypted file size mismatch" }
        else TaoBlobCrypto.decrypt(blob, bytes).fill(0)
        val id = id(blob)
        atomicWrite(File(directory, "$id.enc"), bytes)
        metadata.setProperty("$id.access", now().toString())
        if (pin) metadata.setProperty("$id.pin", "true")
        saveMetadata()
        cleanup()
    }
    /** Whether the file is here at its full ciphertext size, without reading or decrypting it. */
    @Synchronized fun contains(blob: TaoBlobDescriptor): Boolean = if (blob.parts != null) blob.partDescriptors().all(::contains)
        else File(directory, id(blob) + ".enc").let { it.isFile && it.length() == blob.sizeBytes + 28 }
    /** The file of a message deleted for both sides (docs/protocol.md "Deleting Messages"): gone, kept offline or not. */
    @Synchronized fun remove(blob: TaoBlobDescriptor) {
        if (blob.parts != null) return blob.partDescriptors().forEach(::remove)
        val id = id(blob)
        File(directory, "$id.enc").delete()
        val accessed = metadata.remove("$id.access")
        val pinned = metadata.remove("$id.pin")
        if (accessed != null || pinned != null) saveMetadata()
    }
    @Synchronized fun pinCached(blob: TaoBlobDescriptor, pinned: Boolean) {
        if (blob.parts != null) {
            check(!pinned || contains(blob)) { "Fetch the file before pinning" }
            return blob.partDescriptors().forEach { pinCached(it, pinned) }
        }
        check(!pinned || read(blob) != null) { "Fetch the file before pinning" }
        metadata.setProperty(id(blob) + ".pin", pinned.toString())
        saveMetadata()
        cleanup()
    }
    @Synchronized fun cleanup() {
        val settings = settings()
        val files = directory.listFiles { f -> f.name.endsWith(".enc") }.orEmpty()
            .filter { metadata.getProperty(it.nameWithoutExtension + ".pin") != "true" }
            .sortedBy { metadata.getProperty(it.nameWithoutExtension + ".access", "0").toLong() }
        var size = files.sumOf(File::length)
        for (file in files) {
            val id = file.nameWithoutExtension
            val accessed = metadata.getProperty("$id.access", "0").toLong()
            if (size > settings.maxBytes || now() - accessed >= settings.maxAgeDays * 86400000L) {
                val length = file.length()
                if (file.delete()) { size -= length; metadata.remove("$id.access"); metadata.remove("$id.pin") }
            }
        }
        saveMetadata()
    }
    private fun saveMetadata() {
        val output = java.io.ByteArrayOutputStream()
        metadata.store(output, null)
        atomicWrite(metadataFile, output.toByteArray())
    }
    private fun atomicWrite(target: File, bytes: ByteArray) {
        val temp = File.createTempFile("blob-", ".tmp", directory)
        try {
            temp.writeBytes(bytes)
            Files.move(temp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } finally { temp.delete() }
    }

    companion object {
        /** Where the cache of `accountId` on `serverUrl` lives under `root`. */
        fun directoryOf(root: File, serverUrl: String, accountId: String): File =
            File(root, TaoBlobCrypto.sha256((serverUrl.trim().trimEnd('/') + "\n" + accountId).toByteArray()))
    }
}

/**
 * One download per file at a time. A video bubble starts fetching its file as it comes on screen;
 * the viewer opened on it a moment later joins that transfer, and hears its progress, instead of
 * starting a second one. A transfer stops once nobody has waited for it for `graceMs` (every
 * bubble scrolled away, no viewer open) — the grace keeps it through a bubble handing over to the
 * viewer or a quick scroll back; the next request starts afresh. Waiters share the returned bytes
 * and must not change them.
 */
internal class TaoFileTransfers(private val scope: CoroutineScope, private val graceMs: Long = 2000) {
    private class Transfer {
        lateinit var job: Deferred<ByteArray>
        val listeners = HashMap<Any, (Long, Long) -> Unit>()
        var waiters = 0
        var done = 0L
        var total = 0L
    }
    private val transfers = HashMap<String, Transfer>()

    suspend fun join(key: String, onProgress: ((Long, Long) -> Unit)?, fetch: suspend (report: (Long, Long) -> Unit) -> ByteArray): ByteArray {
        val token = Any()
        val transfer = synchronized(transfers) {
            val transfer = transfers[key] ?: start(key, fetch)
            transfer.waiters++
            if (onProgress != null) {
                transfer.listeners[token] = onProgress
                if (transfer.done > 0) onProgress(transfer.done, transfer.total)
            }
            transfer
        }
        try {
            return transfer.job.await()
        } finally {
            val alone = synchronized(transfers) {
                transfer.listeners.remove(token)
                transfer.waiters--
                transfer.waiters == 0 && transfer.job.isActive
            }
            if (alone) scope.launch {
                if (graceMs > 0) delay(graceMs)
                synchronized(transfers) {
                    if (transfer.waiters == 0 && transfer.job.isActive) {
                        if (transfers[key] === transfer) transfers.remove(key)
                        transfer.job.cancel()
                    }
                }
            }
        }
    }

    /** How many transfers are running, for tests. */
    fun running(): Int = synchronized(transfers) { transfers.size }

    private fun start(key: String, fetch: suspend (report: (Long, Long) -> Unit) -> ByteArray): Transfer {
        val transfer = Transfer()
        transfer.job = scope.async(start = CoroutineStart.LAZY) {
            fetch { done, total ->
                val listeners = synchronized(transfers) {
                    transfer.done = done; transfer.total = total
                    transfer.listeners.values.toList()
                }
                listeners.forEach { it(done, total) }
            }
        }
        transfer.job.invokeOnCompletion { synchronized(transfers) { if (transfers[key] === transfer) transfers.remove(key) } }
        transfers[key] = transfer
        transfer.job.start()
        return transfer
    }
}
