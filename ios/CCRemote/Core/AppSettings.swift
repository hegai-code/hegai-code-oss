import Foundation
import Observation
import SwiftUI
import CCRemoteKit

/// App-wide appearance preference. `system` follows the OS; `light`/`dark` pin it.
enum ThemePreference: String, CaseIterable, Sendable {
    case system, light, dark
    var label: String {
        switch self {
        case .system: return "Как в системе"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }
    /// nil => follow the system (no override).
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// User-facing settings. Token lives in the Keychain (not UserDefaults);
/// favorites + hub URL + notification toggle + theme live in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    /// Full ws endpoint the client connects to; the app only appends `?token=`.
    /// Production default lands on the dedicated mobile path (added in M5).
    var hubURL: String {
        didSet { defaults.set(hubURL, forKey: Keys.hubURL) }
    }

    /// `"machineId::sessionId"` keys — same format as the web's `cc-favs`.
    var favorites: Set<String> {
        didSet { if !applying { defaults.set(Array(favorites), forKey: ns(Keys.favorites)) } }
    }

    /// Drawer projects this person hid, by `DrawerModel.Project.id`
    /// (machine + folder). Per device, like the web's `cc-hidden-projects`.
    var hiddenProjects: Set<String> {
        didSet { if !applying { defaults.set(Array(hiddenProjects), forKey: ns(Keys.hiddenProjects)) } }
    }

    var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Keys.notificationsEnabled) }
    }

    /// System / light / dark. Drives `.preferredColorScheme` at the app root.
    var themePreference: ThemePreference {
        didSet { defaults.set(themePreference.rawValue, forKey: Keys.themePreference) }
    }
    var colorScheme: ColorScheme? { themePreference.colorScheme }

    /// Defaults applied to every run this client opens ("" = the SDK's own
    /// default). Shown and edited in Settings so «что сейчас по дефолту» is a
    /// fact on screen, not folklore.
    var defaultModel: String {
        didSet { defaults.set(defaultModel, forKey: Keys.defaultModel) }
    }
    var defaultEffort: String {
        didSet { defaults.set(defaultEffort, forKey: Keys.defaultEffort) }
    }
    /// Which agent the start screen offers by default ("claude" | "codex" |
    /// "opencode") — the web's `cc-agent`. Advisory: the hub still decides for
    /// `member`s. "opencode" is client-local only (a Codex session on a
    /// `pool-go/` model) and is never sent on the wire.
    var preferredAgent: String {
        didSet { defaults.set(preferredAgent, forKey: Keys.preferredAgent) }
    }
    /// The Columns split, `machineId::sessionId` per pane (the web's
    /// `cc-columns`). Web semantics: clearing the screen must not erase the
    /// remembered set — an empty value never overwrites a stored non-empty one.
    var columnRefs: [String] {
        didSet {
            if applying { return }
            if columnRefs.isEmpty,
               !(defaults.stringArray(forKey: ns(Keys.columnRefs)) ?? []).isEmpty { return }
            defaults.set(columnRefs, forKey: ns(Keys.columnRefs))
        }
    }

    /// The workspace session minted by HegAI SSO (or, for dev builds, a fleet
    /// token typed by hand). Kept out of UserDefaults — mirror of the Keychain.
    ///
    /// With server profiles this is the ACTIVE profile's token. Setting a
    /// non-empty one with no active profile creates it; the sign-in paths go
    /// through `adoptSession` / `ProfileSwitcher` instead of writing it by hand.
    var token: String {
        didSet {
            if applying { return }
            persistToken()
        }
    }

    /// The servers this phone is signed in to and which one is active
    /// (docs/SERVER-PROFILES.md). `hubURL`, `token` and the per-account values
    /// below always mirror the active profile.
    private(set) var profiles: ProfileStore

    /// True while a mirror of the active profile is being loaded, so the
    /// `didSet`s do not write the values back into another namespace.
    @ObservationIgnored private var applying = false
    private let vault: ProfileTokenVault = KeychainProfileVault()
    /// The migration to profiles could not read or save the old single session: the legacy
    /// Keychain slot is then the only copy and must not be deleted (a later launch retries).
    @ObservationIgnored private var legacyHeld = false

    /// Last workspace the user looked at, so a relaunch lands where they left.
    var workspaceId: String {
        didSet { if !applying { defaults.set(workspaceId, forKey: ns(Keys.workspaceId)) } }
    }

    private let defaults = UserDefaults.standard
    /// A per-account key in the active profile's namespace (plain key while signed out).
    private func ns(_ key: String) -> String { ProfileNamespace.key(key, profile: profiles.activeId) }
    private enum Keys {
        static let profiles = ProfileStore.defaultsKey
        /// The profile that inherits the old global E2EE ring, while that move is still owed.
        static let e2eeLegacyTarget = "serverProfiles.e2eeLegacyTarget"
        static let hubURL = "hubURL"
        static let favorites = "favorites"
        static let hiddenProjects = "hiddenProjects"
        static let notificationsEnabled = "notificationsEnabled"
        static let themePreference = "themePreference"
        static let workspaceId = "workspaceId"
        static let defaultModel = "defaultModel"
        static let defaultEffort = "defaultEffort"
        static let preferredAgent = "preferredAgent"
        /// Left by the removed personal home (1.0.21–1.0.28); only ever deleted.
        static let legacyHomeMode = "homeMode"
        static let legacyTapeEnabledHint = "tapeEnabledHint"
        static let columnRefs = "columnRefs"
    }

    static let defaultHubURL = "wss://code.acme.test/mobile/ui"
    /// The pre-rename default. `hubURL` is persisted to UserDefaults the first
    /// time it is set, so changing `defaultHubURL` alone only ever reaches FRESH
    /// installs — every existing user would stay pointed at the old host forever.
    /// Rewriting the stored value is the only thing that moves them, and it is
    /// safe precisely because it only fires when the stored value is untouched
    /// (anyone who typed their own hub in Settings keeps it).
    static let legacyDefaultHubURL = "wss://claude.acme.test/mobile/ui"

    init() {
        let d = UserDefaults.standard
        let env = ProcessInfo.processInfo.environment
        let vault = KeychainProfileVault()
        // Provisioning affordance: launch env can pre-seed the hub URL + token so
        // the app connects without hand-typing (Simulator or a devicectl launch).
        // The env hub is kept APART from the stored one: it is only ever the hub the
        // env session is adopted for (below), never what the stored session is read against.
        let storedHub = d.string(forKey: Keys.hubURL)
        let baseHub = (storedHub == Self.legacyDefaultHubURL ? Self.defaultHubURL : storedHub)
            ?? Self.defaultHubURL
        let requestedHub = env["CC_HUB_URL"]
        var hub = baseHub

        // Server profiles. First launch of the version that has them: the single
        // (hub, token) becomes profile #1 and its old plain-keyed account data is
        // copied into that profile's namespace. Nothing is revoked or lost, and an
        // unreadable Keychain or a failed save defers the migration instead of
        // reading as «signed out» (the legacy slot is then kept as it is).
        var store: ProfileStore
        var legacyHeld = false
        if let saved = ProfileStore.decode(d.data(forKey: Keys.profiles)) {
            store = saved
        } else {
            switch ProfileMigration.run(legacyHub: baseHub, legacy: KeychainStore.readToken(forHub: baseHub), vault: vault) {
            case .migrated(let migrated):
                store = migrated
                if let first = store.active {
                    ProfileNamespace.migrateLegacyKeys(into: first.id, store: d)
                    d.set(first.id.uuidString, forKey: Keys.e2eeLegacyTarget)
                }
                d.set(store.encoded(), forKey: Keys.profiles)
            case .signedOut:
                // Signed out at the update: what the plain keys hold belonged to an
                // account that is gone, so no later profile may inherit it.
                store = ProfileStore()
                d.set(true, forKey: ProfileNamespace.migratedFlag)
                d.set(store.encoded(), forKey: Keys.profiles)
            case .deferred:
                store = ProfileStore()
                legacyHeld = true
            }
        }
        // Only a session stored for THIS hub: a token bound to another hub is
        // never sent here (`ProfileNamespace.decodeToken`). A profile whose token
        // is gone stays listed (to forget it, or sign in again) but is not usable.
        var activeToken = ""
        if let active = store.active {
            hub = active.hub
            activeToken = vault.token(for: active.id, hub: active.hub) ?? ""
        }
        Self.migrateLegacyE2ee(defaults: d)
        E2eeKeyRing.shared.rebind(profile: store.activeId)
        let scope = store.activeId
        ActiveProfileScope.id = scope
        func key(_ k: String) -> String { ProfileNamespace.key(k, profile: scope) }

        self.profiles = store
        self.legacyHeld = legacyHeld
        self.hubURL = hub
        self.favorites = Set(d.stringArray(forKey: key(Keys.favorites)) ?? [])
        self.hiddenProjects = Set(d.stringArray(forKey: key(Keys.hiddenProjects)) ?? [])
        self.notificationsEnabled = d.object(forKey: Keys.notificationsEnabled) as? Bool ?? true
        // Default to LIGHT to match the web's ChatGPT-style default; the picker
        // still offers system/light/dark. CC_THEME=dark|light|system is a launch
        // affordance for Simulator screenshots (like CC_DRAWER/CC_OPEN).
        self.themePreference = env["CC_THEME"].flatMap(ThemePreference.init)
            ?? d.string(forKey: Keys.themePreference).flatMap(ThemePreference.init) ?? .light
        // Playbooks are gone (see Models.swift). The stored blob is left in
        // UserDefaults rather than migrated away: it is a few hundred bytes, and
        // a deletion pass would be more code than the thing it removes.
        self.token = activeToken
        self.workspaceId = d.string(forKey: key(Keys.workspaceId)) ?? ""
        self.defaultModel = d.string(forKey: Keys.defaultModel) ?? ""
        self.defaultEffort = d.string(forKey: Keys.defaultEffort) ?? ""
        self.preferredAgent = d.string(forKey: Keys.preferredAgent) ?? "claude"
        // The personal home («Личное», the assistant's tape) is gone: home is
        // always the hub. A stored `.personal` choice and the cached «tape is
        // on» hint are dropped so nothing can bring the mode back.
        d.removeObject(forKey: Keys.legacyHomeMode)
        d.removeObject(forKey: Keys.legacyTapeEnabledHint)
        // CC_COLUMNS="machineId::sessionId,machineId::sessionId" seeds the Columns
        // split for a Simulator screenshot run (with CC_TAB=columns).
        // Like CC_THEME it is an override for THIS launch — not persisted, so a
        // screenshot run never overwrites the set the device remembers.
        self.columnRefs = env["CC_COLUMNS"].map { raw in
            raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } ?? d.stringArray(forKey: key(Keys.columnRefs)) ?? []
        // A launch-provided session is a profile like any other (reused when the same
        // one is already there), stored for the hub the env named (else the current one) -
        // never for another hub than the one it was meant for.
        let targetHub = requestedHub ?? hub
        if let t = env["CC_TOKEN"], !t.isEmpty {
            if let active = profiles.active, HegaiAuth.sameHub(active.hub, targetHub), activeToken == t {
                // already the active profile
            } else {
                adoptSession(t, hub: targetHub)
            }
        } else if let requested = requestedHub,
                  !(profiles.active.map { HegaiAuth.sameHub($0.hub, requested) } ?? false) {
            // A hub typed at launch without a session: the sign-in screen for that hub.
            if profiles.active != nil { applyActive(nil) }
            hubURL = requested
        }
    }

    /// The ring that lived in the one global Keychain item moves into profile #1's own item.
    /// Retried at every launch until it has gone through (an unreadable Keychain says nothing).
    private static func migrateLegacyE2ee(defaults d: UserDefaults) {
        guard let raw = d.string(forKey: Keys.e2eeLegacyTarget), let target = UUID(uuidString: raw) else { return }
        let outcome = E2eeRingMigration.move(from: KeychainE2eeStorage(profile: nil),
                                             to: KeychainE2eeStorage(profile: target))
        if outcome != .failed { d.removeObject(forKey: Keys.e2eeLegacyTarget) }
    }

    // MARK: Server profiles

    /// Adds a profile for `hub` holding `session`, and makes it active. The previous
    /// profile stays signed in — nothing is revoked. The caller connects the client
    /// (see `ProfileSwitcher`).
    ///
    /// `hub` is REQUIRED and is the hub that issued `session`: the address in the
    /// settings may have moved on while the sign-in was in flight. When the session
    /// cannot be stored (the Keychain refuses) nothing is activated, the session is
    /// ended at its hub and nil comes back.
    ///
    /// Same hub + same user is one profile, but the user is only known after the
    /// first snapshot: until `bindViewer` folds the two together a second sign-in
    /// on the same hub is a second row.
    @discardableResult
    func adoptSession(_ session: String, hub: String) -> ServerProfile? {
        var next = profiles
        let added = next.add(hub: hub)
        guard vault.save(session, for: added.profile.id, hub: hub),
              vault.token(for: added.profile.id, hub: hub) == session else {
            vault.delete(added.profile.id)
            CentralClient.revoke(session: session, at: hub)
            return nil
        }
        profiles = next
        applyActive(added.profile.id)
        return added.profile
    }

    /// Points the mirror (`hubURL`, `token`, per-account values) at profile `id`
    /// (nil = no active profile: the sign-in screen). Does not touch the client.
    func applyActive(_ id: UUID?) {
        let before = profiles.activeId
        var next = profiles
        next.activate(id)
        profiles = next
        ActiveProfileScope.id = next.activeId
        defaults.set(next.encoded(), forKey: Keys.profiles)
        if next.activeId != before {
            // Pushes, E2EE keys and the «delivered before the switch» line follow the active profile.
            ProfilePushState.markActivated(defaults)
            E2eeKeyRing.shared.rebind(profile: next.activeId)
        }
        applying = true
        defer { applying = false }
        if let p = next.active {
            hubURL = p.hub
            // Registering with this hub again settles whatever unregistration it was owed.
            ProfilePushState.clearOwed(ifHub: p.hub, defaults)
            let t = vault.token(for: p.id, hub: p.hub) ?? ""
            token = t
            // The single legacy slot keeps the ACTIVE session for the readers that
            // run before `AppSettings` exists (a background notification action).
            // While the migration is still owed it is the only copy: not deleted.
            if t.isEmpty { dropLegacySlot() } else if KeychainStore.saveToken(t, hub: p.hub) { legacyHeld = false }
        } else {
            token = ""
            dropLegacySlot()
        }
        loadNamespace()
    }

    private func dropLegacySlot() {
        if !legacyHeld { KeychainStore.deleteToken() }
    }

    /// The hub refused the active session («Войти заново»): the token goes, the PROFILE
    /// stays — with its favorites, columns, projects and drafts. Signing in again on that
    /// server adds a profile that `bindViewer` folds back into this (older) one.
    func expireActive() {
        guard let active = profiles.active else { return }
        vault.delete(active.id)
        applying = true
        token = ""
        applying = false
        dropLegacySlot()
    }

    /// Switch to an existing profile (mirror only).
    func activateProfile(_ id: UUID) {
        guard profiles.profile(id) != nil else { return }
        applyActive(id)
    }

    /// Removes a profile: its token, its namespace. When it was active the most
    /// recently added remaining one takes over (returns its id, nil = signed out).
    /// On-disk transcript caches are keyed by account, not profile, and stay —
    /// the same as after a plain sign-out today.
    @discardableResult
    func forgetProfile(_ id: UUID) -> UUID? {
        guard profiles.profile(id) != nil else { return profiles.activeId }
        let wasActive = profiles.activeId == id
        var next = profiles
        next.remove(id)
        vault.delete(id)
        ProfileNamespace.eraseNamespace(of: id, store: defaults)
        _ = KeychainE2eeStorage(profile: id).erase()
        if defaults.string(forKey: Keys.e2eeLegacyTarget) == id.uuidString { defaults.removeObject(forKey: Keys.e2eeLegacyTarget) }
        profiles = next
        if wasActive { applyActive(next.activeId) } else { defaults.set(next.encoded(), forKey: Keys.profiles) }
        return profiles.activeId
    }

    /// The token stored for a profile that may not be the active one.
    func token(of id: UUID) -> String? {
        profiles.profile(id).flatMap { vault.token(for: $0.id, hub: $0.hub) }
    }

    /// The first snapshot named the viewer of the active profile: remember who it
    /// is, and fold a duplicate (same hub + same user) into the older profile.
    func bindViewer(_ viewer: ViewerContext) {
        guard let active = profiles.active else { return }
        let label = viewer.displayName
        if let known = active.userId, known != viewer.userId { return }
        if active.userId == viewer.userId, active.label == label { return }
        var next = profiles
        let outcome = ProfileMerge.bind(&next, id: active.id, userId: viewer.userId, label: label,
                                        liveToken: token, vault: vault)
        switch outcome.result {
        case .bound:
            profiles = next
            defaults.set(next.encoded(), forKey: Keys.profiles)
        case let .merged(survivor, removed):
            // The token could not be moved: nothing changed, the two rows stay (a retry on the next snapshot).
            guard !outcome.failed else { return }
            // The sessions the surviving profile no longer holds are ended at their hub.
            for r in outcome.revoke { CentralClient.revoke(session: r.token, at: r.hub) }
            ProfileNamespace.eraseNamespace(of: removed, store: defaults)
            _ = KeychainE2eeStorage(profile: removed).erase()
            profiles = next
            applyActive(survivor)
        case .unknownProfile:
            break
        }
    }

    private func persistToken() {
        if token.isEmpty {
            // Cleared by a path that did not go through `ProfileSwitcher`: the active
            // profile is signed out here, and the person lands on the sign-in screen.
            dropLegacySlot()
            if let id = profiles.activeId {
                var next = profiles
                next.remove(id)
                next.activate(nil)
                vault.delete(id)
                ProfileNamespace.eraseNamespace(of: id, store: defaults)
                _ = KeychainE2eeStorage(profile: id).erase()
                E2eeKeyRing.shared.rebind(profile: nil)
                profiles = next
                ActiveProfileScope.id = nil
                defaults.set(next.encoded(), forKey: Keys.profiles)
                applying = true
                loadNamespace()
                applying = false
            }
            return
        }
        if let active = profiles.active {
            vault.save(token, for: active.id, hub: active.hub)
            KeychainStore.saveToken(token, hub: active.hub)
        } else {
            // The hub this address named when the value was typed; if it cannot be stored, the mirror is cleared.
            if adoptSession(token, hub: hubURL) == nil {
                applying = true
                token = ""
                applying = false
            }
        }
    }

    private func loadNamespace() {
        favorites = Set(defaults.stringArray(forKey: ns(Keys.favorites)) ?? [])
        hiddenProjects = Set(defaults.stringArray(forKey: ns(Keys.hiddenProjects)) ?? [])
        workspaceId = defaults.string(forKey: ns(Keys.workspaceId)) ?? ""
        columnRefs = defaults.stringArray(forKey: ns(Keys.columnRefs)) ?? []
    }

    func favKey(machineId: String, sessionId: String) -> String { "\(machineId)::\(sessionId)" }

    func isFavorite(machineId: String, sessionId: String) -> Bool {
        favorites.contains(favKey(machineId: machineId, sessionId: sessionId))
    }

    func toggleFavorite(machineId: String, sessionId: String) {
        let key = favKey(machineId: machineId, sessionId: sessionId)
        if favorites.contains(key) { favorites.remove(key) } else { favorites.insert(key) }
    }

    var isConfigured: Bool { !token.isEmpty && !hubURL.isEmpty }
}

/// Model, reasoning effort and permission mode for a session that does not
/// exist yet.
///
/// Every field is optional and an absent one means «как в аккаунте» — the
/// machine's own default stays in force, which is what every session did before
/// the start-time picker existed. That is why the empty pick has to DELETE the
/// field rather than carry `""`: "unpinned" must stay a state you can return to.
struct StartRunSettings: Codable, Equatable, Sendable {
    var model: String?
    var effort: EffortLevel?
    var permissionMode: PermissionMode?

    var isEmpty: Bool { model == nil && effort == nil && permissionMode == nil }
}

/// The last start-time pick, remembered per machine AND engine.
///
/// Per PAIR because neither list is portable: a Codex model id means nothing to
/// Claude, and `bypassPermissions` offered on one box is withheld on the next.
/// One global pick carried across them would silently ask for something the
/// target cannot honour — the hub then drops it, and the picker would be
/// claiming a setting the session never had.
///
/// Client-local on purpose, the same shelf `preferredAgent` sits on: the run's
/// own settings are per-RUN and die with it, and the hub has no per-user
/// preference store. Key shape matches the web's `cc-start-run::…` localStorage.
enum StartRunStore {
    static func key(machineId: String, engine: String) -> String {
        ProfileNamespace.current("cc-start-run::\(machineId)::\(engine)")
    }

    /// Tolerates anything that is not a pick: the value is free-form and a
    /// previous build may have written something else there. A start screen that
    /// throws on a stored preference is worse than one that forgets it.
    static func load(machineId: String, engine: String) -> StartRunSettings {
        guard !machineId.isEmpty,
              let data = UserDefaults.standard.data(forKey: key(machineId: machineId, engine: engine)),
              let value = try? JSONDecoder().decode(StartRunSettings.self, from: data)
        else { return StartRunSettings() }
        return value
    }

    static func save(_ value: StartRunSettings, machineId: String, engine: String) {
        guard !machineId.isEmpty else { return }
        let k = key(machineId: machineId, engine: engine)
        // The empty pick IS the default; storing it would only make the next
        // read parse something to learn nothing.
        guard !value.isEmpty, let data = try? JSONEncoder().encode(value) else {
            UserDefaults.standard.removeObject(forKey: k)
            return
        }
        UserDefaults.standard.set(data, forKey: k)
    }
}

/// Per-session composer drafts. Leaving a session (or the app dying) must not
/// eat a half-typed message — the draft persists keyed by machine::session and
/// clears itself the moment the message is actually sent.
enum DraftStore {
    static func erase(scope: String) {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("cc-draft-account::\(scope)::") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static var legacyCount: Int {
        UserDefaults.standard.dictionaryRepresentation().filter {
            $0.key.hasPrefix("cc-draft::") && ($0.value as? String)?.isEmpty == false
        }.count
    }

    static func recoverLegacy(scope: String) {
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() {
            guard key.hasPrefix("cc-draft::"), let text = value as? String, !text.isEmpty else { continue }
            let destination = String(key.dropFirst("cc-draft::".count))
            let existing = load(destination, scope: scope)
            save(destination, existing.isEmpty || existing == text ? text : existing + "\n\n" + text, scope: scope)
            UserDefaults.standard.set(text, forKey: "cc-draft-backup::" + destination)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func key(_ k: String, scope: String?) -> String {
        scope.map { "cc-draft-account::\($0)::\(k)" } ?? "cc-draft::\(k)"
    }
    /// Пустой ключ — это «место ещё не известно» (стартовый экран до описи), а
    /// не место с пустым именем. Такой слот не читается и не пишется: иначе
    /// черновики всех мест, у которых момент неизвестности случился, сложились
    /// бы в одну общую кучу под `cc-draft::`.
    static func load(_ k: String, scope: String? = nil) -> String {
        guard !k.isEmpty else { return "" }
        return UserDefaults.standard.string(forKey: key(k, scope: scope)) ?? ""
    }
    static func save(_ k: String, _ text: String, scope: String? = nil) {
        guard !k.isEmpty else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserDefaults.standard.removeObject(forKey: key(k, scope: scope))
        } else {
            UserDefaults.standard.set(text, forKey: key(k, scope: scope))
        }
    }
}
