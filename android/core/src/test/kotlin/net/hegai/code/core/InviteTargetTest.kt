package net.hegai.code.core

import org.junit.Assert.*
import org.junit.Test

class InviteTargetTest {
    @Test fun email() = assertEquals(InviteTarget.Email("a@b.io"), InviteTarget.parse("  a@b.io "))
    @Test fun telegramIsLowercasedWithoutAt() = assertEquals(InviteTarget.Telegram("vasya_pupkin"), InviteTarget.parse("@Vasya_Pupkin"))
    @Test fun telegramNotSentAsEmail() = assertTrue(InviteTarget.parse("@ivanov") is InviteTarget.Telegram)
    @Test fun badTelegram() { assertNull(InviteTarget.parse("@ab")); assertNull(InviteTarget.parse("@bad name")); assertNull(InviteTarget.parse("@")) }
    @Test fun badEmail() { assertNull(InviteTarget.parse("plain")); assertNull(InviteTarget.parse("a@b")); assertNull(InviteTarget.parse("")) }
}
