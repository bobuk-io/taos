package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Test

/** docs/client.md "Secrets on the clipboard": a copied secret goes after a minute, if it is still there. */
class TaoSecretClipboardTest {
    private val ours = "aa"

    @Test fun nothingHappensWithinTheMinute() {
        assertEquals(TaoSecretClipAction.WAIT, taoSecretClipAction(ours, expiresAt = 60_000, now = 59_999, currentDigest = ours, focused = true))
    }

    @Test fun afterTheMinuteTheSecretGoesIfItIsStillThere() {
        assertEquals(TaoSecretClipAction.CLEAR, taoSecretClipAction(ours, 60_000, 60_000, ours, focused = false))
        assertEquals(TaoSecretClipAction.CLEAR, taoSecretClipAction(ours, 60_000, 90_000, ours, focused = true))
    }

    @Test fun somethingElseCopiedSinceIsLeftAlone() {
        assertEquals(TaoSecretClipAction.FORGET, taoSecretClipAction(ours, 60_000, 61_000, "bb", focused = false))
        assertEquals(TaoSecretClipAction.FORGET, taoSecretClipAction(ours, 60_000, 61_000, null, focused = true))
    }

    @Test fun aClipboardThatCannotBeReadWaitsForTheFocus() {
        assertEquals(TaoSecretClipAction.WAIT, taoSecretClipAction(ours, 60_000, 61_000, null, focused = false))
    }
}
