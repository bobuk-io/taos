package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * S-20 (docs/client.md "Contact Requests"): a contact link opened from outside — another app, or a
 * `taos://` link tapped in a message — adds nobody by itself. It asks first, naming whom it would add.
 */
class TaoContactBundleQuestionTest {
    private val own = "O".repeat(43)
    private fun person(id: String, name: String) = RemoteContact(id, name, "enc", "sig", "person")

    @Test fun theQuestionNamesEveryoneButThisAccountOnce() {
        val ann = person("A".repeat(43), "Ann")
        val nameless = person("B".repeat(43), "")
        val question = TaoContactBundleQuestion.of("CODE1234", listOf(person(own, "Me"), ann, nameless, ann), own)!!
        assertEquals("CODE1234", question.code)
        assertEquals(listOf(ann, nameless), question.people)
        assertEquals("Ann (AAAAAA...AAAAAA), BBBBBB...BBBBBB", question.names())
    }

    @Test fun aLinkThatAddsNobodyAsksNothing() {
        assertNull(TaoContactBundleQuestion.of("CODE1234", listOf(person(own, "Me")), own))
        assertNull(TaoContactBundleQuestion.of("CODE1234", emptyList(), own))
    }
}
