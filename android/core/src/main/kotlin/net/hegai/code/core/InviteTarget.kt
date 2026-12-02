package net.hegai.code.core

/** What the team «Пригласить» field holds: an e-mail, or a Telegram @username. Twin of web/src/inviteTarget.ts. */
sealed interface InviteTarget {
    data class Email(val email: String) : InviteTarget
    data class Telegram(val username: String) : InviteTarget

    companion object {
        private val TG_USERNAME = Regex("^[A-Za-z0-9_]{5,32}$")
        private val EMAIL = Regex("^[^\\s@]+@[^\\s@.][^\\s@]*\\.[^\\s@.]+$")

        /** Only input that starts with «@» is a Telegram username; everything else is an e-mail. `null` when it is neither. */
        fun parse(raw: String): InviteTarget? {
            val value = raw.trim()
            if (value.startsWith("@")) {
                val name = value.drop(1)
                return if (TG_USERNAME.matches(name)) Telegram(name.lowercase()) else null
            }
            return if (value.length <= 254 && EMAIL.matches(value)) Email(value) else null
        }
    }
}
