package net.hegai.code

import android.content.Context
import net.hegai.code.core.SessionBinding

/**
 * The active profile's hub and session, for workers and receivers ([ProfileStore] holds the profiles). The pair is
 * read together and bound to the hub that issued it ([SessionBinding]): use both halves of the value for the URL and
 * the bearer, never a second read next to a separately read token.
 */
class HubSession(private val context: Context) {
    /** null: signed out, or the stored session belongs to another hub. */
    fun bound(): SessionBinding.Bound? = activeProfile()?.let { (_, bound) -> bound }

    /** The active profile's id with its bound session (null: signed out or no session for that hub). */
    fun activeProfile(): Pair<String, SessionBinding.Bound>? {
        val store = ProfileStore.get(context)
        val profile = store.load().active ?: return null
        return store.token(profile)?.let { profile.id to SessionBinding.Bound(profile.hub, it) }
    }

    /**
     * A named profile's hub, session and account — NOT the active one: a push action must go to the server that raised
     * the notification, whatever profile is active by the time it is tapped. Null when that profile is gone or signed out.
     */
    fun of(profileId: String): Triple<SessionBinding.Bound, String?, Boolean>? {
        val store = ProfileStore.get(context)
        val book = store.load()
        val profile = book.get(profileId) ?: return null
        val bound = store.token(profile)?.let { SessionBinding.Bound(profile.hub, it) } ?: return null
        return Triple(bound, profile.userId, book.activeId == profileId)
    }
}
