import Foundation

/// One server the phone is signed in to: an origin plus the account on it
/// (docs/SERVER-PROFILES.md). The bearer token is NOT here — it lives in the
/// secure store under `ProfileNamespace.tokenAccount(profile:)`.
public struct ServerProfile: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    /// The hub endpoint exactly as `AppSettings.hubURL` carries it
    /// (`wss://host[:port]/mobile/ui`); identity is the origin (see `ProfileStore.sameHub`).
    public var hub: String
    /// Unknown until the first snapshot names the viewer (`ProfileStore.bind`).
    public var userId: String?
    /// What the list shows next to the host: a name or an e-mail.
    public var label: String
    /// Seconds since 1970.
    public var addedAt: Double

    public init(id: UUID = UUID(), hub: String, userId: String? = nil, label: String = "", addedAt: Double) {
        self.id = id
        self.hub = hub
        self.userId = userId
        self.label = label
        self.addedAt = addedAt
    }
}

/// The list of server profiles and which one is active. A pure value: the app
/// persists it (`encoded()` / `decode`), mutates it through these methods and
/// reacts to the result — nothing here touches the Keychain or the network.
public struct ProfileStore: Codable, Equatable, Sendable {
    public private(set) var profiles: [ServerProfile]
    public private(set) var activeId: UUID?

    public init(profiles: [ServerProfile] = [], activeId: UUID? = nil) {
        self.profiles = profiles
        // A dangling active id would point the app at nothing.
        self.activeId = profiles.contains { $0.id == activeId } ? activeId : nil
    }

    public var active: ServerProfile? { activeId.flatMap(profile(_:)) }
    public var isEmpty: Bool { profiles.isEmpty }

    public func profile(_ id: UUID) -> ServerProfile? { profiles.first { $0.id == id } }

    /// Whether two hub addresses name the same server (scheme, host, port; the path is not identity).
    public nonisolated static func sameHub(_ a: String, _ b: String) -> Bool {
        HegaiAuth.sameHub(a, b)
    }

    /// The profile of this person on this server: same hub AND same known user.
    /// A profile whose user is not known yet never matches (it is merged by `bind` later).
    public func match(hub: String, userId: String) -> ServerProfile? {
        profiles.first { $0.userId == userId && Self.sameHub($0.hub, hub) }
    }

    public struct AddResult: Equatable, Sendable {
        public let profile: ServerProfile
        /// False when the same hub + user already had a profile: its token is the one to replace.
        public let isNew: Bool
    }

    /// Adds a profile, or returns the existing one for the same hub + user.
    /// Does not change the active profile — `activate` is a separate step.
    @discardableResult
    public mutating func add(hub: String, userId: String? = nil, label: String = "",
                             id: UUID = UUID(), now: Date = Date()) -> AddResult {
        if let userId, let existing = match(hub: hub, userId: userId) {
            if !label.isEmpty, let index = profiles.firstIndex(of: existing) { profiles[index].label = label }
            return AddResult(profile: profile(existing.id) ?? existing, isNew: false)
        }
        let created = ServerProfile(id: id, hub: hub, userId: userId, label: label,
                                    addedAt: now.timeIntervalSince1970)
        profiles.append(created)
        return AddResult(profile: created, isNew: true)
    }

    @discardableResult
    public mutating func activate(_ id: UUID?) -> Bool {
        guard let id else { activeId = nil; return true }
        guard profiles.contains(where: { $0.id == id }) else { return false }
        activeId = id
        return true
    }

    /// Removes a profile. When it was the active one the most recently added
    /// remaining profile becomes active (nil when none is left). Returns the
    /// new active id.
    @discardableResult
    public mutating func remove(_ id: UUID) -> UUID? {
        let wasActive = activeId == id
        profiles.removeAll { $0.id == id }
        if wasActive { activeId = profiles.max { $0.addedAt < $1.addedAt }?.id }
        return activeId
    }

    public enum BindResult: Equatable, Sendable {
        case bound
        /// Another profile already held this hub + user: `removed` was folded into
        /// `survivor` (the older one keeps its id, and with it its namespace).
        case merged(survivor: UUID, removed: UUID)
        // (`survivor` is the older of the two, whichever of them was being bound.)
        case unknownProfile
    }

    /// The first snapshot named the viewer of profile `id`.
    public mutating func bind(_ id: UUID, userId: String, label: String) -> BindResult {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return .unknownProfile }
        let hub = profiles[index].hub
        if let other = profiles.first(where: { $0.id != id && $0.userId == userId && Self.sameHub($0.hub, hub) }) {
            // Same hub + same user = the same profile. The OLDER one survives (it owns
            // the namespace with the person's data); only the younger one's namespace
            // is dropped. Which token stays is the caller's call (`ProfileMerge`).
            let me = profiles[index]
            let (survivor, removed) = me.addedAt < other.addedAt ? (me, other) : (other, me)
            profiles.removeAll { $0.id == removed.id }
            if let i = profiles.firstIndex(where: { $0.id == survivor.id }) {
                profiles[i].userId = userId
                if !label.isEmpty { profiles[i].label = label }
            }
            if activeId == removed.id { activeId = survivor.id }
            return .merged(survivor: survivor.id, removed: removed.id)
        }
        profiles[index].userId = userId
        if !label.isEmpty { profiles[index].label = label }
        return .bound
    }

    public mutating func rename(_ id: UUID, label: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].label = label
    }

    /// First launch of the version with profiles: the single `(hub, token)` becomes
    /// profile #1 and is active. No token (signed out) = nothing to migrate.
    public nonisolated static func migrating(legacyHub: String, hasLegacyToken: Bool,
                                             id: UUID = UUID(), now: Date = Date()) -> ProfileStore {
        guard hasLegacyToken, !legacyHub.isEmpty else { return ProfileStore() }
        var store = ProfileStore()
        let added = store.add(hub: legacyHub, id: id, now: now)
        store.activate(added.profile.id)
        return store
    }

    /// UserDefaults key of the persisted list (read by code that runs before `AppSettings` exists).
    public static let defaultsKey = "serverProfiles.v1"

    /// The persisted store, or nil when nothing (valid) is saved yet.
    public nonisolated static func persisted(in store: KeyValueStoring) -> ProfileStore? {
        decode(store.object(forKey: defaultsKey) as? Data)
    }

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    /// Tolerant: anything that is not a store reads as nil (the caller migrates instead).
    public nonisolated static func decode(_ data: Data?) -> ProfileStore? {
        guard let data, let value = try? JSONDecoder().decode(ProfileStore.self, from: data) else { return nil }
        return ProfileStore(profiles: value.profiles, activeId: value.activeId)
    }
}

/// Which account's namespace the app's key-value storage is in now. Set by the
/// app when the active profile changes; read by the places that cannot reach
/// `AppSettings` (a `@State` initializer, a static store).
public enum ActiveProfileScope {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var value: UUID?
    }
    private static let box = Box()

    public static var id: UUID? {
        get { box.lock.lock(); defer { box.lock.unlock() }; return box.value }
        set { box.lock.lock(); defer { box.lock.unlock() }; box.value = newValue }
    }
}

/// Where per-profile data lives. Prefixing the profile id on the existing key
/// swaps namespaces on a switch instead of wiping (docs/SERVER-PROFILES.md).
/// With no active profile (signed out) the key is the plain legacy one.
public enum ProfileNamespace {
    public nonisolated static func key(_ base: String, profile: UUID?) -> String {
        guard let profile else { return base }
        return prefix(profile: profile) + base
    }

    public nonisolated static func prefix(profile: UUID) -> String {
        "profile.\(profile.uuidString.lowercased())."
    }

    /// `base` in the namespace of the profile that is active right now.
    public nonisolated static func current(_ base: String) -> String { key(base, profile: ActiveProfileScope.id) }

    /// Keychain account of a profile's token. Never shared between profiles.
    public nonisolated static func tokenAccount(profile: UUID) -> String {
        "hub-token." + profile.uuidString.lowercased()
    }

    /// A token is stored WITH the hub that issued it in one item, so no crash between
    /// two writes can pair a bearer with another hub's address (same shape as `KeychainStore.saveToken`).
    public nonisolated static func encodeToken(hub: String, token: String) -> String { "\(hub)\n\(token)" }

    /// The token of `hub`, or nil when the item names another hub (a bearer is never sent elsewhere).
    public nonisolated static func decodeToken(_ raw: String, hub: String) -> String? {
        guard !raw.isEmpty, let split = raw.firstIndex(of: "\n") else { return nil }
        let origin = String(raw[..<split])
        let token = String(raw[raw.index(after: split)...])
        return ProfileStore.sameHub(origin, hub) && !token.isEmpty ? token : nil
    }

    /// Account data that lived under plain keys before profiles. Copied (not moved) into the
    /// first profile's namespace, once; a namespaced value already there is never overwritten.
    public static let migratedFlag = "serverProfiles.legacyKeysMigrated"
    public static let singleKeys = ["favorites", "hiddenProjects", "workspaceId", "columnRefs", "cc-project", "tg-signed-in"]
    public static let keyPrefixes = ["cc-start-run::"]

    public static func migrateLegacyKeys(into profile: UUID, store: KeyValueStoring) {
        guard store.object(forKey: migratedFlag) == nil else { return }
        var keys = singleKeys
        for existing in store.allKeys() where keyPrefixes.contains(where: { existing.hasPrefix($0) }) { keys.append(existing) }
        for base in keys {
            let target = key(base, profile: profile)
            guard store.object(forKey: target) == nil, let value = store.object(forKey: base) else { continue }
            store.set(value, forKey: target)
        }
        store.set(true, forKey: migratedFlag)
    }

    /// Drops everything a profile kept in its namespace (forgetting the profile).
    public static func eraseNamespace(of profile: UUID, store: KeyValueStoring) {
        let p = prefix(profile: profile)
        for key in store.allKeys() where key.hasPrefix(p) { store.removeObject(forKey: key) }
    }
}

/// The slice of `UserDefaults` the namespace helpers need, so they are testable without it.
public protocol KeyValueStoring {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
    func allKeys() -> [String]
}

extension UserDefaults: KeyValueStoring {
    public func allKeys() -> [String] { Array(dictionaryRepresentation().keys) }
}

public final class InMemoryKeyValueStore: KeyValueStoring {
    public var values: [String: Any] = [:]
    public init() {}
    public func object(forKey key: String) -> Any? { values[key] }
    public func set(_ value: Any?, forKey key: String) { values[key] = value }
    public func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    public func allKeys() -> [String] { Array(values.keys) }
}

/// Secure storage of profile tokens, keyed by profile id.
public protocol ProfileTokenVault {
    /// The token stored for `profile` IF it was issued by `hub`.
    func token(for profile: UUID, hub: String) -> String?
    @discardableResult func save(_ token: String, for profile: UUID, hub: String) -> Bool
    /// True when nothing is stored for the profile afterwards.
    @discardableResult func delete(_ profile: UUID) -> Bool
}

public struct KeychainProfileVault: ProfileTokenVault {
    public init() {}
    public func token(for profile: UUID, hub: String) -> String? {
        KeychainStore.load(account: ProfileNamespace.tokenAccount(profile: profile))
            .flatMap { ProfileNamespace.decodeToken($0, hub: hub) }
    }
    public func save(_ token: String, for profile: UUID, hub: String) -> Bool {
        KeychainStore.save(ProfileNamespace.encodeToken(hub: hub, token: token),
                           account: ProfileNamespace.tokenAccount(profile: profile))
    }
    public func delete(_ profile: UUID) -> Bool {
        KeychainStore.delete(account: ProfileNamespace.tokenAccount(profile: profile))
    }
}

public final class InMemoryProfileVault: ProfileTokenVault {
    private var items: [UUID: String] = [:]
    public init() {}
    public func token(for profile: UUID, hub: String) -> String? {
        items[profile].flatMap { ProfileNamespace.decodeToken($0, hub: hub) }
    }
    public func save(_ token: String, for profile: UUID, hub: String) -> Bool {
        items[profile] = ProfileNamespace.encodeToken(hub: hub, token: token); return true
    }
    public func delete(_ profile: UUID) -> Bool { items.removeValue(forKey: profile); return true }
}
