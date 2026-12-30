package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The button syntax of docs/protocol.md, parsed as the Apple clients' `TaoParsedMessage` does. */
class TaoParsedMessageTest {
    @Test fun buttonsLeaveTheText() {
        val parsed = TaoParsedMessage.parse("Ready?\n:::[Yes|Yes=>yes] [No|No=>no]")
        assertEquals("Ready?", parsed.text)
        assertEquals(listOf(TaoMessageButton("Yes", "Yes", "yes"), TaoMessageButton("No", "No", "no")), parsed.buttons)
    }

    @Test fun shortFormsFillTheMissingParts() {
        assertEquals(TaoMessageButton("Go", "Go", "Go"), TaoParsedMessage.parse(":::[Go]").buttons.single())
        assertEquals(TaoMessageButton("Go", "Go", "go now"), TaoParsedMessage.parse(":::[Go=>go now]").buttons.single())
        assertEquals(TaoMessageButton("Go", "Let's go", "Let's go"), TaoParsedMessage.parse(":::[Go|Let's go]").buttons.single())
    }

    @Test fun aMarkerWithoutButtonsStaysText() {
        val parsed = TaoParsedMessage.parse("ratio 3:::4 and :::[ ]")
        assertEquals("ratio 3:::4 and :::[ ]", parsed.text)
        assertEquals(emptyList<TaoMessageButton>(), parsed.buttons)
    }

    @Test fun aMiniAppButtonNamesItsInstance() {
        val button = TaoParsedMessage.parse("\n:::[Todo|Todo=>tao-mini-app:abcdefgh12]").buttons.single()
        assertEquals("abcdefgh12", button.miniAppInstanceId)
        assertNull(TaoMessageButton("X", "X", "tao-mini-app:short").miniAppInstanceId)
    }
}
