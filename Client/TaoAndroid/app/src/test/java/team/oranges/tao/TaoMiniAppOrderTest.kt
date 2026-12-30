package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TaoMiniAppOrderTest {
    private val apps = listOf(
        TaoMiniAppSummary("first-app", "A", "bot", 1, 1, position = 0),
        TaoMiniAppSummary("second-app", "B", "bot", 2, 2, position = 1),
        TaoMiniAppSummary("other-app", "C", "bot", 3, null, position = 2)
    )

    @Test fun movePreservesOtherAppsAndStaysWithinGroup() {
        assertEquals(listOf("second-app", "first-app", "other-app"), reorderedMiniAppIds(apps, "first-app", 1))
        assertEquals(listOf("second-app", "first-app", "other-app"), reorderedMiniAppIds(apps, "second-app", -1))
        assertNull(reorderedMiniAppIds(apps, "first-app", -1))
        assertNull(reorderedMiniAppIds(apps, "second-app", 1))
        assertNull(reorderedMiniAppIds(apps, "other-app", -1))
        assertNull(reorderedMiniAppIds(apps, "deleted-app", 1))
        assertNull(reorderedMiniAppIds(apps, "first-app", 0))
    }
}
