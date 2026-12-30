import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class TaoGoogleServicesTest {
    private val json = checkNotNull(javaClass.getResource("/google-services.json")).readText()

    @Test fun theAppOfThePackageIsPicked() {
        assertEquals(
            TaoGoogleServices(
                projectId = "tao-example",
                appId = "1:123456789012:android:1111111111111111111111",
                apiKey = "AIzaExample-not-a-real-key",
                senderId = "123456789012"
            ),
            taoGoogleServices(json, "team.oranges.tao")
        )
    }

    @Test fun aFileWithoutThePackageFailsTheBuild() {
        assertThrows(IllegalStateException::class.java) { taoGoogleServices(json, "team.oranges.missing") }
    }

    @Test fun aMissingFieldFailsTheBuild() {
        val keyless = json.replace("\"AIzaExample-not-a-real-key\"", "\"\"")
        assertThrows(IllegalStateException::class.java) { taoGoogleServices(keyless, "team.oranges.tao") }
        assertThrows(IllegalStateException::class.java) { taoGoogleServices("{}", "team.oranges.tao") }
    }
}
