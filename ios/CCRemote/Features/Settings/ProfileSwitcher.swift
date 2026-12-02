import SwiftUI
import CCRemoteKit

/// Everything that moves the app between server profiles (docs/SERVER-PROFILES.md):
/// switching, adding one through any sign-in, signing out of one. The ONE place
/// that orders the steps, so every door — the list, Google / Telegram / Apple,
/// the pairing QR, a `ccremote://connect` link — behaves the same way.
///
/// Switching never revokes and never wipes: the old profile's session and its
/// namespace stay where they are. Only «Выйти» revokes, and only «Выйти» and
/// «Забыть на этом телефоне» remove anything.
@MainActor
enum ProfileSwitcher {
    // One move at a time. Leaving a profile awaits the hub (up to 1.5 s); a second move that
    // started inside that window used to read the NEXT profile's token and send it to the
    // hub being left (A -> B -> C: B's token went to A). The lock is on the main actor, so
    // check-and-take is atomic.
    private static var busy = false
    static var isBusy: Bool { busy }

    private static func acquire(wait: Bool) async -> Bool {
        var spins = 0
        while busy {
            guard wait, spins < 80 else { return false }
            spins += 1
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        busy = true
        return true
    }
    private static func release() { busy = false }

    /// Make `id` the active profile and connect to its server. A tap while another
    /// move is still under way is ignored.
    static func activate(_ id: UUID, settings: AppSettings, client: CentralClient) async {
        guard await acquire(wait: false) else { return }
        defer { release() }
        guard settings.profiles.profile(id) != nil, settings.profiles.activeId != id else { return }
        guard await leaveActive(settings: settings, client: client) else { return }
        settings.activateProfile(id)
        connect(settings: settings, client: client)
        Haptics.light()
    }

    /// Add a profile holding `session` on `hub` - the hub that ISSUED it, captured by the
    /// caller when the sign-in began - and make it active. The profile that was active
    /// stays signed in. nil = done; otherwise why not (the session is then ended at its hub).
    @discardableResult
    static func adopt(session: String, hub: String, settings: AppSettings, client: CentralClient) async -> String? {
        let failed = "Не получилось сохранить вход на этом телефоне. Войдите ещё раз."
        guard await acquire(wait: true) else {
            CentralClient.revoke(session: session, at: hub)
            return failed
        }
        defer { release() }
        guard await leaveActive(settings: settings, client: client) else {
            CentralClient.revoke(session: session, at: hub)
            return failed
        }
        guard settings.adoptSession(session, hub: hub) != nil else {
            // Not stored (the Keychain refused): nothing was activated, the session is gone.
            // The profile we stepped aside from is still the active one: reconnect it
            // (the connect re-registers its pushes).
            connect(settings: settings, client: client)
            client.flashError(failed)
            return failed
        }
        TelegramSignInMemo.refresh()
        connect(settings: settings, client: client)
        Haptics.success()
        return nil
    }

    /// «Добавить сервер»: the active profile steps aside (stays signed in) and the
    /// sign-in screen opens for `hub` (default: the same one as now). Signing in
    /// there adds a profile; the list on that screen is the way back.
    static func beginAddServer(hub: String? = nil, settings: AppSettings, client: CentralClient) async {
        guard await acquire(wait: false) else { return }
        defer { release() }
        let target = hub ?? settings.hubURL
        guard await leaveActive(settings: settings, client: client) else { return }
        client.disconnect()
        settings.applyActive(nil)
        settings.hubURL = target
        TelegramSignInMemo.refresh()
        Haptics.light()
    }

    /// Sign out of a profile. `revoke` ends the session at its own hub («Выйти»);
    /// without it the profile is only forgotten here («Забыть на этом телефоне»,
    /// for a hub that is unreachable). The last profile leaves the sign-in screen;
    /// otherwise the most recently added remaining one takes over.
    static func signOut(_ id: UUID, revoke: Bool, settings: AppSettings, client: CentralClient) async {
        guard await acquire(wait: true) else { return }
        defer { release() }
        guard let profile = settings.profiles.profile(id) else { return }
        if settings.profiles.activeId == id {
            signOutActiveLocked(revoke: revoke, settings: settings, client: client)
            return
        }
        // Not the one on screen: the hub is told (when asked to), nothing local is shared.
        if revoke, let token = settings.token(of: id) {
            CentralClient.revoke(session: token, at: profile.hub)
        }
        settings.forgetProfile(id)
        Haptics.rigid()
    }

    /// Signs out of the active profile (the session is ended at its hub unless
    /// `revoke` is false) and moves to the next one, or to the sign-in screen.
    static func signOutActive(revoke: Bool = true, settings: AppSettings, client: CentralClient) async {
        guard await acquire(wait: true) else { return }
        defer { release() }
        signOutActiveLocked(revoke: revoke, settings: settings, client: client)
    }

    /// The hub refused the active session («Войти заново»). Only the dead token goes:
    /// the profile and everything in its namespace (favorites, columns, projects, drafts)
    /// stay, so signing in again on the same server picks them up - the new profile that
    /// sign-in makes is folded into this older one once the hub names the person.
    static func expireActive(settings: AppSettings, client: CentralClient) async {
        guard await acquire(wait: true) else { return }
        defer { release() }
        guard settings.profiles.active != nil else { client.disconnect(); return }
        SignOutCleanup.leaveLocal()
        client.disconnect()
        settings.expireActive()
        TelegramSignInMemo.refresh()
        Haptics.rigid()
    }

    private static func signOutActiveLocked(revoke: Bool = true, settings: AppSettings, client: CentralClient) {
        guard let profile = settings.profiles.active else {
            client.disconnect()
            return
        }
        // End the session on the hub too (it used to live on for 90 days after
        // «Выйти»), then forget it here. Signing out does not wait for the hub:
        // a person who asked to leave is not held on screen by a bad network.
        if revoke { SignOutCleanup.run(hubURL: profile.hub, token: settings.token) }
        else { SignOutCleanup.leaveLocal() }
        client.disconnect()
        let next = settings.forgetProfile(profile.id)
        TelegramSignInMemo.refresh()
        if next != nil { connect(settings: settings, client: client) }
        Haptics.rigid()
    }

    /// Before the client moves away from the active profile: the hub stops pushing
    /// to this phone and its Live Activities / delivered notifications go. The
    /// session stays valid.
    ///
    /// The profile and its token are captured BEFORE the await: what is sent to the
    /// hub is that profile's own token, whatever else happens meanwhile. False =
    /// the active profile changed under us; the move is abandoned.
    private static func leaveActive(settings: AppSettings, client: CentralClient) async -> Bool {
        guard let profile = settings.profiles.active, !settings.token.isEmpty else { return true }
        let token = settings.token
        let unregistered = await client.unregisterPush()
        guard settings.profiles.activeId == profile.id, settings.token == token else { return false }
        // The frame did not get out: this hub may keep pushing here. Push actions that
        // cannot be attributed to a hub are then refused (`PushActionRoute`) until it is settled.
        if !unregistered { ProfilePushState.addOwed(hub: profile.hub, UserDefaults.standard) }
        SignOutCleanup.leave(hubURL: profile.hub, token: token)
        return true
    }

    private static func connect(settings: AppSettings, client: CentralClient) {
        guard settings.isConfigured else { client.disconnect(); return }
        // A changed endpoint/token is a new world for the client: it bumps the
        // account generation (late answers of the old one are dropped, the shell
        // is rebuilt), resets its state and loads the profile's own storage scope.
        client.connect(endpoint: settings.hubURL, token: settings.token,
                       workspaceId: settings.workspaceId.isEmpty ? nil : settings.workspaceId)
    }
}
