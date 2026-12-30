import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoBuildNumberTest {
    @Test fun theCodeCountsMinutes() {
        assertEquals(1, taoVersionCode("19700101000100"))
        assertEquals(29_887_563, taoVersionCode("20261029060301"))
    }

    @Test fun aLaterBuildHasAHigherCode() {
        assertTrue(taoVersionCode("20261029060400") > taoVersionCode("20261029060301"))
        assertTrue(taoVersionCode("20270101000000") > taoVersionCode("20261231235959"))
    }

    @Test fun anythingButAStampFailsTheBuild() {
        for (build in listOf("", "2026-10-29", "202610290603", "20261329060301", "x0261029060301")) {
            assertThrows(RuntimeException::class.java) { taoVersionCode(build) }
        }
    }
}
