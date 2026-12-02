import XCTest
@testable import CCRemoteKit

/// Several servers in the app (docs/SERVER-PROFILES.md): the pure model — add,
/// dedupe, activate, remove, bind, migrate — and the namespace helpers.
final class ProfileStoreTests: XCTestCase {
    private let hubA = "wss://code.acme.test/mobile/ui"
    private let hubB = "wss://code.acme.io/mobile/ui"
    private func date(_ n: Double) -> Date { Date(timeIntervalSince1970: n) }

    func testAddAppendsAndDoesNotActivate() {
        var store = ProfileStore()
        let added = store.add(hub: hubA, label: "a@x.io", now: date(1))
        XCTAssertTrue(added.isNew)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertNil(store.activeId)
        XCTAssertTrue(store.activate(added.profile.id))
        XCTAssertEqual(store.active?.hub, hubA)
    }

    func testSameHubAndSameUserIsTheSameProfile() {
        var store = ProfileStore()
        let first = store.add(hub: hubA, userId: "u1", label: "old", now: date(1))
        // The path is not identity: `/ui` and `/mobile/ui` are one server.
        let again = store.add(hub: "wss://code.acme.test/ui", userId: "u1", label: "new", now: date(2))
        XCTAssertFalse(again.isNew)
        XCTAssertEqual(again.profile.id, first.profile.id)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(store.profiles[0].label, "new")
    }

    func testSameHubAnotherUserIsAnotherProfile() {
        var store = ProfileStore()
        store.add(hub: hubA, userId: "u1", now: date(1))
        let other = store.add(hub: hubA, userId: "u2", now: date(2))
        XCTAssertTrue(other.isNew)
        XCTAssertEqual(store.profiles.count, 2)
    }

    func testSameUserOnAnotherHubIsAnotherProfile() {
        var store = ProfileStore()
        store.add(hub: hubA, userId: "u1", now: date(1))
        XCTAssertTrue(store.add(hub: hubB, userId: "u1", now: date(2)).isNew)
    }

    func testUnknownUserNeverMatches() {
        var store = ProfileStore()
        store.add(hub: hubA, now: date(1))
        XCTAssertTrue(store.add(hub: hubA, now: date(2)).isNew)
        XCTAssertNil(store.match(hub: hubA, userId: "u1"))
    }

    func testActivateUnknownIdIsRefused() {
        var store = ProfileStore()
        let a = store.add(hub: hubA, now: date(1)).profile
        store.activate(a.id)
        XCTAssertFalse(store.activate(UUID()))
        XCTAssertEqual(store.activeId, a.id)
        XCTAssertTrue(store.activate(nil))
        XCTAssertNil(store.activeId)
    }

    func testRemoveActiveFallsBackToMostRecentlyAdded() {
        var store = ProfileStore()
        let a = store.add(hub: hubA, now: date(1)).profile
        let b = store.add(hub: hubB, now: date(5)).profile
        let c = store.add(hub: "wss://third.example/mobile/ui", now: date(3)).profile
        store.activate(a.id)
        XCTAssertEqual(store.remove(a.id), b.id)
        XCTAssertEqual(store.activeId, b.id)
        // Removing one that is not active leaves the active one alone.
        store.remove(c.id)
        XCTAssertEqual(store.activeId, b.id)
        XCTAssertEqual(store.profiles.map(\.id), [b.id])
    }

    func testRemovingTheLastProfileLeavesNothingActive() {
        var store = ProfileStore()
        let a = store.add(hub: hubA, now: date(1)).profile
        store.activate(a.id)
        XCTAssertNil(store.remove(a.id))
        XCTAssertTrue(store.isEmpty)
        XCTAssertNil(store.active)
    }

    func testBindRecordsUserAndLabel() {
        var store = ProfileStore()
        let a = store.add(hub: hubA, now: date(1)).profile
        XCTAssertEqual(store.bind(a.id, userId: "u1", label: "Olya"), .bound)
        XCTAssertEqual(store.profile(a.id)?.userId, "u1")
        XCTAssertEqual(store.profile(a.id)?.label, "Olya")
        XCTAssertEqual(store.bind(UUID(), userId: "u2", label: ""), .unknownProfile)
    }

    func testBindFoldsADuplicateIntoTheOlderProfile() {
        var store = ProfileStore()
        let older = store.add(hub: hubA, userId: "u1", label: "Olya", now: date(1)).profile
        let newer = store.add(hub: hubA, now: date(9)).profile   // a second sign-in, user not known yet
        store.activate(newer.id)
        XCTAssertEqual(store.bind(newer.id, userId: "u1", label: "Olya O."),
                       .merged(survivor: older.id, removed: newer.id))
        XCTAssertEqual(store.profiles.map(\.id), [older.id])
        // The survivor keeps its id (and with it its namespace) and becomes the active one.
        XCTAssertEqual(store.activeId, older.id)
        XCTAssertEqual(store.profiles[0].label, "Olya O.")
    }

    func testBindDoesNotFoldAcrossHubs() {
        var store = ProfileStore()
        store.add(hub: hubA, userId: "u1", now: date(1))
        let b = store.add(hub: hubB, now: date(2)).profile
        XCTAssertEqual(store.bind(b.id, userId: "u1", label: ""), .bound)
        XCTAssertEqual(store.profiles.count, 2)
    }

    func testMigrationTurnsTheSingleSignInIntoProfileOne() {
        let id = UUID()
        let store = ProfileStore.migrating(legacyHub: hubA, hasLegacyToken: true, id: id, now: date(7))
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(store.active?.id, id)
        XCTAssertEqual(store.active?.hub, hubA)
        XCTAssertNil(store.active?.userId)
    }

    func testMigrationOfASignedOutInstallIsEmpty() {
        XCTAssertTrue(ProfileStore.migrating(legacyHub: hubA, hasLegacyToken: false).isEmpty)
        XCTAssertTrue(ProfileStore.migrating(legacyHub: "", hasLegacyToken: true).isEmpty)
    }

    func testEncodingRoundTripsAndGarbageReadsAsNil() {
        var store = ProfileStore()
        let a = store.add(hub: hubA, userId: "u1", label: "Olya", now: date(1)).profile
        store.add(hub: hubB, now: date(2))
        store.activate(a.id)
        XCTAssertEqual(ProfileStore.decode(store.encoded()), store)
        XCTAssertNil(ProfileStore.decode(nil))
        XCTAssertNil(ProfileStore.decode(Data("not json".utf8)))
    }

    func testDanglingActiveIdIsDropped() {
        let a = ServerProfile(hub: hubA, addedAt: 1)
        XCTAssertNil(ProfileStore(profiles: [a], activeId: UUID()).activeId)
        XCTAssertEqual(ProfileStore(profiles: [a], activeId: a.id).activeId, a.id)
    }
}

final class ProfileNamespaceTests: XCTestCase {
    private let a = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let b = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    func testKeysArePrefixedByProfileAndPlainWithoutOne() {
        XCTAssertEqual(ProfileNamespace.key("favorites", profile: nil), "favorites")
        XCTAssertEqual(ProfileNamespace.key("favorites", profile: a),
                       "profile.11111111-1111-1111-1111-111111111111.favorites")
        XCTAssertNotEqual(ProfileNamespace.key("favorites", profile: a), ProfileNamespace.key("favorites", profile: b))
    }

    func testCurrentFollowsTheActiveScope() {
        ActiveProfileScope.id = a
        defer { ActiveProfileScope.id = nil }
        XCTAssertEqual(ProfileNamespace.current("cc-project"), ProfileNamespace.key("cc-project", profile: a))
        ActiveProfileScope.id = nil
        XCTAssertEqual(ProfileNamespace.current("cc-project"), "cc-project")
    }

    func testTokenAccountIsPerProfile() {
        XCTAssertNotEqual(ProfileNamespace.tokenAccount(profile: a), ProfileNamespace.tokenAccount(profile: b))
        XCTAssertNotEqual(ProfileNamespace.tokenAccount(profile: a), KeychainStore.tokenAccount)
    }

    func testTokenIsBoundToItsHub() {
        let raw = ProfileNamespace.encodeToken(hub: "wss://code.acme.test/mobile/ui", token: "tok")
        XCTAssertEqual(ProfileNamespace.decodeToken(raw, hub: "wss://code.acme.test/mobile/ui"), "tok")
        XCTAssertNil(ProfileNamespace.decodeToken(raw, hub: "wss://evil.example/mobile/ui"))
        XCTAssertNil(ProfileNamespace.decodeToken("bare-token", hub: "wss://code.acme.test/mobile/ui"))
        XCTAssertNil(ProfileNamespace.decodeToken("", hub: "wss://code.acme.test/mobile/ui"))
    }

    func testVaultKeepsOneTokenPerProfileAndNeverCrossesHubs() {
        let vault = InMemoryProfileVault()
        vault.save("ta", for: a, hub: "wss://one.example/mobile/ui")
        vault.save("tb", for: b, hub: "wss://two.example/mobile/ui")
        XCTAssertEqual(vault.token(for: a, hub: "wss://one.example/mobile/ui"), "ta")
        XCTAssertEqual(vault.token(for: b, hub: "wss://two.example/mobile/ui"), "tb")
        XCTAssertNil(vault.token(for: a, hub: "wss://two.example/mobile/ui"))
        vault.delete(a)
        XCTAssertNil(vault.token(for: a, hub: "wss://one.example/mobile/ui"))
        XCTAssertEqual(vault.token(for: b, hub: "wss://two.example/mobile/ui"), "tb")
    }

    func testLegacyKeysAreCopiedIntoProfileOneOnce() {
        let store = InMemoryKeyValueStore()
        store.set(["m::s"], forKey: "favorites")
        store.set("ws-1", forKey: "workspaceId")
        store.set("blob", forKey: "cc-start-run::m1::claude")
        store.set("keep", forKey: "themePreference")
        ProfileNamespace.migrateLegacyKeys(into: a, store: store)
        XCTAssertEqual(store.values[ProfileNamespace.key("favorites", profile: a)] as? [String], ["m::s"])
        XCTAssertEqual(store.values[ProfileNamespace.key("workspaceId", profile: a)] as? String, "ws-1")
        XCTAssertEqual(store.values[ProfileNamespace.key("cc-start-run::m1::claude", profile: a)] as? String, "blob")
        // Device-wide settings are not account data.
        XCTAssertNil(store.values[ProfileNamespace.key("themePreference", profile: a)])
        // The plain keys stay (a rollback still finds them).
        XCTAssertNotNil(store.values["favorites"])

        // Once: a second profile does not inherit them, and a later change is not overwritten.
        store.set("ws-2", forKey: "workspaceId")
        ProfileNamespace.migrateLegacyKeys(into: b, store: store)
        XCTAssertNil(store.values[ProfileNamespace.key("favorites", profile: b)])
        XCTAssertEqual(store.values[ProfileNamespace.key("workspaceId", profile: a)] as? String, "ws-1")
    }

    func testAnAlreadyNamespacedValueIsNotOverwrittenByMigration() {
        let store = InMemoryKeyValueStore()
        store.set("old", forKey: "workspaceId")
        store.set("mine", forKey: ProfileNamespace.key("workspaceId", profile: a))
        ProfileNamespace.migrateLegacyKeys(into: a, store: store)
        XCTAssertEqual(store.values[ProfileNamespace.key("workspaceId", profile: a)] as? String, "mine")
    }

    func testSwitchingNamespacesDoesNotMixOrLoseData() {
        let store = InMemoryKeyValueStore()
        store.set("draft-a", forKey: ProfileNamespace.key("workspaceId", profile: a))
        store.set("draft-b", forKey: ProfileNamespace.key("workspaceId", profile: b))
        XCTAssertEqual(store.values[ProfileNamespace.key("workspaceId", profile: a)] as? String, "draft-a")
        XCTAssertEqual(store.values[ProfileNamespace.key("workspaceId", profile: b)] as? String, "draft-b")
    }

    func testEraseNamespaceTouchesOnlyThatProfile() {
        let store = InMemoryKeyValueStore()
        store.set("1", forKey: ProfileNamespace.key("favorites", profile: a))
        store.set("2", forKey: ProfileNamespace.key("workspaceId", profile: a))
        store.set("3", forKey: ProfileNamespace.key("favorites", profile: b))
        store.set("4", forKey: "themePreference")
        ProfileNamespace.eraseNamespace(of: a, store: store)
        XCTAssertEqual(Set(store.values.keys),
                       [ProfileNamespace.key("favorites", profile: b), "themePreference"])
    }
}

// MARK: - Review fixes (feat/server-profiles): credentials never reach another hub

private final class FailingVault: ProfileTokenVault {
    var failSave = false
    var failRead = false
    let inner = InMemoryProfileVault()
    func token(for profile: UUID, hub: String) -> String? { failRead ? nil : inner.token(for: profile, hub: hub) }
    func save(_ token: String, for profile: UUID, hub: String) -> Bool {
        failSave ? false : inner.save(token, for: profile, hub: hub)
    }
    func delete(_ profile: UUID) -> Bool { inner.delete(profile) }
}

final class ProfileMigrationTests: XCTestCase {
    private let hub = "wss://code.acme.test/mobile/ui"

    func testUnreadableKeychainDefersInsteadOfReadingAsSignedOut() {
        let vault = InMemoryProfileVault()
        XCTAssertEqual(ProfileMigration.run(legacyHub: hub, legacy: .failed, vault: vault), .deferred)
    }

    func testFailedSaveDefersAndLeavesNothingInTheVault() {
        let vault = FailingVault()
        vault.failSave = true
        let id = UUID()
        XCTAssertEqual(ProfileMigration.run(legacyHub: hub, legacy: .token("tok"), vault: vault, id: id), .deferred)
        XCTAssertNil(vault.inner.token(for: id, hub: hub))
    }

    func testSaveThatDoesNotReadBackDefers() {
        let vault = FailingVault()
        vault.failRead = true
        XCTAssertEqual(ProfileMigration.run(legacyHub: hub, legacy: .token("tok"), vault: vault), .deferred)
    }

    func testSuccessStoresTheTokenUnderProfileOne() {
        let vault = InMemoryProfileVault()
        let id = UUID()
        guard case .migrated(let store) = ProfileMigration.run(legacyHub: hub, legacy: .token("tok"), vault: vault, id: id) else {
            return XCTFail("expected a migration")
        }
        XCTAssertEqual(store.activeId, id)
        XCTAssertEqual(vault.token(for: id, hub: hub), "tok")
    }

    func testNoLegacySessionIsSignedOut() {
        XCTAssertEqual(ProfileMigration.run(legacyHub: hub, legacy: .none, vault: InMemoryProfileVault()), .signedOut)
    }

    func testLegacySlotParsing() {
        XCTAssertEqual(LegacyTokenRead.parse("\(hub)\ntok", hub: hub), .token("tok"))
        XCTAssertEqual(LegacyTokenRead.parse("bare", hub: hub), .token("bare"))
        XCTAssertEqual(LegacyTokenRead.parse("wss://other.example/mobile/ui\ntok", hub: hub), .none)
        XCTAssertEqual(LegacyTokenRead.parse("", hub: hub), .none)
    }
}

final class ProfileMergeTests: XCTestCase {
    private let hub = "wss://code.acme.test/mobile/ui"
    private func date(_ n: Double) -> Date { Date(timeIntervalSince1970: n) }

    func testOlderProfileSurvivesWhicheverOneIsBeingBound() {
        // The ACTIVE (bound) profile is the older one: it survives, the younger row goes.
        var store = ProfileStore()
        let older = store.add(hub: hub, now: date(1)).profile
        let younger = store.add(hub: hub, userId: "u1", now: date(9)).profile
        store.activate(older.id)
        XCTAssertEqual(store.bind(older.id, userId: "u1", label: "Olya"),
                       .merged(survivor: older.id, removed: younger.id))
        XCTAssertEqual(store.profiles.map(\.id), [older.id])
        XCTAssertEqual(store.activeId, older.id)
        XCTAssertEqual(store.profiles[0].userId, "u1")
    }

    func testYoungerActiveIsFoldedIntoOlderAndItsTokenWins() {
        let vault = InMemoryProfileVault()
        var store = ProfileStore()
        let older = store.add(hub: hub, userId: "u1", now: date(1)).profile
        let younger = store.add(hub: hub, now: date(9)).profile
        store.activate(younger.id)
        vault.save("old-token", for: older.id, hub: hub)
        vault.save("live-token", for: younger.id, hub: hub)

        let out = ProfileMerge.bind(&store, id: younger.id, userId: "u1", label: "Olya", liveToken: "live-token", vault: vault)
        XCTAssertFalse(out.failed)
        XCTAssertEqual(out.result, .merged(survivor: older.id, removed: younger.id))
        XCTAssertEqual(vault.token(for: older.id, hub: hub), "live-token")
        XCTAssertNil(vault.token(for: younger.id, hub: hub))
        // The survivor's previous session is ended at its hub, not overwritten and forgotten.
        XCTAssertEqual(out.revoke, [.init(hub: hub, token: "old-token")])
    }

    func testOlderActiveRevokesTheYoungerRowsSession() {
        let vault = InMemoryProfileVault()
        var store = ProfileStore()
        let older = store.add(hub: hub, now: date(1)).profile
        let younger = store.add(hub: hub, userId: "u1", now: date(9)).profile
        store.activate(older.id)
        vault.save("live", for: older.id, hub: hub)
        vault.save("other", for: younger.id, hub: hub)
        let out = ProfileMerge.bind(&store, id: older.id, userId: "u1", label: "", liveToken: "live", vault: vault)
        XCTAssertEqual(out.revoke, [.init(hub: hub, token: "other")])
        XCTAssertEqual(vault.token(for: older.id, hub: hub), "live")
        XCTAssertNil(vault.token(for: younger.id, hub: hub))
    }

    func testSameSessionOnBothRowsIsNotRevoked() {
        let vault = InMemoryProfileVault()
        var store = ProfileStore()
        let older = store.add(hub: hub, userId: "u1", now: date(1)).profile
        let younger = store.add(hub: hub, now: date(9)).profile
        store.activate(younger.id)
        vault.save("same", for: older.id, hub: hub)
        vault.save("same", for: younger.id, hub: hub)
        let out = ProfileMerge.bind(&store, id: younger.id, userId: "u1", label: "", liveToken: "same", vault: vault)
        XCTAssertTrue(out.revoke.isEmpty)
    }

    func testFailedTokenMoveLeavesTheStoreAndTheOldTokenAlone() {
        let vault = FailingVault()
        var store = ProfileStore()
        let older = store.add(hub: hub, userId: "u1", now: date(1)).profile
        let younger = store.add(hub: hub, now: date(9)).profile
        store.activate(younger.id)
        vault.inner.save("old-token", for: older.id, hub: hub)
        vault.failSave = true
        let before = store
        let out = ProfileMerge.bind(&store, id: younger.id, userId: "u1", label: "", liveToken: "live", vault: vault)
        XCTAssertTrue(out.failed)
        XCTAssertTrue(out.revoke.isEmpty)
        XCTAssertEqual(store, before)
        XCTAssertEqual(vault.inner.token(for: older.id, hub: hub), "old-token")
    }

    func testPlainBindChangesNothingInTheVault() {
        let vault = InMemoryProfileVault()
        var store = ProfileStore()
        let a = store.add(hub: hub, now: date(1)).profile
        vault.save("t", for: a.id, hub: hub)
        let out = ProfileMerge.bind(&store, id: a.id, userId: "u1", label: "Olya", liveToken: "t", vault: vault)
        XCTAssertEqual(out.result, .bound)
        XCTAssertTrue(out.revoke.isEmpty)
        XCTAssertEqual(vault.token(for: a.id, hub: hub), "t")
    }
}

final class PushActionRouteTests: XCTestCase {
    private let a = "wss://a.example/mobile/ui"
    private let b = "wss://b.example/mobile/ui"
    private func at(_ n: Double) -> Date { Date(timeIntervalSince1970: n) }

    func testPushWithoutHubGoesToTheActiveHubWhenNothingChanged() {
        XCTAssertEqual(PushActionRoute.decide(payloadHub: nil, deliveredAt: at(100), knownHubs: [a, b],
                                              activeHub: a, activeSince: at(10), unregisterOwed: false), .send(hub: a))
    }

    func testPushDeliveredBeforeTheSwitchIsNotSentToTheNewHub() {
        // A's push, answered after the switch to B: its action token must not reach B.
        XCTAssertEqual(PushActionRoute.decide(payloadHub: nil, deliveredAt: at(50), knownHubs: [a, b],
                                              activeHub: b, activeSince: at(60), unregisterOwed: false), .openApp)
    }

    func testOwedUnregistrationRefusesAnonymousPushes() {
        // A may still be pushing (its unregister never got out): a later push cannot be attributed.
        XCTAssertEqual(PushActionRoute.decide(payloadHub: nil, deliveredAt: at(100), knownHubs: [a, b],
                                              activeHub: b, activeSince: at(60), unregisterOwed: true), .openApp)
    }

    func testPushNamingItsHubGoesThereOnlyIfItIsOurs() {
        XCTAssertEqual(PushActionRoute.decide(payloadHub: "wss://a.example/ui", deliveredAt: at(1), knownHubs: [a, b],
                                              activeHub: b, activeSince: at(60), unregisterOwed: true), .send(hub: a))
        XCTAssertEqual(PushActionRoute.decide(payloadHub: "wss://evil.example/ui", deliveredAt: at(100), knownHubs: [a, b],
                                              activeHub: b, activeSince: at(60), unregisterOwed: false), .openApp)
    }

    func testSignedOutOpensTheApp() {
        XCTAssertEqual(PushActionRoute.decide(payloadHub: nil, deliveredAt: at(100), knownHubs: [],
                                              activeHub: nil, activeSince: .distantPast, unregisterOwed: false), .openApp)
    }

    func testPushStateTracksOwedHubsAndActivation() {
        let store = InMemoryKeyValueStore()
        XCTAssertTrue(ProfilePushState.owedHubs(store).isEmpty)
        XCTAssertEqual(ProfilePushState.activeSince(store), .distantPast)
        ProfilePushState.addOwed(hub: a, store)
        ProfilePushState.addOwed(hub: "wss://a.example/ui", store)   // same server: one debt
        ProfilePushState.addOwed(hub: b, store)
        XCTAssertEqual(ProfilePushState.owedHubs(store).count, 2)
        // Registering with A again settles A's debt only.
        ProfilePushState.clearOwed(ifHub: a, store)
        XCTAssertEqual(ProfilePushState.owedHubs(store), [b])
        ProfilePushState.clearOwed(ifHub: b, store)
        XCTAssertTrue(ProfilePushState.owedHubs(store).isEmpty)
        ProfilePushState.markActivated(now: at(42), store)
        XCTAssertEqual(ProfilePushState.activeSince(store), at(42))
    }
}

final class LiveActivitySignoutQueueTests: XCTestCase {
    private let a = "wss://a.example/mobile/ui"
    private let b = "wss://b.example/mobile/ui"

    func testTokensAreKeptWithTheirHubAndNeverHandedToAnother() {
        var q = LiveActivitySignoutQueue()
        q.add(["ta1", "ta2"], hub: a)
        q.add(["tb1"], hub: b)
        XCTAssertEqual(q.tokens(for: a), ["ta1", "ta2"])
        XCTAssertEqual(q.tokens(for: b), ["tb1"])
        XCTAssertEqual(q.tokens(for: "wss://c.example/mobile/ui"), [])
        // Same server under another path is the same hub.
        XCTAssertEqual(q.tokens(for: "wss://a.example/ui"), ["ta1", "ta2"])
    }

    func testConfirmingOneHubLeavesTheOther() {
        var q = LiveActivitySignoutQueue()
        q.add(["ta1", "ta2"], hub: a)
        q.add(["tb1"], hub: b)
        q.confirm(["ta1"], hub: a)
        XCTAssertEqual(q.tokens(for: a), ["ta2"])
        q.confirm(["ta2"], hub: a)
        XCTAssertEqual(q.entries.map(\.hub), [b])
    }

    func testDedupeAndCap() {
        var q = LiveActivitySignoutQueue()
        q.add(["x", "y"], hub: a)
        q.add(["y", "z"], hub: a)
        XCTAssertEqual(q.tokens(for: a), ["x", "y", "z"])
        q.add((0..<40).map { "t\($0)" }, hub: a)
        XCTAssertEqual(q.tokens(for: a).count, LiveActivitySignoutQueue.cap)
        XCTAssertEqual(q.tokens(for: a).last, "t39")
    }

    func testPersistenceDropsTheHubLessLegacyList() {
        let store = InMemoryKeyValueStore()
        store.set(["old-token"], forKey: "liveActivityPendingSignout")
        var q = LiveActivitySignoutQueue.load(store)
        XCTAssertNil(store.object(forKey: "liveActivityPendingSignout"))
        XCTAssertTrue(q.entries.isEmpty)
        q.add(["t"], hub: a)
        q.save(store)
        XCTAssertEqual(LiveActivitySignoutQueue.load(store).tokens(for: a), ["t"])
        q.confirm(["t"], hub: a)
        q.save(store)
        XCTAssertNil(store.object(forKey: "liveActivitySignout.v2"))
        XCTAssertTrue(LiveActivitySignoutQueue.load(store).entries.isEmpty)
    }
}

final class E2eeRingPerProfileTests: XCTestCase {
    private let a = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let b = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    private func pairingCode() -> String {
        let b64 = Data(repeating: 7, count: 32).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "hcp1.m-1.\(b64)"
    }

    func testAccountsAreSeparatePerProfile() {
        XCTAssertEqual(KeychainE2eeStorage.accountName(profile: nil), "e2ee-keyring")
        XCTAssertNotEqual(KeychainE2eeStorage.accountName(profile: a), KeychainE2eeStorage.accountName(profile: b))
        XCTAssertNotEqual(KeychainE2eeStorage.accountName(profile: a), KeychainE2eeStorage.accountName(profile: nil))
    }

    func testRebindSwapsKeysInsteadOfSharingThem() throws {
        let storageA = InMemoryE2eeStorage(), storageB = InMemoryE2eeStorage()
        let ring = E2eeKeyRing(storage: storageA)
        let code = pairingCode()
        try ring.add(code: code)
        XCTAssertTrue(ring.snapshot.hasKey(for: "m-1"))
        ring.rebind(storage: storageB)
        XCTAssertFalse(ring.snapshot.hasKey(for: "m-1"), "profile B must not see profile A's key")
        ring.rebind(storage: storageA)
        XCTAssertTrue(ring.snapshot.hasKey(for: "m-1"))
    }

    func testRemoveAllErasesOnlyTheBoundProfilesRing() throws {
        let storageA = InMemoryE2eeStorage(), storageB = InMemoryE2eeStorage()
        let code = pairingCode()
        try E2eeKeyRing(storage: storageA).add(code: code)
        try E2eeKeyRing(storage: storageB).add(code: code)
        let ring = E2eeKeyRing(storage: storageA)
        XCTAssertTrue(ring.removeAll())
        XCTAssertFalse(E2eeKeyRing(storage: storageA).snapshot.hasKey(for: "m-1"))
        XCTAssertTrue(E2eeKeyRing(storage: storageB).snapshot.hasKey(for: "m-1"))
    }

    func testLegacyRingMovesIntoProfileOneThenIsErased() {
        let legacy = InMemoryE2eeStorage("[{\"kid\":\"k\"}]"), target = InMemoryE2eeStorage()
        XCTAssertEqual(E2eeRingMigration.move(from: legacy, to: target), .moved)
        XCTAssertEqual(target.stored, "[{\"kid\":\"k\"}]")
        // The default erase empties the ring.
        XCTAssertEqual(legacy.stored, "[]")
    }

    func testMigrationNeverOverwritesAnExistingProfileRingAndNeverFailsSilently() {
        let legacy = InMemoryE2eeStorage("legacy"), target = InMemoryE2eeStorage("mine")
        _ = E2eeRingMigration.move(from: legacy, to: target)
        XCTAssertEqual(target.stored, "mine")

        struct Locked: E2eeKeyStorage {
            func load() -> E2eeStorageRead { .failed }
            func save(_ json: String) -> Bool { false }
        }
        XCTAssertEqual(E2eeRingMigration.move(from: Locked(), to: InMemoryE2eeStorage()), .failed)
        XCTAssertEqual(E2eeRingMigration.move(from: InMemoryE2eeStorage(), to: InMemoryE2eeStorage()), .nothingToMove)
        struct NoWrite: E2eeKeyStorage {
            func load() -> E2eeStorageRead { .empty }
            func save(_ json: String) -> Bool { false }
        }
        let l2 = InMemoryE2eeStorage("x")
        XCTAssertEqual(E2eeRingMigration.move(from: l2, to: NoWrite()), .failed)
        XCTAssertEqual(l2.stored, "x", "the legacy copy stays until the new one is written")
    }
}
