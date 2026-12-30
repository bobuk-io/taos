package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Test

/** docs/client.md "Contact Requests": who is accepted without asking and who is shown. */
class TaoContactRequestsTest {
    @Test fun aContactsRequestIsAnsweredAndTheOthersAreShownInOrder() {
        val (known, shown) = taoSplitContactRequests(listOf("carol", "alice", "bob", "dave"), contacts = setOf("alice", "dave", "me"))
        assertEquals(listOf("alice", "dave"), known)
        assertEquals(listOf("carol", "bob"), shown)
    }

    @Test fun eachRequesterOnce() {
        val (known, shown) = taoSplitContactRequests(listOf("bob", "alice", "bob", "alice"), contacts = setOf("alice"))
        assertEquals(listOf("alice"), known)
        assertEquals(listOf("bob"), shown)
    }

    @Test fun nothingPending() {
        assertEquals(emptyList<String>() to emptyList<String>(), taoSplitContactRequests(emptyList(), contacts = setOf("alice")))
    }
}
