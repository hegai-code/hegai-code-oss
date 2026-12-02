package net.hegai.code.core

import org.junit.Assert.*
import org.junit.Test

class HubLinkTest {
    @Test fun connectLink() {
        assertEquals("https://code.acme.com", HubLink.parse("ccremote://connect?hub=https%3A%2F%2Fcode.acme.com"))
        assertEquals("https://code.acme.com:8443", HubLink.parse("ccremote://connect?x=1&hub=https%3A%2F%2Fcode.acme.com%3A8443"))
        assertEquals("https://code.acme.com", HubLink.parse(HubLink.connectUrl("https://code.acme.com")))
    }
    @Test fun appUrl() {
        assertEquals("https://code.acme.com", HubLink.parse("https://code.acme.com/app"))
        assertEquals("https://code.acme.com:8443", HubLink.parse("https://code.acme.com:8443/app/"))
    }
    @Test fun bareAndLegacy() {
        assertEquals("https://code.acme.com", HubLink.parse("code.acme.com"))
        assertEquals("https://code.acme.com", HubLink.parse("https://code.acme.com"))
        assertEquals("https://code.acme.com", HubLink.parse("wss://code.acme.com/mobile/ui"))
    }
    @Test fun pastedTextReadsLikeAScan() {
        assertEquals("https://code.acme.com", HubLink.parse("  https://code.acme.com/app\n"))
        assertEquals("https://code.acme.com", HubLink.parse(" ccremote://connect?hub=https%3A%2F%2Fcode.acme.com\n"))
    }
    @Test fun rejects() {
        listOf(
            "", "garbage words", "http://code.acme.com/app", "ccremote://connect?hub=http%3A%2F%2Fcode.acme.com",
            "ccremote://connect", "ccremote://auth?hub=https%3A%2F%2Fcode.acme.com", "ftp://code.acme.com",
            "javascript:alert(1)", "https://code.acme.com/other", "https://u:p@code.acme.com/app",
        ).forEach { assertNull(it, HubLink.parse(it)) }
    }

    // A fake pairing secret of the real shape (43 base64url chars), built so no scanner mistakes it for a key.
    private val secret = "Ab1_-".repeat(8) + "Ab1"

    @Test fun pairingHttpsLink() {
        assertEquals(HubLink.Link("https://code.acme.com", secret), HubLink.parseLink("https://code.acme.com/pair#p=$secret"))
        assertEquals(HubLink.Link("https://code.acme.com:8443", secret), HubLink.parseLink(" https://code.acme.com:8443/pair#p=$secret\n"))
        assertEquals("https://code.acme.com", HubLink.parse("https://code.acme.com/pair#p=$secret"))
    }
    @Test fun pairingConnectLink() {
        val link = HubLink.connectUrl("https://code.acme.com", secret)
        assertEquals("ccremote://connect?hub=https%3A%2F%2Fcode.acme.com&pair=$secret", link)
        assertEquals(HubLink.Link("https://code.acme.com", secret), HubLink.parseLink(link))
        assertEquals(HubLink.Link("https://code.acme.com", secret), HubLink.parseLink("ccremote://connect?pair=$secret&hub=https%3A%2F%2Fcode.acme.com"))
    }
    @Test fun oldLinksHaveNoPair() {
        assertEquals(HubLink.Link("https://code.acme.com", null), HubLink.parseLink("https://code.acme.com/app"))
        assertEquals(HubLink.Link("https://code.acme.com", null), HubLink.parseLink("ccremote://connect?hub=https%3A%2F%2Fcode.acme.com"))
        assertEquals(HubLink.Link("https://code.acme.com", null), HubLink.parseLink("code.acme.com"))
    }
    @Test fun brokenPairingLinksAreRefused() {
        listOf(
            "https://code.acme.com/pair", "https://code.acme.com/pair#p=", "https://code.acme.com/pair#p=short",
            "https://code.acme.com/pair#p=$secret!", "https://code.acme.com/pair?x=1#p=$secret", "http://code.acme.com/pair#p=$secret",
            "https://u:p@code.acme.com/pair#p=$secret", "ccremote://connect?hub=https%3A%2F%2Fcode.acme.com&pair=bad",
            "ccremote://connect?pair=$secret", "ccremote://connect?hub=http%3A%2F%2Fcode.acme.com&pair=$secret",
        ).forEach { assertNull(it, HubLink.parseLink(it)) }
    }
}
