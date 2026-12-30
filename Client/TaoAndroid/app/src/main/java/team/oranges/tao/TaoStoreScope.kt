package team.oranges.tao

import java.io.File
import java.nio.file.FileAlreadyExistsException
import java.nio.file.StandardOpenOption

/** The old database stays in place. Its first known pre-switch identity claims it exactly once. */
internal object TaoStoreScope {
    fun key(serverUrl: String, accountId: String): String {
        require(serverUrl.isNotBlank() && accountId.isNotBlank() && '\n' !in serverUrl && '\n' !in accountId && '\r' !in serverUrl && '\r' !in accountId)
        return TaoBlobCrypto.sha256((serverUrl.trim().trimEnd('/') + "\n" + accountId).toByteArray())
    }
    fun claimLegacy(legacy: File, serverUrl: String, accountId: String) = markLegacy(legacy, key(serverUrl, accountId))
    fun preserveUnclaimedLegacy(legacy: File) = markLegacy(legacy, "unclaimed")
    private fun markLegacy(legacy: File, value: String) {
        if (!legacy.exists()) return
        val owner = File(legacy.path + ".owner")
        try {
            java.nio.channels.FileChannel.open(owner.toPath(), StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE).use { channel ->
                val bytes = java.nio.ByteBuffer.wrap(value.toByteArray())
                while (bytes.hasRemaining()) channel.write(bytes)
                channel.force(true) // Persist the claim before new credentials can be committed.
            }
        }
        catch (_: FileAlreadyExistsException) { /* Never transfer ownership on a later import. */ }
    }
    fun database(legacy: File, serverUrl: String, accountId: String): File {
        val key = key(serverUrl, accountId)
        val owner = File(legacy.path + ".owner")
        val claimed = if (owner.exists()) owner.readText() else null
        check(claimed == null || claimed == "unclaimed" || claimed.matches(Regex("[0-9a-f]{64}"))) { "Legacy database owner marker is incomplete; retained history has not been removed" }
        return if (claimed == key) legacy else File(legacy.parentFile, "tao-$key.db")
    }
}

/**
 * What moves when the broker names a new address (docs/client.md "The server's address", step 3):
 * the account's database with SQLite's files beside it, and its encrypted-file cache, from the old
 * address's names to the new one's — the database last, so a move cut short leaves it where the old
 * address still finds it. (The file-vault ledgers are sealed under their names and move with
 * [taoMoveVaultLedger].)
 */
internal fun taoServerScopeMoves(oldDatabase: File, newDatabase: File, blobRoot: File, oldServer: String, newServer: String,
                                 accountId: String): List<Pair<File, File>> =
    listOf(TaoBlobCache.directoryOf(blobRoot, oldServer, accountId) to TaoBlobCache.directoryOf(blobRoot, newServer, accountId)) +
        listOf("-journal", "-wal", "-shm").map { File(oldDatabase.path + it) to File(newDatabase.path + it) } +
        listOf(oldDatabase to newDatabase)

/** Renames each `from` that exists to its `to`, replacing what is there. */
internal fun taoMoveFiles(moves: List<Pair<File, File>>) {
    for ((from, to) in moves) {
        if (!from.exists() || from.absoluteFile == to.absoluteFile) continue
        if (to.exists()) check(to.deleteRecursively()) { "Could not replace ${to.name}" }
        to.parentFile?.mkdirs()
        check(from.renameTo(to)) { "Could not move ${from.name}" }
    }
}
