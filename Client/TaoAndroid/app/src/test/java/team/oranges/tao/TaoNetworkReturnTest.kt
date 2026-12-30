package team.oranges.tao

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoNetworkReturnTest {
    @Test fun aNetworkThatComesBackIsTriedAtOnceAndAgainWhenTheInternetIsBehindIt() {
        val state = TaoNetworkReturn<String>()
        assertTrue(state.available("wifi"))
        assertFalse(state.capabilities("wifi", validated = false))
        assertTrue(state.capabilities("wifi", validated = true))
        // The signal strength changes all the time: no news.
        assertFalse(state.capabilities("wifi", validated = true))
        state.lost("wifi")
        assertTrue(state.available("wifi"))
    }

    @Test fun anotherNetworkIsNewsAndALateLossOfTheOldOneIsNot() {
        val state = TaoNetworkReturn<String>()
        state.available("wifi"); state.capabilities("wifi", validated = true)
        assertTrue(state.available("cell"))
        state.lost("wifi")
        assertFalse(state.available("cell"))
        assertTrue(state.capabilities("cell", validated = true))
    }
}
