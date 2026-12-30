package team.oranges.tao

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/** Runs with the unit tests of either build, and before every release APK (`checkReleaseBuild` in build.gradle.kts). */
class TaoReleaseBuildTest {
    @After fun close() { TaoAppLock.hermetic = false }

    /** docs/client.md "App lock (iOS and Android)": screenshots, recordings and Recents see nothing of a release, whoever asks. */
    @Test fun onlyADebugBuildCanLeaveOutTheLockAndTheScreenshotBlock() {
        TaoAppLock.hermetic = true
        assertEquals(BuildConfig.DEBUG, TaoAppLock.hermetic)
    }

    @Test fun aReleaseIsNotADebugBuild() {
        if (System.getProperty("tao.releaseBuild") != null) assertFalse(BuildConfig.DEBUG)
    }
}
