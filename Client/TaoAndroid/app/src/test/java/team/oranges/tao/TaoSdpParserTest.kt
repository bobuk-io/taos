package team.oranges.tao

import android.gov.nist.javax.sdp.fields.AttributeField
import android.javax.sdp.MediaDescription
import android.javax.sdp.SdpFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** The app carries JAIN SIP's SDP parser without its SIP stack (app/build.gradle.kts, `sdpParserJar`): LiveKit needs no more of it. */
class TaoSdpParserTest {
    private val offer = listOf(
        "v=0", "o=- 4611731400430051336 2 IN IP4 127.0.0.1", "s=-", "i=a call", "u=https://example.org/call",
        "e=someone@example.org", "p=+44 171 380 7777", "c=IN IP4 224.2.17.12/127", "b=CT:128", "t=2873397496 2873404696",
        "r=604800 3600 0 90000", "z=2882844526 -1h 2898848070 0", "k=clear:secret", "a=group:BUNDLE 0 1", "a=extmap-allow-mixed",
        "m=audio 9 UDP/TLS/RTP/SAVPF 111 63", "c=IN IP4 0.0.0.0", "a=rtcp:9 IN IP4 0.0.0.0", "a=ice-ufrag:4ZcD",
        "a=fingerprint:sha-256 19:E2:1C:3B:4B:9F:81:E6:B8:5C:F4:A5:A8:D8:73:04", "a=setup:actpass", "a=mid:0", "a=sendrecv", "a=rtcp-mux",
        "a=rtpmap:111 opus/48000/2", "a=fmtp:111 minptime=10;useinbandfec=1", "a=rtpmap:63 red/48000/2",
        "m=video 9 UDP/TLS/RTP/SAVPF 96", "c=IN IP6 ::1", "b=AS:1700", "a=mid:1", "a=rtpmap:96 VP8/90000", "a=rtcp-fb:96 nack pli",
        "a=ssrc:1001 cname:tao", "a=candidate:1 1 udp 2113937151 192.0.2.1 54400 typ host", "",
    ).joinToString("\r\n")

    @Test fun readsAndRewritesAnOfferAsLiveKitDoes() {
        val session = SdpFactory.getInstance().createSessionDescription(offer)
        val media = session.getMediaDescriptions(true).filterIsInstance<MediaDescription>()
        assertEquals(listOf("audio", "video"), media.map { it.media.mediaType })
        val attributes = media[0].getAttributes(true).filterIsInstance<AttributeField>()
        assertEquals(listOf("111 opus/48000/2", "63 red/48000/2"), attributes.filter { it.attribute.name == "rtpmap" }.map { it.attribute.value })
        attributes.first { it.attribute.name == "fmtp" }.value = "111 minptime=10;useinbandfec=1;maxaveragebitrate=48000"
        media[1].addAttribute(AttributeField().apply { name = "fmtp"; value = "96 x-google-start-bitrate=1190" })
        val written = session.toString()
        for (line in offer.split("\r\n").filter { it.startsWith("a=") && "minptime" !in it }) assertTrue(line, "$line\r\n" in written)
        assertTrue("a=fmtp:111 minptime=10;useinbandfec=1;maxaveragebitrate=48000\r\n" in written)
        assertTrue(written.trimEnd().endsWith("a=fmtp:96 x-google-start-bitrate=1190"))
        assertEquals(written, SdpFactory.getInstance().createSessionDescription(written).toString())
    }

    @Test fun leavesTheSipStackOut() {
        for (name in listOf("android.javax.sip.SipFactory", "android.javax.sip.SipStack", "android.gov.nist.javax.sip.SipStackImpl"))
            assertThrows(name, ClassNotFoundException::class.java) { Class.forName(name, false, javaClass.classLoader) }
    }
}
