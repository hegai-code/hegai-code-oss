import Foundation

// The pure halves of the guards around server profiles (docs/SERVER-PROFILES.md).
// The invariant behind all of them: a profile's credential - its session token, a push
// action token, a Live Activity token - is only ever sent to the hub that issued it.

// MARK: - Migration of the single (hub, token)

/// What the legacy single-slot Keychain item said.
public enum LegacyTokenRead: Equatable, Sendable {
    case token(String)
    /// Nothing stored for this hub: a signed-out phone.
    case none
    /// The Keychain could not be read (locked before first unlock): NOT the same as signed out.
    case failed

    /// `<hub>\n<token>`, or a bare token from before the hub binding (taken as `hub`'s).
    public nonisolated static func parse(_ raw: String, hub: String) -> LegacyTokenRead {
        guard !raw.isEmpty else { return .none }
        guard let split = raw.firstIndex(of: "\n") else { return .token(raw) }
        let origin = String(raw[..<split])
        let token = String(raw[raw.index(after: split)...])
        return HegaiAuth.sameHub(origin, hub) && !token.isEmpty ? .token(token) : .none
    }
}

public enum ProfileMigration {
    public enum Outcome: Equatable, Sendable {
        /// The token is in the vault under profile #1 (read back); the legacy slot may now be rewritten.
        case migrated(ProfileStore)
        /// Nothing to migrate: signed out.
        case signedOut
        /// The legacy token could not be read, or not be saved into the profile: nothing is
        /// persisted and the legacy slot stays exactly as it is, so the next launch tries again.
        case deferred
    }

    public nonisolated static func run(legacyHub: String, legacy: LegacyTokenRead, vault: ProfileTokenVault,
                                       id: UUID = UUID(), now: Date = Date()) -> Outcome {
        switch legacy {
        case .failed:
            return .deferred
        case .none:
            return .signedOut
        case .token(let token):
            let store = ProfileStore.migrating(legacyHub: legacyHub, hasLegacyToken: true, id: id, now: now)
            guard let first = store.active else { return .signedOut }
            guard vault.save(token, for: first.id, hub: first.hub),
                  vault.token(for: first.id, hub: first.hub) == token else {
                vault.delete(first.id)
                return .deferred
            }
            return .migrated(store)
        }
    }
}

// MARK: - Folding two profiles of one person

public enum ProfileMerge {
    public struct Outcome: Equatable, Sendable {
        public var result: ProfileStore.BindResult
        /// Sessions that are superseded by the surviving one: end them at their hub.
        public var revoke: [Revocation]
        /// A token could not be moved: the store is left untouched, nothing is revoked.
        public var failed: Bool
    }
    public struct Revocation: Equatable, Sendable {
        public let hub: String
        public let token: String
    }

    /// The first snapshot named the viewer of profile `id`, whose live session is `liveToken`.
    /// The OLDER profile survives and ends up holding `liveToken` (the one just proven good);
    /// any other session either profile held is returned in `revoke` so it does not live on
    /// at the hub with nobody holding it. The younger profile's token is deleted from the vault.
    public nonisolated static func bind(_ store: inout ProfileStore, id: UUID, userId: String, label: String,
                                        liveToken: String, vault: ProfileTokenVault) -> Outcome {
        var next = store
        let result = next.bind(id, userId: userId, label: label)
        guard case let .merged(survivor, removed) = result else {
            store = next
            return Outcome(result: result, revoke: [], failed: false)
        }
        guard let survivorProfile = next.profile(survivor), let removedProfile = store.profile(removed) else {
            return Outcome(result: result, revoke: [], failed: true)
        }
        var revoke: [Revocation] = []
        // The live token is the active profile's; the other one's old token is the superseded one.
        if survivor != id {
            // Active is the younger one: its token moves to the survivor first (and is verified).
            let oldSurvivor = vault.token(for: survivor, hub: survivorProfile.hub)
            guard !liveToken.isEmpty,
                  vault.save(liveToken, for: survivor, hub: survivorProfile.hub),
                  vault.token(for: survivor, hub: survivorProfile.hub) == liveToken else {
                if let oldSurvivor { vault.save(oldSurvivor, for: survivor, hub: survivorProfile.hub) }
                return Outcome(result: result, revoke: [], failed: true)
            }
            if let oldSurvivor, oldSurvivor != liveToken { revoke.append(Revocation(hub: survivorProfile.hub, token: oldSurvivor)) }
        } else if let oldRemoved = vault.token(for: removed, hub: removedProfile.hub), oldRemoved != liveToken {
            revoke.append(Revocation(hub: removedProfile.hub, token: oldRemoved))
        }
        vault.delete(removed)
        store = next
        return Outcome(result: result, revoke: revoke, failed: false)
    }
}

// MARK: - Which hub a push action may go to

/// Per-device push bookkeeping that must outlive `AppSettings` (a notification action can
/// launch the app in the background with no UI).
public enum ProfilePushState {
    static let owedKey = "serverProfiles.pushUnregisterOwed"
    static let sinceKey = "serverProfiles.activeSince"

    /// Hubs that may still be pushing to this phone because their `unregister_push` did not get out.
    public nonisolated static func owedHubs(_ store: KeyValueStoring) -> [String] {
        (store.object(forKey: owedKey) as? [String]) ?? []
    }
    public nonisolated static func addOwed(hub: String, _ store: KeyValueStoring) {
        var hubs = owedHubs(store)
        if !hubs.contains(where: { HegaiAuth.sameHub($0, hub) }) { hubs.append(hub) }
        store.set(hubs, forKey: owedKey)
    }
    /// Registering with `hub` again makes its debt moot (the hub pushes to this phone on purpose).
    public nonisolated static func clearOwed(ifHub hub: String, _ store: KeyValueStoring) {
        let hubs = owedHubs(store).filter { !HegaiAuth.sameHub($0, hub) }
        if hubs.isEmpty { store.removeObject(forKey: owedKey) } else { store.set(hubs, forKey: owedKey) }
    }
    /// When the current active profile became active (seconds since 1970); absent = since forever.
    public nonisolated static func markActivated(now: Date = Date(), _ store: KeyValueStoring) {
        store.set(now.timeIntervalSince1970, forKey: sinceKey)
    }
    public nonisolated static func activeSince(_ store: KeyValueStoring) -> Date {
        (store.object(forKey: sinceKey) as? Double).map { Date(timeIntervalSince1970: $0) } ?? .distantPast
    }
}

/// The hub a notification action (Allow / Deny / Reply) is answered at. The action token of a
/// push is a credential of the hub that sent the push - the hub the app points at NOW may be
/// another one, so it is not simply taken.
public enum PushActionRoute: Equatable, Sendable {
    case send(hub: String)
    /// Cannot tell which hub sent it: answer nothing, open the app instead.
    case openApp

    public nonisolated static func decide(payloadHub: String?, deliveredAt: Date, knownHubs: [String],
                                          activeHub: String?, activeSince: Date, unregisterOwed: Bool) -> PushActionRoute {
        // A push that names its hub goes to that hub - if it is one of ours (a name is not trusted by itself).
        if let payloadHub, !payloadHub.isEmpty {
            if let known = knownHubs.first(where: { HegaiAuth.sameHub($0, payloadHub) }) { return .send(hub: known) }
            return .openApp
        }
        guard let activeHub, !activeHub.isEmpty else { return .openApp }
        // Delivered before the active profile became active: it came from the hub we left.
        if deliveredAt < activeSince { return .openApp }
        // A hub we left may still be pushing (its unregister did not get out): after the
        // switch a push without a hub name could be from either.
        if unregisterOwed { return .openApp }
        return .send(hub: activeHub)
    }
}

// MARK: - Live Activity sign-outs owed to a hub

/// Live Activity tokens whose «signout» a hub did not confirm, KEPT WITH THE HUB that issued
/// them: a retry goes only to that hub (the old global list was retried with whatever session
/// came next, i.e. possibly on another hub).
public struct LiveActivitySignoutQueue: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var hub: String
        public var tokens: [String]
    }
    public private(set) var entries: [Entry] = []
    /// The hub rejects a signout with more tokens than this.
    public static let cap = 32
    static let defaultsKey = "liveActivityPendingSignout.v2"
    /// The pre-hub list: its tokens cannot be attributed to a hub, so they are dropped, never retried.
    static let legacyKey = "liveActivityPendingSignout"

    public init() {}

    public func tokens(for hub: String) -> [String] {
        entries.first { HegaiAuth.sameHub($0.hub, hub) }?.tokens ?? []
    }

    public mutating func add(_ tokens: [String], hub: String) {
        guard !tokens.isEmpty else { return }
        if let i = entries.firstIndex(where: { HegaiAuth.sameHub($0.hub, hub) }) {
            var merged = entries[i].tokens
            for t in tokens where !merged.contains(t) { merged.append(t) }
            entries[i].tokens = Array(merged.suffix(Self.cap))
        } else {
            entries.append(Entry(hub: hub, tokens: Array(tokens.suffix(Self.cap))))
        }
    }

    /// The hub confirmed `sent`: they are no longer owed.
    public mutating func confirm(_ sent: [String], hub: String) {
        guard let i = entries.firstIndex(where: { HegaiAuth.sameHub($0.hub, hub) }) else { return }
        entries[i].tokens.removeAll { sent.contains($0) }
        if entries[i].tokens.isEmpty { entries.remove(at: i) }
    }

    public nonisolated static func load(_ store: KeyValueStoring) -> LiveActivitySignoutQueue {
        store.removeObject(forKey: legacyKey)
        guard let data = store.object(forKey: defaultsKey) as? Data,
              let queue = try? JSONDecoder().decode(LiveActivitySignoutQueue.self, from: data) else { return LiveActivitySignoutQueue() }
        return queue
    }

    public func save(_ store: KeyValueStoring) {
        if entries.isEmpty { store.removeObject(forKey: Self.defaultsKey) }
        else if let data = try? JSONEncoder().encode(self) { store.set(data, forKey: Self.defaultsKey) }
    }
}
