package team.oranges.tao

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Apps tab: a destination of its own whenever the server runs Mini Apps, apps or none. */
class TaoMiniAppTabTest {
    private val state = TaoAppState(serverUrl = "https://tao.example")

    @Test fun theTabIsThereWheneverTheServerRunsMiniApps() {
        assertFalse(taoShowsAppsTab(state))
        // `mini-apps` alone — an older broker without the launchpad listing — still has the tab, empty.
        assertTrue(taoShowsAppsTab(state.copy(supportsMiniApps = true)))
        assertTrue(taoShowsAppsTab(state.copy(supportsMiniAppLaunchpad = true)))
        // No apps is no reason to hide it: the launchpad says there are none.
        assertTrue(taoShowsAppsTab(state.copy(supportsMiniApps = true, supportsMiniAppLaunchpad = true, miniApps = emptyList())))
    }
}
