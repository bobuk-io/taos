package team.oranges.tao

import java.io.File

/** Why the account here went away (docs/client.md "Deleting the account"): onboarding's first page says which. */
internal enum class TaoAccountGone { DELETED_HERE, DELETED_ELSEWHERE }

/**
 * The broker's 410 says the account that signed the request is deleted — from this device, another of
 * the account's, or by the server admin (docs/protocol.md "Deleting an account"). Another account that
 * is gone answers 404, so nothing else means this.
 */
internal fun taoAccountDeleted(error: Throwable?): Boolean = error is TaoServerException && error.status == 410

/**
 * What an account leaves on this device: its chat store with SQLite's journal, WAL and shared memory
 * beside it, its encrypted-file cache, and this device's file-vault ledgers for it (sealed, and any
 * plain one an older version left). Another account's
 * files, on this server or another, and the device's own settings are not among them.
 */
internal fun taoAccountFiles(
    database: File,
    blobRoot: File,
    vaultRoot: File,
    serverUrl: String,
    accountId: String,
    deviceId: String,
    vaultIds: Collection<String>
): List<File> =
    listOf(database) + listOf("-journal", "-wal", "-shm").map { File(database.path + it) } +
        TaoBlobCache.directoryOf(blobRoot, serverUrl, accountId) +
        (listOf(taoVaultDeviceFile(vaultRoot, serverUrl, accountId, deviceId)) +
            vaultIds.map { taoVaultJournalFile(vaultRoot, serverUrl, accountId, deviceId, it) }).flatMap { listOf(it, taoVaultLegacyFile(it)) }
