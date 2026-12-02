package net.hegai.code.core

import java.net.URI
import java.net.URLDecoder

/**
 * A "server code" (QR or link) only PROPOSES a hub; the app confirms before switching. Accepted:
 * `ccremote://connect?hub=<https origin>`, `https://host[:port]/app[/]` (the hub's own QR), and anything
 * [HubUrl.normalize] takes (`host`, `https://host`, legacy `wss://host/mobile/ui`).
 */
object HubLink {
    /** A scanned/pasted link: the hub it points at and, for a phone-pairing QR, the one-time pairing secret. */
    data class Link(val hub: String, val pair: String? = null)

    /** The hub origin the text points at, or null when it is not a hub address. */
    fun parse(text: String): String? = parseLink(text)?.hub

    private val secretShape = Regex("^[A-Za-z0-9_-]{16,128}$")

    private fun queryValue(query: String?, key: String): String? = query?.split('&')
        ?.map { it.substringBefore('=') to it.substringAfter('=', "") }
        ?.firstOrNull { it.first == key }?.second
        ?.let { runCatching { URLDecoder.decode(it, "UTF-8") }.getOrNull() ?: return null }

    /**
     * Like [parse], plus the pairing secret of `https://<host>/pair#p=<secret>` and
     * `ccremote://connect?hub=<origin>&pair=<secret>`. A pairing link with a malformed secret is refused.
     */
    fun parseLink(text: String): Link? {
        val raw = text.trim()
        if (raw.isEmpty() || raw.length > 2048) return null
        if (raw.startsWith("ccremote:", ignoreCase = true)) {
            val uri = runCatching { URI(raw) }.getOrNull() ?: return null
            if (uri.host?.lowercase() != "connect" || uri.rawUserInfo != null) return null
            val hub = HubUrl.normalize(queryValue(uri.rawQuery, "hub") ?: return null) ?: return null
            val pair = queryValue(uri.rawQuery, "pair")
            if (pair != null && !secretShape.matches(pair)) return null
            return Link(hub, pair)
        }
        val uri = runCatching { URI(if (raw.contains("://")) raw else "https://$raw") }.getOrNull()
        if (uri != null && uri.scheme?.lowercase() == "https" && uri.rawUserInfo == null && uri.host != null) {
            val port = if (uri.port == -1) "" else ":${uri.port}"
            if (uri.rawPath in setOf("/app", "/app/") && uri.rawQuery == null && uri.rawFragment == null) {
                return HubUrl.normalize("https://${uri.host}$port")?.let { Link(it) }
            }
            if (uri.rawPath == "/pair" && uri.rawQuery == null) {
                val secret = queryValue(uri.rawFragment, "p")?.takeIf { secretShape.matches(it) } ?: return null
                return HubUrl.normalize("https://${uri.host}$port")?.let { Link(it, secret) }
            }
        }
        return HubUrl.normalize(raw)?.let { Link(it) }
    }

    fun connectUrl(hub: String, pair: String? = null): String =
        "ccremote://connect?hub=" + java.net.URLEncoder.encode(hub, "UTF-8") + (pair?.let { "&pair=" + java.net.URLEncoder.encode(it, "UTF-8") } ?: "")
}
