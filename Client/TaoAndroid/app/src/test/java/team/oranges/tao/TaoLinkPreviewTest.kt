package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.net.InetAddress

/** docs/client.md "Link previews": the shared vectors (Client/tao-core/tests/vectors/link_preview.json) on Android's own rules, and what only Android's fetcher needs. */
class TaoLinkPreviewTest {
    private val vectors = JSONObject(File("../../tao-core/tests/vectors/link_preview.json").readText())
    private fun cases(name: String) = vectors.getJSONArray(name).let { list -> List(list.length(), list::getJSONObject) }
    private fun JSONObject.textOrNull(key: String): String? = if (isNull(key)) null else getString(key)

    @Test fun theFirstQualifyingLinkIsTheOnePreviewed() {
        for (case in cases("candidates")) assertEquals(case.getString("name"), case.textOrNull("url"), TaoLinkCandidate.first(case.getString("text")))
    }

    @Test fun youTubeLinksAndTheirStarts() {
        for (case in cases("youtube")) {
            val url = case.getString("url")
            val link = TaoYouTubeLink.parse(url)
            assertEquals(url, case.textOrNull("id"), link?.id)
            assertEquals(url, if (case.isNull("start")) null else case.getInt("start"), link?.start)
        }
        assertEquals("1:30", TaoYouTubeLink("aqz-KE-bpKQ", 90).startLabel)
        assertEquals("1:02:03", TaoYouTubeLink("aqz-KE-bpKQ", 3723).startLabel)
        assertNull(TaoYouTubeLink("aqz-KE-bpKQ", 0).startLabel)
        assertEquals("https://www.youtube.com/watch?v=aqz-KE-bpKQ&t=90s", TaoYouTubeLink("aqz-KE-bpKQ", 90).watchUrl)
    }

    @Test fun aPagesFieldsAsTheOtherClientsReadThem() {
        for (case in cases("html")) {
            val want = case.getJSONObject("expect")
            assertEquals(case.getString("name"),
                TaoLinkPreviewFields(want.textOrNull("title"), want.textOrNull("description"), want.textOrNull("site_name"), want.textOrNull("image")),
                TaoLinkPreviewHtml.parse(case.getString("html"), case.getString("base_url")))
        }
    }

    @Test fun onlyPublicAddressesAreFetched() {
        // Literals: nothing is looked up.
        for (case in cases("addresses")) assertEquals(case.getString("address"), case.getBoolean("public"),
            TaoPublicAddress.isPublic(InetAddress.getByName(case.getString("address"))))
    }

    @Test fun theConsentHostsAreTheSharedList() {
        val shared: JSONArray = vectors.getJSONArray("consent_hosts")
        assertEquals(List(shared.length(), shared::getString).toSet(), TaoLinkFetcher.CONSENT_HOSTS)
    }

    @Test fun theSwitchesAreOnUntilAnEntrySaysOtherwise() {
        val shared = vectors.getJSONObject("settings_merge").getJSONArray("cases")
        for (case in List(shared.length(), shared::getJSONObject)) {
            var entries = emptyMap<String, TaoSettingEntry>()
            val envelopes = case.getJSONArray("envelopes")
            for (envelope in List(envelopes.length(), envelopes::getJSONObject)) {
                if (envelope.getString("sender_account_id") != case.getString("own_account")) continue
                entries = TaoAccountSettings.merge(entries, envelope.optJSONObject("settings"), envelope.getString("sender_device_id"))
            }
            val effective = case.getJSONObject("effective")
            for (key in effective.keys()) assertEquals("${case.getString("name")}: $key", effective.getBoolean(key), TaoAccountSettings.isOn(entries, key))
        }
        assertFalse(TaoAccountSettings.isOn(emptyMap(), TaoAccountSettings.delegateKey("bot")))
    }

    @Test fun noAddressAddsALineToTheRequest() {
        val target = TaoLinkTarget.of("https://example.org/a b\r\nX-Evil: 1?q=\"<é>#part")
        assertEquals("/a%20b%0D%0AX-Evil:%201?q=%22%3C%C3%A9%3E", target?.path)
        assertNull(TaoLinkTarget.of("https://exa mple.org/"))
        assertNull(TaoLinkTarget.of("https://example.org\r\nHost: evil.example/"))
        assertEquals("/", TaoLinkTarget.of("https://example.org")?.path)
        assertEquals("/?q=1", TaoLinkTarget.of("https://example.org?q=1")?.path)
        assertEquals("xn--e1afmkfd.example.org", TaoLinkTarget.of("https://пример.example.org/")?.host)
        // An escape already written stays one.
        assertEquals("/%D0%B0?u=a%26b", TaoLinkTarget.of("https://example.org/%D0%B0?u=a%26b")?.path)
    }

    @Test fun aHostIsJudgedAgainInTheFormItIsAskedIn() {
        // Compatibility letters fold into others: the name that would be asked is a local one.
        assertNull(TaoLinkTarget.of("https://nas.\uFF4Cocal/"))
        assertNull(TaoLinkTarget.of("https://1\uFF0E1\uFF0E1.1/"))
        assertNull(TaoLinkCandidate.previewHost("https://::ffff:1.2.3.4:443/"))
        assertNull(TaoLinkCandidate.previewHost("https://999.1.1.1/"))
        // A browser reads a backslash as a slash: what is before it is the host.
        assertEquals("example.org", TaoLinkCandidate.previewHost("https://example.org\\@evil.example/"))
    }

    @Test fun onlyWebLinksReachABrowser() {
        listOf("https://example.org", "http://192.168.1.1/a", "HTTPS://example.org/x").forEach { assertTrue(it, taoIsWebLink(it)) }
        listOf("file:///etc/passwd", "javascript:alert(1)", "intent://x#Intent;end", "https:///nohost", "mailto:a@b.c", "taos://invite").forEach { assertFalse(it, taoIsWebLink(it)) }
        // The menu's link is any the browser opens, not only one that gets a card.
        assertEquals("http://example.org/plain", TaoLinkCandidate.firstWeb("`https://code.example.org` http://example.org/plain https://x.example.org"))
        assertNull(TaoLinkCandidate.firstWeb("nothing here"))
    }

    @Test fun aCardIsForADirectChatsFinishedMessageItsSenderDidNotOptOut() {
        val message = TaoMessage("m", "peer", "https://example.org/a", 1, 1, false, "received")
        assertEquals("https://example.org/a", taoPreviewedLink(message, message.text))
        assertNull(taoPreviewedLink(message.copy(noLinkPreview = true), message.text))
        assertNull(taoPreviewedLink(message.copy(streaming = true), message.text))
        assertNull(taoPreviewedLink(message.copy(contactId = TaoWe.CHAT_ID), message.text))
    }

    @Test fun aPreviewIsKeptWhole() {
        val preview = TaoLinkPreview("https://example.org/a", 5L, "Title", null, byteArrayOf(1, 2, 3), 600, 300, "Author", "aqz-KE-bpKQ")
        val back = TaoLinkPreview.decode(preview.encode())
        assertEquals(listOf("https://example.org/a", 5L, "Title", null, listOf<Byte>(1, 2, 3), 600, 300, "Author", "aqz-KE-bpKQ", false, false, false),
            listOf(back.url, back.fetchedAt, back.title, back.description, back.image?.toList(), back.imageWidth, back.imageHeight, back.author, back.youtubeId,
                back.youtubeUnavailable, back.domainOnly, back.failed))
        assertTrue(back.isWideImage)
        val failure = TaoLinkPreview.decode(TaoLinkPreview("https://example.org/b", 0L, failed = true).encode())
        assertNull(failure.image)
        assertFalse(failure.isShowable)
        assertTrue(failure.isFresh(TaoLinkPreview.FAILURE_KEPT_MS - 1)); assertFalse(failure.isFresh(TaoLinkPreview.FAILURE_KEPT_MS))
        assertTrue(preview.isFresh(5 + TaoLinkPreview.KEPT_MS - 1)); assertFalse(preview.isFresh(5 + TaoLinkPreview.KEPT_MS))
        // A clock set back does not keep it for ever.
        assertFalse(preview.isFresh(0))
        // Neither a title nor a picture: no card; a consent wall: the domain alone.
        assertFalse(TaoLinkPreview("https://example.org", 0, description = "Only words").isShowable)
        assertTrue(TaoLinkPreview("https://example.org", 0, domainOnly = true).isShowable)
        assertNotNull(TaoLinkPreview("https://www.example.org", 0).host.takeIf { it == "example.org" })
    }

    @Test fun thePlayerPageNamesTheAppAndStaysWithYouTube() {
        val page = TaoYouTubePage.html("aqz-KE-bpKQ", 90)
        assertTrue(page.contains("videoId:'aqz-KE-bpKQ'") && page.contains(",start:90}") && page.contains("origin:'https://team.oranges.tao'"))
        assertTrue(page.contains("https://www.youtube-nocookie.com"))
        assertFalse(TaoYouTubePage.html("aqz-KE-bpKQ", null).contains("start:"))
        assertTrue(TaoYouTubePage.allows("https://www.youtube-nocookie.com/embed/x")); assertTrue(TaoYouTubePage.allows("https://google.com/"))
        listOf("https://evilyoutube.com/", "https://youtube.com.evil.example/", "http://www.youtube.com/", "file:///x", "https://youtube.com@evil.example/").forEach {
            assertFalse(it, TaoYouTubePage.allows(it))
        }
    }
}
