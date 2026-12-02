package net.hegai.code.core

import org.junit.Assert.*
import org.junit.Test

class PairingTest {
    @Test fun pkceMatchesRfc7636Example() {
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", Pairing.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"))
    }
    @Test fun verifierIsBase64urlOf32Bytes() {
        val v = Pairing.newVerifier()
        assertEquals(43, v.length)
        assertTrue(v.all { it.isLetterOrDigit() || it == '-' || it == '_' })
        assertNotEquals(v, Pairing.newVerifier())
        assertEquals(43, Pairing.challenge(v).length)
    }
    @Test fun codeNormalization() {
        assertEquals("ABCD-2345", Pairing.normalizeCode("abcd-2345"))
        assertEquals("ABCD-2345", Pairing.normalizeCode(" abcd 2345 "))
        assertEquals("ABCD-2345", Pairing.normalizeCode("ABCD2345"))
        assertEquals("0011-ABCD", Pairing.normalizeCode("OoIl-abcd"))
        listOf("", "ABC-1234", "ABCD-23456", "ABCD-234U", "ABCD-23!5").forEach { assertNull(it, Pairing.normalizeCode(it)) }
    }
    @Test fun claimBodyWithSecretOrCode() {
        assertEquals("""{"secret":"s","codeChallenge":"c","deviceLabel":"Pixel","platform":"android"}""", Pairing.claimBody("s", null, "c", "Pixel").toString())
        assertEquals("""{"code":"ABCD-2345","codeChallenge":"c","deviceLabel":"Pixel","platform":"android"}""", Pairing.claimBody(null, "ABCD-2345", "c", "Pixel").toString())
        assertEquals(64, Pairing.claimBody("s", null, "c", "x".repeat(100))["deviceLabel"].toString().trim('"').length)
    }
    @Test fun errorCodesAreRussian() {
        listOf("invalid_code", "expired", "already_claimed", "rejected", "cancelled", "not_approved", "rate_limited", "account_inactive").forEach {
            val text = Pairing.errorText(it, "english message")
            assertNotEquals(it, "english message", text)
            assertTrue(it, text.any { c -> c in 'а'..'я' })
        }
        assertEquals("Текст хаба", Pairing.errorText("new_code", "Текст хаба"))
        assertTrue(Pairing.errorText(null, null, 500).contains("500"))
    }
    @Test fun claimParsing() {
        val body = """{"pairingId":"p1","matchNumber":47,"hub":"https://Code.Acme.com/","account":{"name":"Владелец","emailMasked":"pa***@a.test"},"expiresAt":"2026-12-01T10:05:00Z"}"""
        val c = Pairing.parseClaim(body, 0)!!
        assertEquals("p1", c.pairingId); assertEquals("47", c.matchNumber); assertEquals("https://code.acme.com", c.hub)
        assertEquals("Владелец", c.accountName); assertEquals("pa***@a.test", c.emailMasked)
        assertEquals(java.time.Instant.parse("2026-12-01T10:05:00Z").toEpochMilli(), c.expiresAtMs)
        assertNull(Pairing.parseClaim("""{"matchNumber":47,"hub":"https://a.com"}""", 0))
        assertNull(Pairing.parseClaim("not json", 0))
        assertEquals(1_700_000_000_000L, Pairing.parseExpiry(kotlinx.serialization.json.JsonPrimitive(1_700_000_000L), 0))
        assertEquals(300_000L, Pairing.parseExpiry(null, 0))
    }
    @Test fun exchangeOutcomes() {
        assertEquals(Pairing.Exchange.Pending, Pairing.parseExchange(202, """{"status":"claimed"}"""))
        assertEquals(Pairing.Exchange.Pending, Pairing.parseExchange(202, ""))
        assertEquals(Pairing.Exchange.Issued("tok", "u"), Pairing.parseExchange(200, """{"token":"tok","userId":"u"}"""))
        assertEquals(Pairing.Exchange.Issued("tok", null), Pairing.parseExchange(200, """{"token":"tok"}"""))
        assertTrue(Pairing.parseExchange(200, "{}") is Pairing.Exchange.Failed)
        val gone = Pairing.parseExchange(410, """{"error":"rejected","message":"x"}""") as Pairing.Exchange.Failed
        assertEquals("rejected", gone.code); assertEquals(Pairing.errorText("rejected"), gone.message)
        assertTrue(Pairing.parseExchange(429, """{"error":"rate_limited"}""") is Pairing.Exchange.Failed)
    }
    @Test fun claimErrorText() {
        assertEquals(Pairing.errorText("invalid_code"), Pairing.errorOf(404, """{"error":"invalid_code","message":"x"}"""))
        assertEquals(Pairing.errorText("rate_limited"), Pairing.errorOf(429, """{"error":"rate_limited"}"""))
        assertTrue(Pairing.errorOf(502, "<html>").contains("502"))
    }
}
