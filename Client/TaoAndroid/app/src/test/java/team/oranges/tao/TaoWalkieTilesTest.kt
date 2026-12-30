package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Walkie-Talkie's tiles (docs/client-ui.md §4.19 "Tiles"): the Apple call screen's tiles
 * (`TaoCallTilesTests`) ported, which messages the walkie shows (`TaoWalkieTilesTests`), and the
 * list it keeps — the newest on top, a copy in place, the last eight.
 */
class TaoWalkieTilesTest {
    private val wika = "wika-account"
    private val note = TaoAttachment("audio", "voice.m4a", "audio/mp4", data = "AAAA")
    private val photo = TaoAttachment("image", "route.png", "image/png", data = "AAAA")
    private val pdf = TaoAttachment("file", "route.pdf", "application/pdf", data = "AAAA")

    private fun arrival(text: String = "", attachments: List<TaoAttachment> = emptyList(), id: String = "m") =
        TaoMessage(id, wika, text, 1, 1, false, "received", attachments = attachments)

    private fun tiles(message: TaoMessage) = taoTiles(message).first

    @Test fun attachmentsComeFirstThenImagesLinksAndTheCard() {
        val derived = tiles(arrival(
            "Here it is ![the map](https://maps.test/r.png)\nSee [the route](https://maps.apple.com/?q=1) or https://example.com/a.",
            listOf(pdf, photo)))
        assertEquals(listOf("route.png", "route.pdf", "the map", "the route", "example.com", "Here it is"), derived.map { it.label })
        assertEquals(TaoTile.Kind.Image(1), derived[0].kind)
        assertEquals(TaoTile.Kind.File(0), derived[1].kind)
        assertEquals(TaoTile.Kind.RemoteImage("https://maps.test/r.png", "the map"), derived[2].kind)
        assertEquals(TaoTile.Kind.Link("https://maps.apple.com/?q=1"), derived[3].kind)
        assertEquals("maps.apple.com", derived[3].detail)
        assertEquals("trailing punctuation is not the link's", TaoTile.Kind.Link("https://example.com/a"), derived[4].kind)
        assertEquals(TaoTile.Kind.Card(listOf("See the route or https://example.com/a."), false, emptyList()), derived[5].kind)
        assertEquals(derived.size, derived.map { it.id }.toSet().size)
    }

    @Test fun theVoiceNoteIsTheFirstFile() {
        assertEquals(listOf("voice.m4a", "route.pdf"), tiles(arrival(attachments = listOf(pdf, note))).map { it.label })
    }

    @Test fun aMessageThatIsOnlyALinkIsALinkTile() {
        val derived = tiles(arrival("[Deutsche Bahn](https://www.bahn.de/)"))
        assertEquals(listOf("Deutsche Bahn"), derived.map { it.label })
        assertEquals(listOf("example.com"), tiles(arrival("https://example.com/a")).map { it.label })
        // An inline image from a plain http address is a link, never a picture.
        val plain = tiles(arrival("![chart](http://charts.test/c.png)"))
        assertEquals(listOf<TaoTile.Kind>(TaoTile.Kind.Link("http://charts.test/c.png")), plain.map { it.kind })
        assertEquals("chart", plain.first().label)
    }

    @Test fun aCardHasATitleThreeLinesAndItsButtons() {
        val derived = tiles(arrival("## **Tomorrow**\nSunny\n\nWarm\nDry\nWindy\n:::[Hourly] [Weekend]"))
        assertEquals(listOf("Tomorrow"), derived.map { it.label })
        assertEquals(TaoTile.Kind.Card(listOf("Sunny", "Warm", "Dry"), true, listOf("Hourly", "Weekend")), derived.first().kind)
        // Buttons alone still make a card; a Mini App's button is not a tile's.
        assertEquals(TaoTile.Kind.Card(emptyList(), false, listOf("Yes", "No")), tiles(arrival(":::[Yes] [No]")).first().kind)
        assertEquals(emptyList<TaoTile>(), tiles(arrival(":::[Open|Open=>tao-mini-app:abcdefgh12]")))
        assertEquals(emptyList<TaoTile>(), tiles(arrival()))
    }

    @Test fun aMessageShowsAtMostSixTiles() {
        val (shown, hidden) = taoTiles(arrival("And a note", (1..4).map { photo.copy(filename = "$it.jpg") } +
            listOf("a", "b", "c").map { pdf.copy(filename = "$it.pdf") }))
        assertEquals(TaoTiles.PER_MESSAGE, shown.size)
        assertEquals(2, hidden)
        assertEquals(listOf("1.jpg", "2.jpg", "3.jpg", "4.jpg", "a.pdf", "b.pdf"), shown.map { it.label })
    }

    @Test fun theWalkieShowsOnlyWhatItCannotSayOrPlay() {
        // What the walkie already says or plays stays off its screen.
        assertFalse(taoWalkieShows(arrival("Sunny, around fourteen degrees."), wika))
        assertFalse(taoWalkieShows(arrival("**Tomorrow**\nSunny"), wika))
        assertFalse(taoWalkieShows(arrival(attachments = listOf(note)), wika))
        assertFalse(taoWalkieShows(arrival("The transcript", listOf(note)), wika))
        assertFalse(taoWalkieShows(arrival(":::[Open|Open=>tao-mini-app:abcdefgh12]"), wika))

        assertTrue(taoWalkieShows(arrival(attachments = listOf(photo)), wika))
        assertTrue(taoWalkieShows(arrival(attachments = listOf(note, pdf)), wika))
        assertTrue(taoWalkieShows(arrival("[Deutsche Bahn](https://www.bahn.de/)"), wika))
        assertTrue(taoWalkieShows(arrival("Here: https://example.com/a."), wika))
        assertTrue(taoWalkieShows(arrival("![the map](https://maps.test/r.png)"), wika))
        assertTrue(taoWalkieShows(arrival("Pick one\n:::[Hourly] [Weekend]"), wika))

        // Only the walkie's chat, never our own, a stream being written, a quiet one or a location.
        val link = arrival("https://example.com/a")
        assertFalse(taoWalkieShows(link, null))
        assertFalse(taoWalkieShows(link.copy(contactId = "anna"), wika))
        assertFalse(taoWalkieShows(link.copy(outgoing = true), wika))
        assertFalse(taoWalkieShows(link.copy(streaming = true), wika))
        assertFalse(taoWalkieShows(link.copy(quiet = true), wika))
        assertFalse(taoWalkieShows(link.copy(location = TaoLocation(52.5, 13.4)), wika))
        assertNull(taoWalkieArtifact(link, null))
        assertEquals(listOf("example.com"), taoWalkieArtifact(link, wika)?.tiles?.map { it.label })
    }

    @Test fun theNewestIsOnTopACopyStaysWhereItIsAndTheLastEightAreKept() {
        fun artifact(id: String, text: String = "https://example.com/$id") = taoWalkieArtifact(arrival(text, id = id), wika)!!
        var list = taoWalkieAdding(emptyList(), artifact("a"))
        list = taoWalkieAdding(list, artifact("b"))
        assertEquals(listOf("b", "a"), list.map { it.id })

        list = taoWalkieAdding(list, artifact("a", "[Finished](https://example.com/a)"))
        assertEquals("a message already there is updated where it is", listOf("b", "a"), list.map { it.id })
        assertEquals("Finished", list.last().tiles.first().label)

        for (index in 0 until 10) list = taoWalkieAdding(list, artifact("n$index"))
        assertEquals(TaoTiles.WALKIE_MESSAGES, list.size)
        assertEquals((2 until 10).reversed().map { "n$it" }, list.map { it.id })
    }
}
