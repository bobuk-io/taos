package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale

/** Locations (docs/protocol.md "Locations") and the map styles they are drawn with ("Maps"). */
class TaoLocationTest {
    private val me = "me-account"
    private val maidan = TaoLocation(50.4501, 30.5241, accuracyM = 12.0, capturedAt = 1793280000000, title = "Maidan Nezalezhnosti",
        address = "Khreshchatyk St, Kyiv")

    private fun decode(location: Any?, text: String = "📍 50.45010, 30.52410") = TaoWire.decode(JSONObject().put("version", "v1")
        .put("kind", TaoWire.MESSAGE).put("client_message_id", "c1").put("text", text).put("location", location).toString()) as TaoPayload.Message

    private fun point(latitude: Any?, longitude: Any?) = JSONObject().put("latitude", latitude).put("longitude", longitude)

    @Test fun aLocationTravelsInAMessageWithItsFallbackLine() {
        val payload = TaoWire.messagePayload(maidan.fallbackText(), "c1", location = maidan)
        val json = payload.getJSONObject("location")
        assertEquals(50.4501, json.getDouble("latitude"), 0.0)
        assertEquals(30.5241, json.getDouble("longitude"), 0.0)
        // Whole metres go as an integer, as the protocol's example has it.
        assertEquals("12", json.get("accuracy_m").toString())
        assertEquals(1793280000000, json.getLong("captured_at"))
        assertEquals("Maidan Nezalezhnosti", json.getString("title"))
        assertEquals("Khreshchatyk St, Kyiv", json.getString("address"))
        val decoded = TaoWire.decode(payload.toString()) as TaoPayload.Message
        assertEquals(maidan, decoded.location)
        assertEquals("📍 50.45010, 30.52410 (±12 m)\nMaidan Nezalezhnosti\nKhreshchatyk St, Kyiv", decoded.text)
        // In We the same, said inside the encryption to belong there.
        val we = TaoWire.weMessagePayload("📍", "c2", location = maidan)
        assertEquals(TaoWe.CHAT_ID, we.getString("chat"))
        assertEquals(maidan, (TaoWire.decode(we.toString()) as TaoPayload.Message).location)
        // A point alone has nothing optional to say.
        val bare = TaoLocation(-33.86882, 151.2093)
        assertEquals(setOf("latitude", "longitude"), TaoWire.messagePayload("", "c3", location = bare).getJSONObject("location").keys().asSequence().toSet())
        assertNull(TaoWire.messagePayload("hi", "c4").opt("location"))
    }

    @Test fun aFixGoesOutRoundedToFiveDecimalsAndWholeMetres() {
        val fix = TaoLocation.fix(50.450123456, 30.524149999, 12.4f, 1793280000000)
        assertEquals(50.45012, fix.latitude, 0.0)
        assertEquals(30.52415, fix.longitude, 0.0)
        assertEquals(12.0, fix.accuracyM!!, 0.0)
        assertEquals(1793280000000, fix.capturedAt)
        assertNull(fix.title)
        // No accuracy, or a time the phone does not know, is left out.
        assertNull(TaoLocation.fix(1.0, 2.0, null, 0).accuracyM)
        assertNull(TaoLocation.fix(1.0, 2.0, Float.NaN, 0).capturedAt)
        assertEquals(-0.00001, TaoLocation.fix(-0.0000099, 0.0, null, null).latitude, 0.0)
    }

    @Test fun aBadCoordinateIsNoLocationAndItsTextShows() {
        assertEquals(TaoLocation(50.4501, 30.5241), decode(point(50.4501, 30.5241)).location)
        assertEquals(TaoLocation(90.0, -180.0), decode(point(90, -180)).location)
        // Missing, not a number, or out of range: the message is its fallback text.
        for (broken in listOf(point(null, 30.0), point(50.0, null), point("50.4", 30.0), point(50.0, "30.5"), point(90.5, 0.0),
            point(-91, 0), point(0, 180.01), point(0, -200), point(true, 1), JSONObject())) {
            val message = decode(broken)
            assertNull(broken.toString(), message.location)
            assertEquals("📍 50.45010, 30.52410", message.text)
        }
        assertNull(decode("not an object").location)
        assertNull(decode(null).location)
        // More than five decimals is read as five.
        assertEquals(TaoLocation(50.45012, 30.52415), decode(point(50.450123456, 30.524149999)).location)
    }

    @Test fun aBadOptionalFieldIsOnlyLeftOut() {
        val location = decode(point(1, 2).put("accuracy_m", -3).put("captured_at", "yesterday").put("title", 7).put("address", "   ")).location
        assertEquals(TaoLocation(1.0, 2.0), location)
        val named = decode(point(1, 2).put("accuracy_m", 7.5).put("captured_at", 1793280000000).put("title", "  Cafe  ")).location!!
        assertEquals(7.5, named.accuracyM!!, 0.0)
        assertEquals(8, named.accuracyMetres)
        assertEquals("Cafe", named.title)
        // Titles and addresses are cut at 200 characters, never inside a character.
        val long = decode(point(1, 2).put("title", "x".repeat(250)).put("address", "y".repeat(199) + "😀")).location!!
        assertEquals("x".repeat(TaoLocation.MAX_NAME), long.title)
        assertEquals("y".repeat(199), long.address)
    }

    @Test fun theFallbackLineIsTheSameInEveryLocaleButForItsUnit() {
        val previous = Locale.getDefault()
        try {
            // A comma-decimal locale still writes the coordinates with a dot, as bots read them.
            Locale.setDefault(Locale.forLanguageTag("ru-RU"))
            assertEquals("📍 50.45010, 30.52410 (±12 м)\nMaidan Nezalezhnosti\nKhreshchatyk St, Kyiv", maidan.fallbackText { "±$it м" })
            assertEquals("📍 -33.86882, 151.20930", TaoLocation(-33.86882, 151.2093).fallbackText())
            assertEquals("📍 0.00000, 0.00000 (±1500 m)", TaoLocation(0.0, 0.0, accuracyM = 1500.0).fallbackText())
            assertEquals("50.45010, 30.52410", maidan.coordinates)
        } finally {
            Locale.setDefault(previous)
        }
    }

    @Test fun aNotificationNeverSaysWhere() {
        val location = maidan.copy(title = null, address = null)
        val notified = TaoNotificationTextTest.words
        assertEquals("📍 Location", taoNotificationText(TaoMessage("n1", "peer", location.fallbackText(), 1, 1, false, "received", location = location), notified))
        assertEquals("📍 Maidan Nezalezhnosti",
            taoNotificationText(TaoMessage("n2", "peer", maidan.fallbackText(), 1, 1, false, "received", location = maidan), notified))
        val words = TaoPreviewWords(photo = "Photo", video = "Video", voice = "Voice", file = { it }, typing = "typing…", message = "Message",
            sayHello = "Hi", botStart = "Bot", location = { "📍 " + (it ?: "Location") })
        val message = TaoMessage("c1", "peer", location.fallbackText(), 1, 1, false, "received", location = location)
        assertEquals("📍 Location", taoPreviewText(message, words))
        assertEquals("📍 Maidan Nezalezhnosti", taoPreviewText(message.copy(location = maidan), words))
    }

    @Test fun aReceivedLocationStaysWithItsMessage() {
        val engine = TaoChatEngine(me).apply { load(listOf(TaoContact("peer", "Peer", "k", "s", "person")), emptyList()) }
        engine.ingest(RemoteEnvelope("t1", "peer", "d", me, 1, "n", "c", "s", 1, null),
            TaoWire.decode(TaoWire.messagePayload(maidan.fallbackText(), "c1", location = maidan).toString()), live = true)
        val message = engine.messages("peer").single()
        assertEquals(maidan, message.location)
        assertTrue(taoCanForward(message))
        assertTrue(taoCanForward(message.copy(text = "")))
    }

    @Test fun aLocationIsCopiedAsCoordinatesAndNeverEdited() {
        val mine = TaoMessage("c1", "peer", maidan.fallbackText(), 1, 1, true, "sent", transportMessageId = "t1", location = maidan)
        val items = taoMessageMenuItems(mine, canThread = true, inThread = false, aiGateway = true) { false }
        assertEquals("50.45010, 30.52410", items.text)
        assertFalse(items.edit)
        assertFalse(items.ai)
        assertFalse(items.share)
        assertTrue(items.forward)
        assertTrue(items.replyInThread)
        // The walkie has nothing to read out of coordinates.
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(mine.copy(outgoing = false, status = "received"), "peer", playingVoiceNote = false))
    }

    @Test fun mapsAppsGetAGeoUriAndBrowsersOpenStreetMap() {
        assertEquals("geo:50.45010,30.52410?q=50.45010,30.52410(Maidan%20Nezalezhnosti)", maidan.geoUri)
        assertEquals("geo:-33.86882,151.20930?q=-33.86882,151.20930", TaoLocation(-33.86882, 151.2093).geoUri)
        assertEquals("geo:1.00000,2.00000?q=1.00000,2.00000(%D0%9A%D0%B0%D1%84%D0%B5%20%26%20%28bar%29)",
            TaoLocation(1.0, 2.0, title = "Кафе & (bar)").geoUri)
        assertEquals("https://www.openstreetmap.org/?mlat=50.45010&mlon=30.52410#map=16/50.45010/30.52410", maidan.openStreetMapUrl)
    }

    @Test fun aRougherFixStartsFurtherOut() {
        assertEquals(15.0, TaoLocation(1.0, 2.0).zoom, 0.0)
        assertEquals(15.0, TaoLocation(1.0, 2.0, accuracyM = 30.0).zoom, 0.0)
        assertEquals(13.0, TaoLocation(1.0, 2.0, accuracyM = 900.0).zoom, 0.0)
        assertEquals(11.0, TaoLocation(1.0, 2.0, accuracyM = 3000.0).zoom, 0.0)
    }

    @Test fun mapStylesComeFromTheServerAndAreNeverPrinted() {
        val light = "https://tiles.stadiamaps.com/styles/alidade_smooth.json?api_key=secret"
        val dark = "https://tiles.stadiamaps.com/styles/alidade_smooth_dark.json?api_key=secret"
        val styles = TaoMapStyles.fromJson(JSONObject().put("style_url", light).put("dark_style_url", dark))
        assertNotNull(styles)
        assertEquals(light, styles!!.style(dark = false))
        assertEquals(dark, styles.style(dark = true))
        assertFalse("secret" in styles.toString())
        // The dark one defaults to the light one; without a light one there is no map.
        assertEquals(light, TaoMapStyles.fromJson(JSONObject().put("style_url", light))!!.style(dark = true))
        assertNull(TaoMapStyles.fromJson(JSONObject().put("dark_style_url", dark)))
        assertNull(TaoMapStyles.fromJson(JSONObject().put("style_url", "file:///etc/passwd")))
        // Plain http draws no map.
        assertNull(TaoMapStyles.fromJson(JSONObject().put("style_url", "http://tiles.example/light.json")))
    }

    @Test fun liveLocationUpdatesStaySilentHere() {
        // A later kind (docs/protocol.md "Payload kinds a client does not know") is skipped, never shown.
        assertEquals(TaoPayload.Ignored, TaoWire.decode("""{"version":"v1","kind":"tao-silence-location","latitude":1,"longitude":2}"""))
    }
}
