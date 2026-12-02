package net.hegai.code.core

import org.junit.Assert.*
import org.junit.Test

class ServerProfilesTest {
    private val hubA = "https://code.acme.test"
    private val hubB = "https://code.acme.test"
    private fun p(id: String, hub: String = hubA, user: String? = null, label: String = "") = Profile(id, hub, user, label, 1)

    @Test fun addingAppendsAndDoesNotActivate() {
        val r = ProfileBook().add(p("1", user = "u1"))
        assertFalse(r.replaced)
        assertEquals(listOf("1"), r.book.profiles.map { it.id })
        assertNull(r.book.activeId)
        assertEquals("1", r.book.activate("1").activeId)
        assertNull(r.book.activate("zzz").activeId)
    }

    @Test fun sameHubSameUserIsTheSameProfile() {
        val first = ProfileBook().add(p("1", user = "u1", label = "a@x")).book
        val again = first.add(p("2", user = "u1", label = "new@x"))
        assertTrue(again.replaced)
        assertEquals("1", again.profile.id)
        assertEquals(1, again.book.profiles.size)
        assertEquals("new@x", again.book.profiles.single().label)
    }

    @Test fun anotherUserOrAnotherHubIsAnotherProfile() {
        var book = ProfileBook().add(p("1", user = "u1")).book
        book = book.add(p("2", user = "u2")).book
        book = book.add(p("3", hub = hubB, user = "u1")).book
        assertEquals(3, book.profiles.size)
        // Unknown user never merges at add time.
        assertEquals(4, book.add(p("4")).book.profiles.size)
        assertEquals(5, book.add(p("4")).book.add(p("5")).book.profiles.size)
    }

    @Test fun identifyFillsTheUserAndFoldsADuplicate() {
        val book = ProfileBook(listOf(p("1", user = "u1", label = "old"), p("2")), activeId = "2", legacyOwner = "1")
        val plain = book.identify("2", "u9", "nine")!!
        assertNull(plain.dropped)
        assertEquals("u9", plain.kept.userId)
        assertEquals("nine", plain.book.get("2")?.label)
        val merged = book.identify("2", "u1", "fresh")!!
        assertEquals("1", merged.kept.id)
        assertEquals("2", merged.dropped?.id)
        assertEquals("1", merged.book.activeId)
        assertEquals(listOf("1"), merged.book.profiles.map { it.id })
        assertEquals("fresh", merged.book.profiles.single().label)
        assertEquals("1", merged.book.legacyOwner)
        assertNull(book.identify("missing", "u", "l"))
    }

    @Test fun identifyOnAnotherHubDoesNotMerge() {
        val book = ProfileBook(listOf(p("1", user = "u1"), p("2", hub = hubB)), activeId = "2")
        assertNull(book.identify("2", "u1", "x")!!.dropped)
    }

    @Test fun removingTheActiveOneMovesToTheNext() {
        val book = ProfileBook(listOf(p("1"), p("2"), p("3")), activeId = "2", legacyOwner = "2")
        val r = book.remove("2")
        assertEquals("1", r.next?.id)
        assertEquals("1", r.book.activeId)
        assertNull(r.book.legacyOwner)
        val other = book.remove("3")
        assertNull(other.next)
        assertEquals("2", other.book.activeId)
    }

    @Test fun removingTheLastProfileLeavesNoActive() {
        val r = ProfileBook(listOf(p("1")), activeId = "1").remove("1")
        assertNull(r.next)
        assertNull(r.book.activeId)
        assertTrue(r.book.profiles.isEmpty())
        assertNull(r.book.active)
    }

    @Test fun migrationTurnsTheSingleSignInIntoProfileOne() {
        val book = ProfileBook.migrate(hubB, true, "p1", 5)
        assertEquals(1, book.profiles.size)
        assertEquals(Profile("p1", hubB, null, "code.acme.test", 5), book.active)
        assertEquals("p1", book.legacyOwner)
        val empty = ProfileBook.migrate(hubB, false, "p1", 5)
        assertTrue(empty.profiles.isEmpty()); assertNull(empty.activeId)
    }

    @Test fun bookSurvivesJson() {
        val book = ProfileBook(listOf(p("1", user = "u", label = "Я")), activeId = "1", legacyOwner = "1")
        assertEquals(book, ProfileBook.decode(book.encode()))
        assertNull(ProfileBook.decode("не json"))
        assertNull(ProfileBook.decode(null))
    }

    @Test fun namespacesNeverCollideAcrossProfiles() {
        assertEquals("p1|u:personal", Namespace.scope("p1", "u:personal"))
        assertNotEquals(Namespace.scope("p1", "u:personal"), Namespace.scope("p2", "u:personal"))
        assertEquals("p1", Namespace.profileOf(Namespace.scope("p1", "u:personal")))
        assertNull(Namespace.profileOf("u:personal"))
        assertEquals("telegram-memo-p1", Namespace.key("p1", "telegram-memo"))
    }

    @Test fun onlyTheLegacyOwnerReadsTheOldScope() {
        val book = ProfileBook(listOf(p("1"), p("2")), activeId = "1", legacyOwner = "1")
        assertEquals("u:personal", Namespace.legacyScope(book, "1", "u:personal"))
        assertNull(Namespace.legacyScope(book, "2", "u:personal"))
    }

    @Test fun identifyKeepsTheOlderProfile() {
        val older = Profile("1", hubA, "u1", "old", 1)
        val younger = Profile("2", hubA, null, "", 9)
        // The younger active one is folded into the older.
        val a = ProfileBook(listOf(older, younger), activeId = "2").identify("2", "u1", "x")!!
        assertEquals("1", a.kept.id); assertEquals("2", a.dropped?.id); assertEquals("1", a.book.activeId)
        // The older active one stays; the younger duplicate is dropped.
        val b = ProfileBook(listOf(Profile("1", hubA, null, "", 1), Profile("2", hubA, "u1", "", 9)), activeId = "1", legacyOwner = "1").identify("1", "u1", "x")!!
        assertEquals("1", b.kept.id); assertEquals("u1", b.kept.userId); assertEquals("2", b.dropped?.id)
        assertEquals(listOf("1"), b.book.profiles.map { it.id }); assertEquals("1", b.book.activeId); assertEquals("1", b.book.legacyOwner)
    }

    @Test fun signInReusesATokenlessProfileOfThatHub() {
        val expired = Profile("1", hubA, null, "code.acme.test", 1)
        val book = ProfileBook(listOf(expired), activeId = "1", legacyOwner = "1")
        val r = book.add(p("new", user = "u1", label = "me@x"), reusable = expired)
        assertTrue(r.replaced); assertEquals("1", r.profile.id); assertEquals("u1", r.profile.userId)
        assertEquals(1, r.book.profiles.size)
        // Unknown account on sign-in (identified later by the first snapshot) reuses it too.
        assertEquals("1", book.add(p("new"), reusable = expired).profile.id)
    }

    @Test fun signInNeverReusesAnotherHubOrAnotherKnownAccount() {
        val other = Profile("1", hubB, null, "", 1)
        assertFalse(ProfileBook(listOf(other)).add(p("n", user = "u"), reusable = other).replaced)
        val known = Profile("1", hubA, "u1", "", 1)
        val r = ProfileBook(listOf(known)).add(p("n", user = "u2"), reusable = known)
        assertFalse(r.replaced); assertEquals(2, r.book.profiles.size)
    }
}
