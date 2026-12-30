package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The bars above a chat (docs/client-ui.md §4.7.3–4.7.5): pins, their cycling and indicator, and when the banner shows. */
class TaoChatTopStackTest {
    private fun pin(id: String, at: Long, client: String? = id, transport: String? = null) = TaoPin(id, TaoMessageRef(client, transport), at)

    @Test fun theBarShowsTheNewestPinFirstAndCyclesToOlderOnes() {
        val pins = taoPinnedOrder(listOf(pin("old", 1), pin("new", 3), pin("middle", 2)))
        assertEquals(listOf("new", "middle", "old"), pins.map { it.pinId })
        assertEquals(1, taoNextPinIndex(0, 3))
        assertEquals(2, taoNextPinIndex(1, 3))
        assertEquals(0, taoNextPinIndex(2, 3))
        // A pin that went away while it showed: the index is back in range.
        assertEquals(0, taoNextPinIndex(5, 1))
        assertEquals(0, taoNextPinIndex(0, 0))
    }

    @Test fun theIndicatorHasAtMostFourSegments() {
        assertEquals(0, TaoPinnedBarIndicator.segments(0))
        assertEquals(3, TaoPinnedBarIndicator.segments(3))
        assertEquals(4, TaoPinnedBarIndicator.segments(9))
        assertEquals(2, TaoPinnedBarIndicator.highlighted(2, 3))
        // With more pins than segments the highlighted one is the pin's proportional place.
        assertEquals(listOf(0, 0, 0, 1, 1, 2, 2, 3, 3), (0 until 9).map { TaoPinnedBarIndicator.highlighted(it, 9) })
    }

    @Test fun theMenuFindsTheMessagesPinByEitherId() {
        val message = TaoMessage("client", "peer", "Hi", 1, 1, false, "received", transportMessageId = "transport")
        val pins = listOf(pin("a", 1, client = null, transport = "transport"), pin("b", 2, client = "elsewhere"))
        assertEquals("a", taoPinFor(message, pins)?.pinId)
        assertNull(taoPinFor(message.copy(messageId = "other", transportMessageId = "other-transport"), pins))
    }

    @Test fun aPinReadsEitherClockAndEitherId() {
        val seconds = taoPin(JSONObject("""{"pin_id":"p","message_ref":{"client_message_id":"c","transport_message_id":null},"pinned_at":1790000000}"""))
        assertEquals(TaoPin("p", TaoMessageRef("c", null), 1_790_000_000_000L), seconds)
        val millis = taoPin(JSONObject("""{"pin_id":"q","message_ref":{"transport_message_id":"t"},"pinned_at":1790000000123}"""))
        assertEquals(TaoPin("q", TaoMessageRef(null, "t"), 1_790_000_000_123L), millis)
    }

    @Test fun theBannerIsOneLineAloneOrUnderPinsOnlyWhenExpanded() {
        // Alone: its summary line, or the card once the person expanded it.
        assertEquals(TaoTopStack(false, false, TaoBannerForm.COLLAPSED), taoTopStack(false, false, true, expanded = false, keyboardUp = false))
        assertEquals(TaoTopStack(false, false, TaoBannerForm.EXPANDED), taoTopStack(false, false, true, expanded = true, keyboardUp = false))
        // The keyboard folds an expanded card back to its line.
        assertEquals(TaoTopStack(false, false, TaoBannerForm.COLLAPSED), taoTopStack(false, false, true, expanded = true, keyboardUp = true))
        // Under pins the bar carries the toggle, and the card shows only expanded with the keyboard down.
        assertEquals(TaoTopStack(true, true, TaoBannerForm.HIDDEN), taoTopStack(true, false, true, expanded = false, keyboardUp = false))
        assertEquals(TaoTopStack(true, true, TaoBannerForm.EXPANDED), taoTopStack(true, false, true, expanded = true, keyboardUp = false))
        assertEquals(TaoTopStack(true, true, TaoBannerForm.HIDDEN), taoTopStack(true, false, true, expanded = true, keyboardUp = true))
        // A pin on its way shows the bar before the first pin exists; no banner, no toggle.
        assertEquals(TaoTopStack(true, false, TaoBannerForm.HIDDEN), taoTopStack(false, true, false, expanded = true, keyboardUp = false))
        assertEquals(TaoTopStack(false, false, TaoBannerForm.HIDDEN), taoTopStack(false, false, false, expanded = false, keyboardUp = false))
    }
}
