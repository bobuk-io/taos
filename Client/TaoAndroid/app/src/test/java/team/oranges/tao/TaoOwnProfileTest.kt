package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Our own profile on several devices (docs/client.md "Profile Publishing"). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoOwnProfileTest {
    private fun picture(data: String) = TaoAttachment("image", "avatar.jpg", "image/jpeg", data = data)
    private val video = TaoAvatarVideo(TaoAvatarVideo.MIME_TYPE, "a".repeat(64), 1_000)
    private val own = TaoOwnProfile("Ann", picture("old"), null)
    /** The broker's `x` is kept here as `small-x`. */
    private fun adopt(own: TaoOwnProfile, remote: TaoRemoteProfile) = taoAdoptProfile(own, remote) { it.copy(data = "small-" + it.data) }

    @Test fun whatAnotherDeviceChangedIsTaken() {
        assertEquals(TaoOwnProfile("Anna", picture("small-new"), video), adopt(own, TaoRemoteProfile("Anna", picture("new"), video)))
        assertEquals(TaoOwnProfile("Ann", null, null), adopt(own.copy(video = video), TaoRemoteProfile("Ann", null, null)))
        assertEquals(own.copy(video = video), adopt(own, TaoRemoteProfile("Ann", picture("old"), video)))
    }

    @Test fun whatWaitsToBePublishedIsNotReplaced() {
        val remote = TaoRemoteProfile("Anna", picture("new"), video)
        assertEquals(own.copy(name = "Anna", avatarUnpublished = true), adopt(own.copy(avatarUnpublished = true), remote))
        assertEquals("Ann", adopt(own.copy(nameUnpublished = true), remote).name)
        val removed = TaoOwnProfile("Ann", null, null, avatarUnpublished = true)
        assertEquals(removed, adopt(removed, TaoRemoteProfile("Ann", picture("old"), null)))
    }

    @Test fun thePictureKeptHereAlreadyIsNoChange() {
        val shrunk = own.copy(avatar = picture("small-new"))
        assertEquals(shrunk, adopt(shrunk, TaoRemoteProfile("Ann", picture("new"), null)))
        // One that cannot be read, or an account without any profile yet, changes nothing.
        assertEquals(own, taoAdoptProfile(own, TaoRemoteProfile("Ann", picture("broken"), null)) { null })
        assertEquals(own, adopt(own, TaoRemoteProfile(null, null, null)))
    }

    @Test fun theMarksAreKeptWithTheProfileAndGoWithTheAccount() {
        val store = TaoIdentityStore(TaoAccountScope.primary(ApplicationProvider.getApplicationContext<Context>()))
        val marked = TaoOwnProfile("Ann", picture("x"), video, nameUnpublished = true, avatarUnpublished = true)
        store.saveOwnProfile("me", marked)
        assertEquals(marked, store.ownProfile("me"))
        store.saveOwnProfile("me", TaoOwnProfile("Ann", null, null))
        assertEquals(TaoOwnProfile("Ann", null, null), store.ownProfile("me"))
        assertTrue(TaoIdentityStore.accountKeys("me").containsAll(listOf("profile_avatar_unpublished:me", "profile_name_unpublished:me")))
    }
}
