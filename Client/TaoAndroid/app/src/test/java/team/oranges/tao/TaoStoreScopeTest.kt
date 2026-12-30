package team.oranges.tao

import java.io.File
import java.nio.file.Files
import org.junit.Assert.*
import org.junit.Test

class TaoStoreScopeTest {
    @Test fun legacyClaimIsImmutableAndUnknownHistoryCannotBeClaimedAfterImportRestart() {
        val root = Files.createTempDirectory("tao-store-scope").toFile()
        try {
            val legacy = File(root, "tao.db").apply { writeText("retained A history") }
            TaoStoreScope.claimLegacy(legacy, "https://one/", "A")
            TaoStoreScope.claimLegacy(legacy, "https://one", "B")
            assertEquals(legacy, TaoStoreScope.database(legacy, "https://one", "A"))
            assertNotEquals(legacy, TaoStoreScope.database(legacy, "https://one", "B"))
            assertNotEquals(legacy, TaoStoreScope.database(legacy, "https://two", "A"))
            assertEquals("retained A history", legacy.readText())
            val unknown = File(root, "unknown.db").apply { writeText("unknown retained history") }
            TaoStoreScope.preserveUnclaimedLegacy(unknown)
            TaoStoreScope.claimLegacy(unknown, "https://one", "B")
            assertNotEquals(unknown, TaoStoreScope.database(unknown, "https://one", "B"))
            assertEquals("unknown retained history", unknown.readText())
            File(unknown.path + ".owner").writeText("partial")
            assertThrows(IllegalStateException::class.java) { TaoStoreScope.database(unknown, "https://one", "B") }
        } finally { root.deleteRecursively() }
    }
}
