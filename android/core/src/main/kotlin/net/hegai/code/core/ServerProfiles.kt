package net.hegai.code.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString

/**
 * One server the phone is signed in to (docs/SERVER-PROFILES.md): the hub origin plus the account on it.
 * The token is NOT here — it lives in the secure vault under [id]. [userId] is null until the first snapshot
 * (or the pairing answer) names the account; [label] is what the list shows next to the host.
 */
@Serializable data class Profile(val id: String, val hub: String, val userId: String? = null, val label: String = "", val addedAt: Long = 0)

/**
 * The list of profiles and the active one. Pure: every operation returns a new book, storage is the caller's.
 * Rule: the same hub and the same user is the same profile; another user on the same hub is another profile.
 */
@Serializable data class ProfileBook(
    val profiles: List<Profile> = emptyList(),
    val activeId: String? = null,
    /** The profile that inherited the pre-profiles global storage (caches, last account); its old keys are read once. */
    val legacyOwner: String? = null,
) {
    val active: Profile? get() = profiles.firstOrNull { it.id == activeId }
    fun get(id: String?): Profile? = profiles.firstOrNull { it.id == id }
    fun find(hub: String, userId: String?): Profile? = userId?.let { u -> profiles.firstOrNull { it.hub == hub && it.userId == u } }

    /** [replaced]: an existing profile (same hub + user) took the place of [profile]; its id stays, so does its data. */
    data class Added(val book: ProfileBook, val profile: Profile, val replaced: Boolean)

    /**
     * [reusable]: the active profile when it has no live session (expired, or migrated and never identified). A sign-in
     * on its hub takes it over instead of adding a second one, so its drafts and caches are not stranded. It is taken
     * only when its account is unknown or the same as the candidate's; an account known to be another is never reused.
     */
    fun add(candidate: Profile, reusable: Profile? = null): Added {
        val same = find(candidate.hub, candidate.userId)
            ?: reusable?.takeIf { r -> r.hub == candidate.hub && (r.userId == null || r.userId == candidate.userId) && profiles.any { it.id == r.id } }
        if (same != null) {
            val kept = same.copy(label = candidate.label.ifBlank { same.label }, userId = same.userId ?: candidate.userId)
            return Added(copy(profiles = profiles.map { if (it.id == same.id) kept else it }), kept, true)
        }
        return Added(copy(profiles = profiles + candidate), candidate, false)
    }

    fun activate(id: String): ProfileBook = if (profiles.any { it.id == id }) copy(activeId = id) else this

    /** [next]: where to go when the active profile was removed (the first one left), null when it was the last. */
    data class Removed(val book: ProfileBook, val next: Profile?)

    fun remove(id: String): Removed {
        val rest = profiles.filterNot { it.id == id }
        val active = if (activeId == id) rest.firstOrNull()?.id else activeId
        return Removed(copy(profiles = rest, activeId = active, legacyOwner = legacyOwner.takeIf { it != id }), if (activeId == id) rest.firstOrNull() else null)
    }

    /** [dropped]: the profile that was folded into [kept] because the account turned out to be there already. */
    data class Identified(val book: ProfileBook, val kept: Profile, val dropped: Profile?)

    /** The account behind [id] is now known. A profile of that user on that hub already there absorbs this one (the older of the two stays). */
    fun identify(id: String, userId: String, label: String): Identified? {
        val own = get(id) ?: return null
        val other = profiles.firstOrNull { it.id != id && it.hub == own.hub && it.userId == userId }
        if (other == null) {
            val kept = own.copy(userId = userId, label = label.ifBlank { own.label })
            return Identified(copy(profiles = profiles.map { if (it.id == id) kept else it }), kept, null)
        }
        // The older profile survives (it holds the older data and is the legacy owner more often); the younger one is dropped.
        val keepOwn = own.addedAt < other.addedAt
        val kept = if (keepOwn) own.copy(userId = userId, label = label.ifBlank { own.label }) else other.copy(label = label.ifBlank { other.label })
        val gone = if (keepOwn) other else own
        val list = profiles.filterNot { it.id == gone.id }.map { if (it.id == kept.id) kept else it }
        return Identified(copy(profiles = list, activeId = if (activeId == gone.id) kept.id else activeId, legacyOwner = if (legacyOwner == gone.id) kept.id else legacyOwner), kept, gone)
    }

    fun encode(): String = wireJson.encodeToString(this)

    companion object {
        fun decode(text: String?): ProfileBook? = text?.let { runCatching { wireJson.decodeFromString<ProfileBook>(it) }.getOrNull() }

        /**
         * First launch of the build with profiles: a stored single sign-in on [hub] becomes profile #1, active.
         * No sign-in: an empty book (the hub setting stays what the login screen uses).
         */
        fun migrate(hub: String, signedIn: Boolean, id: String, now: Long): ProfileBook =
            if (!signedIn) ProfileBook()
            else ProfileBook(listOf(Profile(id, hub, null, HubUrl.label(hub), now)), id, legacyOwner = id)
    }
}

/**
 * Storage namespaces: everything that used to be "the account" is keyed with the profile id, so switching profiles
 * swaps namespaces instead of wiping. The plain (pre-profiles) keys belong to [ProfileBook.legacyOwner].
 */
object Namespace {
    private const val SEP = "|"

    /** Cache scope of one account/workspace inside a profile. */
    fun scope(profileId: String, owner: String) = "$profileId$SEP$owner"

    /** The profile a scope belongs to (null: an old, unprefixed scope). */
    fun profileOf(scope: String): String? = scope.substringBefore(SEP, "").takeIf { it.isNotEmpty() && SEP in scope }

    /** Any other per-profile key (drafts, opened-files folder, vault names). */
    fun key(profileId: String, name: String) = "$name-$profileId"

    /** The pre-profiles scope to read once, only for the profile that inherited the old storage. */
    fun legacyScope(book: ProfileBook, profileId: String, owner: String): String? = owner.takeIf { book.legacyOwner == profileId }
}
