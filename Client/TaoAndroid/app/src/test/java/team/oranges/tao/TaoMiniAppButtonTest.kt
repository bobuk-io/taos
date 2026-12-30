package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TaoMiniAppButtonTest {
    @Test
    fun structuredActionProducesTheButtonMarkerConsumedByTheBubble() {
        val marker = miniAppButtonMarkup("mini_app", "Open list", "instance_123")
        assertEquals("\n:::[Open list|Open list=>tao-mini-app:instance_123]", marker)
        assertEquals(TaoMiniAppButton("Open list", "instance_123"), parseTaoMiniAppButton("Todo$marker"))
    }

    @Test
    fun parsesTemporaryMiniAppActionWithoutLeakingMarkupIntoTheMessage() {
        val parsed = parseTaoMiniAppButton(
            "Your todo list:\n:::[Open list|Open list=>tao-mini-app:instance_123]"
        )
        assertEquals(TaoMiniAppButton("Open list", "instance_123"), parsed)
    }

    @Test
    fun rejectsMalformedOrUnsafeInstanceIds() {
        assertNull(parseTaoMiniAppButton("::: [Open|Open=>tao-mini-app:short]"))
        assertNull(parseTaoMiniAppButton(":::[Open|Open=>tao-mini-app:../private]"))
        assertNull(parseTaoMiniAppButton("ordinary message"))
    }
}
