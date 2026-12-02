package net.hegai.code

import android.content.Context
import java.util.UUID
import net.hegai.code.core.*

/**
 * The list of server profiles (docs/SERVER-PROFILES.md) and what hangs off a profile id: its session token (sealed
 * for its hub, [SessionBinding]) and the small per-profile vaults. The book itself holds no secrets, so plain
 * SharedPreferences; the first read migrates the pre-profiles single sign-in into profile #1.
 * Workers and receivers read it too ([HubSession]), hence the process-wide accessor.
 */
class ProfileStore private constructor(private val context: Context) {
    private val prefs = context.getSharedPreferences("server-profiles", Context.MODE_PRIVATE)
    /** A pre-profiles session issued by another hub: never sent anywhere; the ViewModel queues its revocation. */
    @Volatile var foreignLegacy: SessionBinding.Opened.Foreign? = null; private set

    @Synchronized fun load(): ProfileBook {
        ProfileBook.decode(prefs.getString(KEY, null))?.let { return it }
        val legacy = SessionVault(context)
        val hub = HubConfig.base(context)
        val opened = legacy.read()?.let { SessionBinding.open(it, hub) }
        if (opened is SessionBinding.Opened.Foreign) { foreignLegacy = opened; return ProfileBook() }
        val book = ProfileBook.migrate(hub, opened != null, UUID.randomUUID().toString(), System.currentTimeMillis())
        val profile = book.active
        if (profile != null && opened is SessionBinding.Opened.Valid) {
            // Order matters: the book is saved last, so a death in between repeats the migration instead of losing the session.
            vault(profile.id, "session").write(SessionBinding.seal(profile.hub, opened.token))
            SessionVault(context, "last-account").read()?.let { vault(profile.id, "last-account").write(it) }
            SessionVault(context, "telegram-memo").read()?.let { vault(profile.id, "telegram-memo").write(it) }
        }
        save(book)
        if (profile != null) { legacy.clear(); SessionVault(context, "last-account").clear(); SessionVault(context, "telegram-memo").clear() }
        // The old flat `cache/opened/<machine>` folders are not anyone's namespace now: a disposable cache, dropped once.
        runCatching { java.io.File(context.cacheDir, "opened").deleteRecursively() }
        return book
    }

    /** Called once the ViewModel has dealt with [foreignLegacy]. */
    @Synchronized fun finishForeignLegacy() { SessionVault(context).clear(); foreignLegacy = null; save(ProfileBook()) }

    @Synchronized fun save(book: ProfileBook) {
        check(prefs.edit().putString(KEY, book.encode()).commit()) { "Не удалось сохранить список серверов" }
    }

    fun vault(profileId: String, name: String) = SessionVault(context, Namespace.key(profileId, name))

    /** The profile's session if, and only if, it was issued by the profile's own hub. */
    fun token(profile: Profile): String? = SessionBinding.bound(vault(profile.id, "session").read(), profile.hub)?.token
    fun writeToken(profile: Profile, token: String) = vault(profile.id, "session").write(SessionBinding.seal(profile.hub, token))
    fun clearToken(profileId: String) { vault(profileId, "session").clear() }

    /** Forget everything the profile keeps in secure storage. */
    fun destroy(profileId: String) { listOf("session", "last-account", "telegram-memo").forEach { vault(profileId, it).destroy() } }

    companion object {
        private const val KEY = "book"
        @Volatile private var instance: ProfileStore? = null
        fun get(context: Context): ProfileStore = instance ?: synchronized(this) { instance ?: ProfileStore(context.applicationContext).also { instance = it } }
    }
}
