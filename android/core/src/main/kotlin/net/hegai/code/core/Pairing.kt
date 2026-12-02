package net.hegai.code.core

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import kotlinx.serialization.json.*

/**
 * Phone sign-in by QR (docs/PHONE-PAIRING.md): the phone claims a pairing the web created, shows a match
 * number, and polls `exchange` until the person approves on the web. Possession is proved with PKCE (S256).
 */
object Pairing {
    private const val CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    private val url64 = Base64.getUrlEncoder().withoutPadding()

    /** `XXXX-XXXX` for what a person typed (case, dash and spaces ignored; Crockford O/I/L read as 0/1/1), else null. */
    fun normalizeCode(input: String): String? {
        val chars = input.uppercase().filterNot { it == '-' || it.isWhitespace() }
            .map { when (it) { 'O' -> '0'; 'I', 'L' -> '1'; else -> it } }
        if (chars.size != 8 || chars.any { it !in CROCKFORD }) return null
        return chars.take(4).joinToString("") + "-" + chars.drop(4).joinToString("")
    }

    /** 32 random bytes, base64url without padding (43 chars). */
    fun newVerifier(random: SecureRandom = SecureRandom()): String = url64.encodeToString(ByteArray(32).also(random::nextBytes))

    /** `base64url(sha256(verifier))`, no padding. */
    fun challenge(verifier: String): String = url64.encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII)))

    fun claimBody(secret: String?, code: String?, challenge: String, deviceLabel: String): JsonObject = buildJsonObject {
        if (secret != null) put("secret", secret) else put("code", code.orEmpty())
        put("codeChallenge", challenge)
        put("deviceLabel", deviceLabel.take(64))
        put("platform", "android")
    }

    fun exchangeBody(pairingId: String, verifier: String): JsonObject = buildJsonObject {
        put("pairingId", pairingId); put("codeVerifier", verifier)
    }

    fun claimUrl(hub: String) = "$hub/api/auth/pairings/claim"
    fun exchangeUrl(hub: String) = "$hub/api/auth/pairings/exchange"

    /** What the person reads for a hub error code (the hub's own message is only a fallback for unknown codes). */
    fun errorText(code: String?, serverMessage: String? = null, http: Int = 0): String = when (code) {
        "invalid_code" -> "Код не подходит. Проверьте адрес сервера и код."
        "expired" -> "Время кода вышло. Создайте новый код на компьютере."
        "already_claimed" -> "Этот код уже использован другим телефоном. Создайте новый на компьютере."
        "rejected" -> "Подключение отклонено на компьютере."
        "cancelled" -> "Подключение отменено."
        "not_approved" -> "Ждём подтверждения на компьютере."
        "rate_limited" -> "Слишком много попыток. Подождите немного и повторите."
        "account_inactive" -> "Аккаунт отключён. Обратитесь к администратору сервера."
        else -> serverMessage?.takeIf { it.isNotBlank() && it.length <= 300 }
            ?: if (http > 0) "Сервер не принял подключение (HTTP $http). Попробуйте ещё раз." else "Не удалось связаться с сервером. Проверьте интернет."
    }

    /** The text for a failed claim: the hub's error code first, its own message and the HTTP status as fallbacks. */
    fun errorOf(http: Int, body: String): String {
        val json = runCatching { wireJson.parseToJsonElement(body.ifBlank { "{}" }) as? JsonObject }.getOrNull()
        return errorText(json?.get("error").text(), json?.get("message").text(), http)
    }

    data class Claim(val pairingId: String, val matchNumber: String, val hub: String, val accountName: String, val emailMasked: String, val expiresAtMs: Long)

    private fun JsonElement?.text(): String? = (this as? JsonPrimitive)?.contentOrNull

    /** `expiresAt` may be ISO-8601, epoch seconds or epoch milliseconds; unreadable → five minutes from [nowMs]. */
    fun parseExpiry(value: JsonElement?, nowMs: Long): Long {
        val text = value.text() ?: return nowMs + 300_000
        text.toLongOrNull()?.let { return if (it < 100_000_000_000L) it * 1000 else it }
        return runCatching { java.time.Instant.parse(text).toEpochMilli() }.getOrDefault(nowMs + 300_000)
    }

    fun parseClaim(body: String, nowMs: Long): Claim? {
        val json = runCatching { wireJson.parseToJsonElement(body) as? JsonObject }.getOrNull() ?: return null
        val id = json["pairingId"].text()?.takeIf { it.isNotBlank() } ?: return null
        val match = json["matchNumber"].text()?.takeIf { it.isNotBlank() } ?: return null
        val account = json["account"] as? JsonObject
        val hub = json["hub"].text()?.let(HubUrl::normalize) ?: return null
        return Claim(id, match, hub, account?.get("name").text().orEmpty(), account?.get("emailMasked").text().orEmpty(), parseExpiry(json["expiresAt"], nowMs))
    }

    sealed interface Exchange {
        data object Pending : Exchange
        data class Issued(val token: String, val userId: String? = null) : Exchange
        data class Failed(val code: String?, val message: String) : Exchange
    }

    /** 202 keeps polling; 200 carries the token (once); anything else ends the pairing with a readable text. */
    fun parseExchange(http: Int, body: String): Exchange {
        val json = runCatching { wireJson.parseToJsonElement(body.ifBlank { "{}" }) as? JsonObject }.getOrNull()
        val code = json?.get("error").text()
        if (http == 202 || code == "not_approved") return Exchange.Pending
        if (http == 200) {
            val token = json?.get("token").text()?.takeIf { it.isNotBlank() && it.length <= 4096 }
            return if (token != null) Exchange.Issued(token, json?.get("userId").text()?.takeIf { it.isNotBlank() }) else Exchange.Failed(null, "Сервер не вернул вход. Начните заново.")
        }
        return Exchange.Failed(code, errorText(code, json?.get("message").text(), http))
    }
}
