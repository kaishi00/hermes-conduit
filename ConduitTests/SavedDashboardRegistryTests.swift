//
//  SavedDashboardRegistryTests.swift
//  Conduit
//
//  Coverage for the multi-dashboard identity layer (#148): registry shape,
//  label derivation, the migration decision function, and the end-to-end
//  legacy migration through the real Keychain (idempotent, retryable,
//  crash-safe ordering, and strict cross-dashboard isolation).
//
//  The migration end-to-end tests share the LEGACY global Keychain records,
//  so every test seeds what it needs and tearDown wipes both the registry
//  record and everything the test created. Scoped records use per-test UUIDs
//  and can never collide.
//

import XCTest
@testable import Conduit

@MainActor
final class SavedDashboardRegistryTests: XCTestCase {

    private var backend: InMemoryKeychainBackend!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!
    private var createdDashboardIDs: [UUID] = []

    override func setUp() {
        super.setUp()
        backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        defaultsSuite = "SavedDashboardRegistryTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
        addTeardownBlock { [weak self] in
            self?.defaults.removePersistentDomain(forName: self?.defaultsSuite ?? "")
        }
        KeychainHelper.clearDashboardRegistry()
        KeychainHelper.clearConnection()
        KeychainHelper.clearCredentials()
        KeychainHelper.clearCloudflareAccess()
        createdDashboardIDs = []
    }

    override func tearDown() {
        for id in createdDashboardIDs {
            KeychainHelper.clearConnection(dashboardID: id)
            KeychainHelper.clearCredentials(dashboardID: id)
            KeychainHelper.clearCloudflareAccess(dashboardID: id)
            KeychainHelper.clearDashboardCookies(dashboardID: id)
        }
        KeychainHelper.clearDashboardRegistry()
        KeychainHelper.clearConnection()
        KeychainHelper.clearCredentials()
        KeychainHelper.clearCloudflareAccess()
        KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
        backend = nil
        super.tearDown()
    }

    private func track(_ id: UUID) -> UUID {
        createdDashboardIDs.append(id)
        return id
    }

    private let legacyURL = "https://mac.tailnet.ts.net"
    private let legacyCredentials = DashboardCredentials(
        baseURL: "https://mac.tailnet.ts.net",
        username: "hermes",
        password: "s3cret",
        requiresFaceID: true
    )

    // MARK: - Registry shape

    func testRegistryRoundTripsThroughKeychain() throws {
        let id = UUID()
        let registry = SavedDashboardRegistry(
            activeDashboardID: id,
            dashboards: [SavedDashboard(id: id, label: "Mac", normalizedURL: legacyURL)]
        )
        SavedDashboardRegistryStore.save(registry)
        let loaded = try XCTUnwrap(SavedDashboardRegistryStore.load())
        XCTAssertEqual(loaded, registry)
    }

    func testARegistrySavedBeforeAddressMovesStillLoads() throws {
        let id = UUID()
        let saved = #"{"schemaVersion":1,"activeDashboardID":"\#(id.uuidString)","dashboards":[{"id":"\#(id.uuidString)","label":"Mac","normalizedURL":"https://mac.tailnet.ts.net"}]}"#
        let registry = try JSONDecoder().decode(SavedDashboardRegistry.self, from: Data(saved.utf8))
        XCTAssertEqual(registry.dashboard(with: id)?.normalizedURL, "https://mac.tailnet.ts.net")
        XCTAssertNil(registry.dashboard(with: id)?.pendingURL)
    }

    // MARK: - A record this build can't read (issue 4706)

    func testARecordThisBuildCantReadIsSetAsideNotSavedOver() throws {
        let id = UUID()
        // A newer build's shape, and damage: neither is no record.
        let newer = #"{"schemaVersion":2,"activeDashboardID":"\#(id.uuidString)","dashboards":[{"id":"\#(id.uuidString)","label":"Mac","normalizedURL":"https://mac.tailnet.ts.net"}]}"#
        for record in [Data(newer.utf8), Data("not a registry".utf8)] {
            KeychainHelper.clearDashboardRegistry()
            KeychainHelper.saveDashboardRegistryData(record)
            XCTAssertEqual(SavedDashboardRegistryStore.read(), .unreadable(record))
            XCTAssertNil(SavedDashboardRegistryStore.load())

            let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)

            XCTAssertTrue(registry.dashboards.isEmpty)
            XCTAssertEqual(KeychainHelper.loadDashboardRegistryData(), record, "Never saved over")
            XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [record])
            // A dashboard added meanwhile is saved beside the copy set aside.
            SavedDashboardRegistryStore.save(SavedDashboardRegistry(dashboards: [SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://hermes.example.com")]))
            XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [record])
        }
    }

    func testOneDashboardThisBuildCantReadLeavesTheOthers() throws {
        let mac = UUID()
        // The second entry's id is no UUID: only it is set aside.
        let saved = #"{"schemaVersion":1,"activeDashboardID":"\#(mac.uuidString)","dashboards":[{"id":"\#(mac.uuidString)","label":"Mac","normalizedURL":"https://mac.tailnet.ts.net"},{"id":"not-a-uuid","label":"VPS","normalizedURL":"https://hermes.example.com"}]}"#
        KeychainHelper.saveDashboardRegistryData(Data(saved.utf8))

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)

        XCTAssertEqual(registry.dashboards.map(\.id), [mac])
        XCTAssertEqual(registry.activeDashboardID, mac)
        XCTAssertEqual(KeychainHelper.loadDashboardRegistryData(), Data(saved.utf8), "Loading saves nothing over it")
        let records = SavedDashboardRegistryStore.setAsideRecords()
        XCTAssertEqual(records.count, 1)
        let setAside = try XCTUnwrap(records.first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: setAside) as? [String: Any])
        let entries = try XCTUnwrap(object["dashboards"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["label"] as? String }, ["VPS"])
        XCTAssertNil(object["activeDashboardID"])
    }

    func testDashboardsSetAsideComeBackOnceABuildCanReadThem() throws {
        let kept = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let readded = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://hermes.example.com")
        // What an older build set aside, readable now: Mac, and VPS, which
        // was added again meanwhile under a new id.
        let setAside = SavedDashboardRegistry(activeDashboardID: kept.id, dashboards: [
            kept, SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://Hermes.example.com"),
        ])
        // And a damaged record from another launch, which stays aside.
        let damaged = Data("not a registry".utf8)
        SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(setAside))
        SavedDashboardRegistryStore.setAside(damaged)
        SavedDashboardRegistryStore.save(SavedDashboardRegistry(activeDashboardID: readded.id, dashboards: [readded]))

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)

        XCTAssertEqual(registry.dashboards.map(\.id), [readded.id, kept.id])
        XCTAssertEqual(registry.activeDashboardID, readded.id)
        XCTAssertEqual(SavedDashboardRegistryStore.load(), registry)
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [damaged])
    }

    /// Issue 4710 (Eric 2026-12-16): a set-aside row skipped for the one
    /// saved at its address gives that one its password, cookies and ticket,
    /// where it has none of its own.
    func testASkippedSetAsideRowsRecordsMoveToTheRowKept() throws {
        let kept = SavedDashboard(id: track(UUID()), label: "VPS", normalizedURL: "https://hermes.example.com")
        let older = SavedDashboard(id: track(UUID()), label: "VPS", normalizedURL: "https://Hermes.example.com")
        let password = DashboardCredentials(baseURL: older.normalizedURL, username: "hermes", password: "s3cret", requiresFaceID: false)
        KeychainHelper.saveCredentials(password, dashboardID: older.id)
        KeychainHelper.saveDashboardCookies(Data("older cookies".utf8), dashboardID: older.id)
        KeychainHelper.saveDashboardCookies(Data("kept cookies".utf8), dashboardID: kept.id)
        SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [older])))
        SavedDashboardRegistryStore.save(SavedDashboardRegistry(activeDashboardID: kept.id, dashboards: [kept]))

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)

        XCTAssertEqual(registry.dashboards.map(\.id), [kept.id])
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: kept.id), password)
        XCTAssertEqual(KeychainHelper.loadDashboardCookies(dashboardID: kept.id), Data("kept cookies".utf8), "Its own stay")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: older.id))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: older.id))
        XCTAssertTrue(SavedDashboardRegistryStore.setAsideRecords().isEmpty)
    }

    /// Issue 4710: a record set aside that isn't JSON holds no dashboard a
    /// build could restore, so the old password migrates beside it.
    func testARecordNoBuildCouldRestoreDoesntHoldTheOldPassword() {
        SavedDashboardRegistryStore.setAside(Data("damaged".utf8))
        SavedDashboardRegistryStore.save(SavedDashboardRegistry())
        KeychainHelper.saveCredentials(legacyCredentials)
        XCTAssertFalse(SavedDashboardMigrator.legacyMayBelongElsewhere())

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = registry.dashboards.first?.id
        if let id { _ = track(id) }

        XCTAssertEqual(registry.dashboards.map(\.normalizedURL), [legacyURL])
        XCTAssertEqual(id.flatMap { KeychainHelper.loadCredentials(dashboardID: $0) }, legacyCredentials)
        XCTAssertNil(KeychainHelper.loadCredentials())
    }

    /// Issue 4710: while dashboards are set aside where a build could restore
    /// them, the old ticket and Cloudflare token wait with the old password.
    func testTheOldRecordsWaitWhileDashboardsAreSetAside() {
        let mac = SavedDashboard(id: track(UUID()), label: "Mac", normalizedURL: "https://other.example.com")
        SavedDashboardRegistryStore.save(SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        // JSON a later build may read: it stays aside.
        SavedDashboardRegistryStore.setAside(Data(#"{"schemaVersion":1,"dashboards":[{"label":"VPS"}]}"#.utf8))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "legacy"))
        XCTAssertTrue(SavedDashboardMigrator.legacyMayBelongElsewhere())

        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection()?.ticket, "legacy")

        KeychainHelper.clearSetAsideDashboardRegistry()
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadConnection())
    }

    func testARestoreThatCantBeSavedKeepsWhatWasSetAside() throws {
        let kept = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let record = try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [kept]))
        SavedDashboardRegistryStore.setAside(record)
        // A later launch's unreadable record is kept beside the first.
        SavedDashboardRegistryStore.setAside(Data("damaged".utf8))
        SavedDashboardRegistryStore.setAside(record)
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [record, Data("damaged".utf8)])

        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        let restored = SavedDashboardRegistryStore.restoringSetAside(into: SavedDashboardRegistry())
        backend.failingAccounts = []

        // Not shown until it can be saved: a removal meanwhile would come
        // back from what's still aside.
        XCTAssertTrue(restored.dashboards.isEmpty)
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [record, Data("damaged".utf8)], "Still aside for the next launch")
        XCTAssertEqual(SavedDashboardRegistryStore.restoringSetAside(into: SavedDashboardRegistry()).dashboards.map(\.id), [kept.id])
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [Data("damaged".utf8)])
    }

    func testARestoreKeepsWhatItsOwnSaveSetAside() throws {
        let older = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [older])))
        // The main record still holds one this build can't read, as when
        // setting it aside at load failed: the restore's save sets it aside.
        let vps = UUID()
        let saved = #"{"schemaVersion":1,"dashboards":[{"id":"\#(vps.uuidString)","label":"VPS","normalizedURL":"https://hermes.example.com"},{"id":"not-a-uuid","label":"Pi","normalizedURL":"https://pi.example.com"}]}"#
        KeychainHelper.saveDashboardRegistryData(Data(saved.utf8))
        let readable = try XCTUnwrap(SavedDashboardRegistryStore.read().registry)

        let restored = SavedDashboardRegistryStore.restoringSetAside(into: readable)

        XCTAssertEqual(restored.dashboards.map(\.id), [vps, older.id])
        XCTAssertEqual(SavedDashboardRegistryStore.read(), .registry(restored))
        let records = SavedDashboardRegistryStore.setAsideRecords()
        XCTAssertEqual(records.count, 1, "The one restored leaves; the one its save set aside stays")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(records.first)) as? [String: Any])
        let entries = try XCTUnwrap(object["dashboards"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["label"] as? String }, ["Pi"])
    }

    func testARestoreWhoseCopiesCantBeRetiredWaits() throws {
        let kept = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let record = try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [kept]))
        let damaged = Data("damaged".utf8)
        SavedDashboardRegistryStore.setAside(record)
        SavedDashboardRegistryStore.setAside(damaged)

        backend.failingAccounts = [KeychainHelper.setAsideDashboardRegistryAccount]
        let restored = SavedDashboardRegistryStore.restoringSetAside(into: SavedDashboardRegistry())
        backend.failingAccounts = []

        // Shown while its copy is still aside, a removal would come back.
        XCTAssertTrue(restored.dashboards.isEmpty)
        XCTAssertEqual(SavedDashboardRegistryStore.read(), .registry(SavedDashboardRegistry()), "The registry goes back")
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [record, damaged])
        XCTAssertEqual(SavedDashboardRegistryStore.restoringSetAside(into: SavedDashboardRegistry()).dashboards.map(\.id), [kept.id])
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [damaged])
    }

    func testDashboardsThisBuildCantReadAreKnownByID() throws {
        XCTAssertEqual(SavedDashboardRegistryStore.unreadableDashboardIDs(), [])
        let pi = UUID()
        // An id this build reads, in an entry it can't.
        let saved = #"{"schemaVersion":1,"dashboards":[{"id":"\#(pi.uuidString)","label":7,"normalizedURL":"https://pi.example.com"}]}"#
        KeychainHelper.saveDashboardRegistryData(Data(saved.utf8))
        XCTAssertEqual(SavedDashboardRegistryStore.unreadableDashboardIDs(), [pi])
        // A record that isn't JSON holds none a build could read.
        SavedDashboardRegistryStore.setAside(Data("damaged".utf8))
        XCTAssertEqual(SavedDashboardRegistryStore.unreadableDashboardIDs(), [pi])
        // JSON of another shape may be a later build's: which are saved
        // isn't known.
        SavedDashboardRegistryStore.setAside(Data("[1, 2]".utf8))
        XCTAssertNil(SavedDashboardRegistryStore.unreadableDashboardIDs())
        KeychainHelper.clearSetAsideDashboardRegistry()
        SavedDashboardRegistryStore.setAside(Data(#""a later build's""#.utf8))
        XCTAssertNil(SavedDashboardRegistryStore.unreadableDashboardIDs(), "a bare JSON value is JSON too")
        // Nor with one that has no id to read.
        KeychainHelper.clearSetAsideDashboardRegistry()
        SavedDashboardRegistryStore.setAside(Data(#"{"schemaVersion":1,"dashboards":[{"label":"VPS"}]}"#.utf8))
        XCTAssertNil(SavedDashboardRegistryStore.unreadableDashboardIDs())
    }

    func testAPasswordBesideARegistryThisBuildCantReadIsKept() {
        // Nothing in the registry is readable here: the old password may be
        // that dashboard's, so it isn't migrated to a new one.
        let saved = #"{"schemaVersion":1,"dashboards":[{"id":"not-a-uuid","label":"VPS","normalizedURL":"https://hermes.example.com"}]}"#
        KeychainHelper.saveDashboardRegistryData(Data(saved.utf8))
        KeychainHelper.saveCredentials(legacyCredentials)

        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertEqual(KeychainHelper.loadDashboardRegistryData(), Data(saved.utf8))
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials)

        // Nor once an empty registry is saved over it, while it's aside.
        SavedDashboardRegistryStore.save(SavedDashboardRegistry())
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials)
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords().count, 1)
    }

    private let ticketPrefix = "hermes-conduit.connection.v1."
    private let cookiePrefix = "hermes-conduit.dashboard-cookies.v1."
    private let legacyCookies = Data("synthetic-mirror".utf8)

    private func migrateRefusing(_ prefixes: Set<String>) throws -> UUID {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "old-ticket"))
        KeychainHelper.saveDashboardCookies(legacyCookies)
        backend.failingAccountPrefixes = prefixes
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(SavedDashboardRegistryStore.load(), registry)
        return track(try XCTUnwrap(registry.activeDashboardID))
    }

    func testRefusedTicketSurvivesRepeatedLaunchAndRecovers() throws {
        let id = try migrateRefusing([ticketPrefix])
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: id))
        XCTAssertEqual(KeychainHelper.loadConnection()?.ticket, "old-ticket")
        XCTAssertEqual(KeychainHelper.loadDashboardCookies(dashboardID: id), legacyCookies)
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection()?.ticket, "old-ticket")

        backend.failingAccountPrefixes = []
        let recovered = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(recovered.activeDashboardID, id)
        XCTAssertNil(recovered.dashboard(with: id)?.pendingLegacySession)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "old-ticket")
        XCTAssertNil(KeychainHelper.loadConnection())
    }

    func testRefusedCookiesRetryOnlyForTheOriginalDashboard() throws {
        let id = try migrateRefusing([cookiePrefix])
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
        XCTAssertEqual(KeychainHelper.loadDashboardCookies(), legacyCookies)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "old-ticket")
        XCTAssertNil(KeychainHelper.loadConnection())
        let other = track(UUID())
        var registry = try XCTUnwrap(SavedDashboardRegistryStore.load())
        registry.dashboards.append(SavedDashboard(id: other, label: "Other", normalizedURL: "https://other.example.com"))
        registry.activeDashboardID = other
        XCTAssertTrue(SavedDashboardRegistryStore.save(registry))
        KeychainHelper.clearConnection(dashboardID: other)
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadDashboardCookies(), legacyCookies)

        backend.failingAccountPrefixes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadDashboardCookies(dashboardID: id), legacyCookies)
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: other))
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
    }

    func testSessionRetryDoesNotReplaceNewerOrUnreadableRecords() throws {
        let id = try migrateRefusing([ticketPrefix, cookiePrefix])
        backend.failingAccountPrefixes = []
        let fresh = HermesConnection(baseUrl: legacyURL, ticket: "new-ticket")
        XCTAssertTrue(KeychainHelper.saveConnection(fresh, dashboardID: id))
        backend.unreadableAccounts = [ticketPrefix + id.uuidString]
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection()?.ticket, "old-ticket")
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        XCTAssertEqual(KeychainHelper.loadDashboardCookies(dashboardID: id), legacyCookies)
        backend.unreadableAccounts = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id), fresh)
        XCTAssertNil(KeychainHelper.loadConnection())
    }

    func testClearingASessionCancelsBothRefusedCopies() throws {
        let id = try migrateRefusing([ticketPrefix, cookiePrefix])
        KeychainHelper.clearSavedSession(dashboardID: id)
        backend.failingAccountPrefixes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: id))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
    }

    func testClearingCookiesLeavesOnlyTheTicketToRetry() throws {
        let id = try migrateRefusing([ticketPrefix, cookiePrefix])
        KeychainHelper.clearDashboardCookies(dashboardID: id)
        backend.failingAccountPrefixes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "old-ticket")
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
    }

    func testAMovedDashboardDoesNotInheritTheOldSession() throws {
        let id = try migrateRefusing([ticketPrefix, cookiePrefix])
        var registry = try XCTUnwrap(SavedDashboardRegistryStore.load())
        registry.dashboards[0].normalizedURL = "https://other.example.com"
        XCTAssertTrue(SavedDashboardRegistryStore.save(registry))
        backend.failingAccountPrefixes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: id))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
    }

    func testAMigrationThatCantBeSavedKeepsTheOldRecords() {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "legacy"))
        KeychainHelper.saveCredentials(legacyCredentials)
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        defer { backend.failingAccounts = [] }

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        if let id = registry.activeDashboardID { track(id) }

        XCTAssertNil(KeychainHelper.loadDashboardRegistryData())
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials, "Kept for the next launch to migrate again")
        XCTAssertEqual(KeychainHelper.loadConnection()?.ticket, "legacy")
    }

    /// Issue 4972: a password or Cloudflare token the Keychain won't copy
    /// keeps its old record, and a later launch moves it once it can.
    func testAMigrationCopyTheKeychainRefusesKeepsTheOldRecord() throws {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "legacy"))
        KeychainHelper.saveCredentials(legacyCredentials)
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")!,
            origin: legacyURL
        )
        backend.failingAccountPrefixes = ["hermes-conduit.credentials.v1.", "hermes-conduit.cloudflare-access.v1."]
        defer { backend.failingAccountPrefixes = [] }

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertNotNil(KeychainHelper.loadDashboardRegistryData(), "the dashboard is saved")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: id))
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials, "the only copy of the password stays")
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess()?.clientID, "cid", "and so does the token")

        // Still refused at the next launch: still kept.
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials)
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess()?.clientID, "cid")

        backend.failingAccountPrefixes = []
        XCTAssertEqual(SavedDashboardMigrator.loadRegistry(defaults: defaults), registry)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: id), legacyCredentials)
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: legacyURL)?.clientID, "cid")
        XCTAssertNil(KeychainHelper.loadCredentials())
        XCTAssertNil(KeychainHelper.loadCloudflareAccess())
    }

    /// #4978's review: a token saved under another spelling of the
    /// dashboard's address (":443") is copied bound to the dashboard's own,
    /// so the scoped read finds it once the old record is gone; a token for
    /// another address keeps its origin and stays unread.
    func testAMigratedTokenIsBoundToTheDashboardsSpellingOfItsAddress() throws {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "legacy"))
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")),
            origin: legacyURL + ":443"
        )

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        let saved = try XCTUnwrap(registry.dashboard(with: id)?.normalizedURL)
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: saved)?.clientID, "cid")
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(), "the old record is gone")
    }

    func testAMigratedTokenForAnotherAddressKeepsItsOrigin() throws {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "legacy"))
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")),
            origin: "https://other.example"
        )

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertEqual(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: id)?.origin, "https://other.example")
        XCTAssertNil(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: legacyURL))
    }

    /// Issue 4972's review: what a refused copy kept goes with the
    /// dashboard's own sign-out or removal, so no later launch adopts it
    /// back (or migrates a removed last dashboard again).
    func testWhatARefusedCopyKeptGoesWithASignOutOrRemoval() throws {
        KeychainHelper.saveCredentials(legacyCredentials)
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")!,
            origin: legacyURL
        )
        backend.failingAccountPrefixes = ["hermes-conduit.credentials.v1.", "hermes-conduit.cloudflare-access.v1."]
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        backend.failingAccountPrefixes = []
        XCTAssertNotNil(KeychainHelper.loadCredentials())

        SavedDashboardMigrator.forgetLeftovers(atNormalizedURL: "https://other.example", cloudflare: true)
        XCTAssertNotNil(KeychainHelper.loadCredentials(), "another address's clear leaves it")
        SavedDashboardMigrator.forgetLeftovers(atNormalizedURL: legacyURL, cloudflare: false)
        XCTAssertNil(KeychainHelper.loadCredentials(), "a sign-out takes the password")
        XCTAssertNotNil(KeychainHelper.loadCloudflareKeychainRecord(), "and keeps the token, as Sign Out does")
        SavedDashboardMigrator.forgetLeftovers(atNormalizedURL: legacyURL, cloudflare: true)
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(), "a removal takes the token too")

        XCTAssertEqual(SavedDashboardMigrator.loadRegistry(defaults: defaults), registry)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: id), "nothing is adopted back")
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: id))
    }

    /// A dashboard with a Cloudflare token of its own keeps it; the old one goes.
    func testLeftoverCloudflareTokenNeverReplacesTheDashboardsOwn() throws {
        let id = track(UUID())
        SavedDashboardRegistryStore.save(SavedDashboardRegistry(
            activeDashboardID: id,
            dashboards: [SavedDashboard(id: id, label: "Mac", normalizedURL: legacyURL)]
        ))
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "own", clientSecret: "own-secret")!,
            origin: legacyURL, dashboardID: id
        )
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "old", clientSecret: "old-secret")!,
            origin: legacyURL
        )

        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)

        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: legacyURL)?.clientID, "own")
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord())
    }

    /// Issue 4972 review: turning a dashboard's token off takes the token a
    /// refused copy kept for its address, and leaves the password.
    func testTurningTheTokenOffForgetsTheKeptTokenOnly() {
        KeychainHelper.saveCredentials(legacyCredentials)
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")!,
            origin: legacyURL
        )
        SavedDashboardMigrator.forgetLeftovers(atNormalizedURL: legacyURL, password: false, cloudflare: true)
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord())
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials)
    }

    /// Issue 4972 review: a leftover token joins a dashboard saved under
    /// another spelling of its address bound to that spelling, so the
    /// dashboard's reads find it, and the old record goes once it's copied.
    func testALeftoverTokenIsBoundToTheDashboardsSpellingOfItsAddress() throws {
        let id = track(UUID())
        let spelled = legacyURL + ":443"
        let registry = SavedDashboardRegistry(
            activeDashboardID: id,
            dashboards: [SavedDashboard(id: id, label: "Mac", normalizedURL: spelled)]
        )
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "old", clientSecret: "old-secret")!,
            origin: legacyURL
        )

        XCTAssertTrue(SavedDashboardMigrator.adoptLeftoverCloudflare(into: registry))

        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: spelled)?.clientID, "old")
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord())
    }

    /// Issue 4972: the retry on screen keeps a password it couldn't copy.
    func testAdoptingALeftoverPasswordTheKeychainRefusesKeepsIt() {
        let id = track(UUID())
        let registry = SavedDashboardRegistry(
            activeDashboardID: id,
            dashboards: [SavedDashboard(id: id, label: "Mac", normalizedURL: legacyURL)]
        )
        KeychainHelper.saveCredentials(legacyCredentials)
        backend.failingAccounts = [KeychainHelper.scopedAccount("hermes-conduit.credentials.v1", dashboardID: id)]
        defer { backend.failingAccounts = [] }

        SavedDashboardMigrator.adoptLeftoverCredentials(into: registry)

        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: id))
        XCTAssertEqual(KeychainHelper.loadCredentials(), legacyCredentials)

        backend.failingAccounts = []
        SavedDashboardMigrator.adoptLeftoverCredentials(into: registry)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: id), legacyCredentials)
        XCTAssertNil(KeychainHelper.loadCredentials())
    }

    func testARecordThatCantBeSetAsideIsntSavedOver() {
        let record = Data("not a registry".utf8)
        KeychainHelper.saveDashboardRegistryData(record)
        backend.failingAccounts = [KeychainHelper.setAsideDashboardRegistryAccount]
        defer { backend.failingAccounts = [] }

        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        // Adding a dashboard meanwhile doesn't write over what nothing kept.
        XCTAssertFalse(SavedDashboardRegistryStore.save(SavedDashboardRegistry(dashboards: [SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://hermes.example.com")])))
        XCTAssertEqual(KeychainHelper.loadDashboardRegistryData(), record)
    }

    func testDashboardLookupByIDAndURL() {
        let a = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.tailnet.ts.net")
        let b = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://hermes.example.com")
        let registry = SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b])
        XCTAssertEqual(registry.dashboard(with: a.id)?.label, "Mac")
        XCTAssertEqual(registry.dashboardID(atNormalizedURL: "https://hermes.example.com"), b.id)
        XCTAssertNil(registry.dashboardID(atNormalizedURL: "https://unknown.example.com"))
    }

    // MARK: - Label derivation

    func testLabelDerivationFromDNSHost() {
        XCTAssertEqual(SavedDashboardLabel.derive(from: "https://mac.tailnet.ts.net"), "Mac")
        XCTAssertEqual(SavedDashboardLabel.derive(from: "https://hermes.example.com/path"), "Hermes")
    }

    func testLabelDerivationFromIPLiteralKeepsFullAddress() {
        XCTAssertEqual(SavedDashboardLabel.derive(from: "http://192.168.1.5:8080"), "192.168.1.5")
    }

    func testLabelDerivationFromIPv6LiteralKeepsFullAddress() {
        XCTAssertEqual(SavedDashboardLabel.derive(from: "http://[2001:db8::1]:8080"), "2001:db8::1")
    }

    func testLabelDerivationDisambiguatesDuplicates() {
        let labels = SavedDashboardLabel.derive(
            from: "https://mac.tailnet.ts.net",
            existingLabels: ["Mac"]
        )
        XCTAssertEqual(labels, "Mac 2")
    }

    func testAnAddressThatNamesNothingTakesItsHermesName() {
        XCTAssertTrue(SavedDashboardLabel.addressNamesNothing("http://192.168.1.5:9119"))
        XCTAssertTrue(SavedDashboardLabel.addressNamesNothing("http://localhost:9119"))
        XCTAssertTrue(SavedDashboardLabel.addressNamesNothing("http://[2001:db8::1]:8080"))
        XCTAssertFalse(SavedDashboardLabel.addressNamesNothing("https://furina.milim.dev"))
        var lan = SavedDashboard(id: UUID(), label: "192.168.1.5", normalizedURL: "http://192.168.1.5:9119")
        XCTAssertEqual(SavedDashboardLabel.automatic(for: lan, existingLabels: []), "192.168.1.5", "no name from Hermes yet")
        lan.hermesName = "Furina"
        XCTAssertEqual(SavedDashboardLabel.automatic(for: lan, existingLabels: ["Furina"]), "Furina 2")
        var named = SavedDashboard(id: UUID(), label: "Conduit", normalizedURL: "https://conduit.milim.dev")
        named.hermesName = "Raiden"
        XCTAssertEqual(SavedDashboardLabel.automatic(for: named, existingLabels: []), "Conduit", "a DNS name keeps its own")
    }

    func testBadgesNeverReadTheSame() {
        XCTAssertEqual(SavedDashboardLabel.badgeLetters(["furina", "Conduit"]), ["F", "C"])
        // Two names starting alike: each its place in the group.
        XCTAssertEqual(SavedDashboardLabel.badgeLetters(["192.168.1.5", "192.168.1.6", "Studio"]), ["1", "2", "S"])
        XCTAssertEqual(SavedDashboardLabel.badgeLetters(["Studio", " ", "Lab"]), ["S", "?", "L"])
        // A place number that would match another's letter: every badge its place.
        XCTAssertEqual(SavedDashboardLabel.badgeLetters(["192.168.1.5", "192.168.1.6", "2nd home"]), ["1", "2", "3"])
    }

    // MARK: - Migration decision (pure)

    private func fullLegacyState() -> LegacyDashboardState {
        LegacyDashboardState(
            connection: HermesConnection(baseUrl: legacyURL, ticket: "ticket-1"),
            credentials: legacyCredentials,
            cookieMirror: Data("cookies".utf8),
            cloudflare: CloudflareAccessKeychainRecord(clientID: "cid", clientSecret: "csecret", origin: legacyURL),
            rememberedDashboardURL: legacyURL
        )
    }

    func testMigrationOutcomeForFullLegacyState() throws {
        let outcome = SavedDashboardMigration.outcome(
            legacy: fullLegacyState(),
            existingRegistry: nil,
            storedServerIdentity: legacyURL,
            normalizedLegacyURL: legacyURL
        )
        guard case .migrated(let plan) = outcome else {
            return XCTFail("Expected .migrated, got \(outcome)")
        }
        XCTAssertTrue(plan.writesConnection)
        XCTAssertTrue(plan.writesCredentials)
        XCTAssertTrue(plan.writesCookies)
        XCTAssertTrue(plan.writesCloudflare)
        XCTAssertTrue(plan.relabelsServerIdentity)
        XCTAssertTrue(plan.retiresLegacy)
        XCTAssertEqual(plan.normalizedURL, legacyURL)
        XCTAssertEqual(plan.label, "Mac")
    }

    func testMigrationOutcomeSkipsIdentityRelabelForOtherServer() {
        let outcome = SavedDashboardMigration.outcome(
            legacy: fullLegacyState(),
            existingRegistry: nil,
            // Last used a DIFFERENT server: the legacy identity must survive.
            storedServerIdentity: "https://other.example.com",
            normalizedLegacyURL: legacyURL
        )
        guard case .migrated(let plan) = outcome else {
            return XCTFail("Expected .migrated, got \(outcome)")
        }
        XCTAssertFalse(plan.relabelsServerIdentity)
    }

    func testMigrationOutcomeAlreadyMigratedWhenRegistryExists() {
        let registry = SavedDashboardRegistry()
        let outcome = SavedDashboardMigration.outcome(
            legacy: fullLegacyState(),
            existingRegistry: registry,
            storedServerIdentity: legacyURL,
            normalizedLegacyURL: legacyURL
        )
        XCTAssertEqual(outcome, .alreadyMigrated(retireLegacy: true))
    }

    func testMigrationOutcomeCleanInstallWhenNoLegacyState() {
        let outcome = SavedDashboardMigration.outcome(
            legacy: LegacyDashboardState(),
            existingRegistry: nil,
            storedServerIdentity: nil,
            normalizedLegacyURL: nil
        )
        XCTAssertEqual(outcome, .cleanInstall)
    }

    func testMigrationOutcomePartialLegacyStateDerivesURLFromCredentials() throws {
        let partial = LegacyDashboardState(
            connection: nil,
            credentials: legacyCredentials,
            cookieMirror: nil,
            cloudflare: nil,
            rememberedDashboardURL: nil
        )
        let outcome = SavedDashboardMigration.outcome(
            legacy: partial,
            existingRegistry: nil,
            storedServerIdentity: nil,
            normalizedLegacyURL: nil
        )
        guard case .migrated(let plan) = outcome else {
            return XCTFail("Expected .migrated, got \(outcome)")
        }
        XCTAssertFalse(plan.writesConnection)
        XCTAssertTrue(plan.writesCredentials)
        XCTAssertFalse(plan.writesCookies)
        XCTAssertFalse(plan.writesCloudflare)
        XCTAssertEqual(plan.normalizedURL, legacyURL)
    }

    // MARK: - End-to-end migration (real Keychain)

    func testFullLegacyMigrationWritesScopedRecordsBeforeRegistryAndRetiresLegacy() throws {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "ticket-1"))
        KeychainHelper.saveCredentials(legacyCredentials)
        KeychainHelper.saveDashboardCookies(Data("cookies".utf8))
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")!,
            origin: legacyURL
        )
        defaults.set(legacyURL, forKey: "conduit.dashboardURL")
        defaults.set(legacyURL, forKey: AppState.chatResumeServerIdentityKey)
        addTeardownBlock { [defaults] in defaults.removeObject(forKey: "conduit.dashboardURL") }

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)

        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertEqual(registry.dashboards.count, 1)
        XCTAssertEqual(registry.dashboards[0].normalizedURL, legacyURL)
        XCTAssertEqual(registry.dashboards[0].label, "Mac")

        // Every legacy record migrated into the scoped layout.
        let connection = try XCTUnwrap(KeychainHelper.loadConnection(dashboardID: id))
        XCTAssertEqual(connection, HermesConnection(baseUrl: legacyURL, ticket: "ticket-1"))
        let credentials = try XCTUnwrap(KeychainHelper.loadCredentials(dashboardID: id))
        XCTAssertEqual(credentials, legacyCredentials)
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
        let access = try XCTUnwrap(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: legacyURL))
        XCTAssertEqual(access.clientID, "cid")

        // Legacy records retired only after the registry committed.
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(KeychainHelper.loadCredentials())
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        XCTAssertNil(KeychainHelper.loadCloudflareAccess())

        // The identity was relabeled so the upgrade triggers no teardown.
        XCTAssertEqual(
            defaults.string(forKey: AppState.chatResumeServerIdentityKey),
            id.uuidString
        )
    }

    func testMigrationIsIdempotent() throws {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "ticket-1"))
        let first = SavedDashboardMigrator.loadRegistry()
        let firstID = try XCTUnwrap(first.activeDashboardID)
        track(firstID)

        let second = SavedDashboardMigrator.loadRegistry()
        XCTAssertEqual(second, first)
        XCTAssertEqual(second.dashboards.count, 1)
    }

    func testMigrationRetriesAfterInterruption() throws {
        // Simulate a migration that died after the scoped writes but before
        // the registry committed: CONFLICTING scoped records exist (from the
        // partial run), the legacy records still exist, and no registry does.
        // The retry must rebuild from the LEGACY records — legacy remained
        // authoritative at every crash point — and overwrite the stale
        // scoped writes.
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "legacy-authoritative"))
        KeychainHelper.saveCredentials(legacyCredentials)
        let orphanScopedID = track(UUID())
        KeychainHelper.saveConnection(
            HermesConnection(baseUrl: legacyURL, ticket: "scoped-partial-run"),
            dashboardID: orphanScopedID
        )

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertNotEqual(id, orphanScopedID, "the interrupted run's scoped identity is not reused")
        XCTAssertEqual(
            try XCTUnwrap(KeychainHelper.loadConnection(dashboardID: id)).ticket,
            "legacy-authoritative",
            "the retry rebuilds from legacy, which stayed authoritative until the registry committed"
        )
        XCTAssertEqual(registry.dashboards[0].normalizedURL, legacyURL)
        // The committed registry is the new authority; the legacy records are
        // retired behind it.
        XCTAssertNil(KeychainHelper.loadConnection())
    }

    func testLazyRetirementHonorsInjectedDefaults() throws {
        // Registry already present + legacy records still around (a migration
        // that died before retirement): loading with the SAME injected
        // defaults retires the legacy records.
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "leftover"))
        let existing = SavedDashboardRegistry(activeDashboardID: nil, dashboards: [])
        SavedDashboardRegistryStore.save(existing)

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(registry, existing)
        XCTAssertNil(KeychainHelper.loadConnection(), "lazy retirement removes the legacy leftovers")
    }

    func testCleanInstallProducesEmptyRegistryWithoutLegacy() throws {
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertTrue(registry.dashboards.isEmpty)
        XCTAssertNil(registry.activeDashboardID)
        // Repeated loads are stable and never resurrect dashboards.
        XCTAssertEqual(SavedDashboardMigrator.loadRegistry(), registry)
    }

    func testBrowserAuthLegacyStateMigratesConnectionAndCookiesOnly() throws {
        // Browser-auth dashboards have a saved ticket + cookie mirror but no
        // password credentials.
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "web-ticket"))
        KeychainHelper.saveDashboardCookies(Data("web-cookies".utf8))

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: id))
        XCTAssertEqual(try XCTUnwrap(KeychainHelper.loadConnection(dashboardID: id)).ticket, "web-ticket")
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
    }

    /// An upgrade that first runs on a locked phone (a call from Hermes
    /// launched Conduit) can't read the old password, saved readable only
    /// while unlocked. It keeps it, and the next load hands it to the
    /// dashboard.
    func testUpgradeOnALockedPhoneKeepsThePasswordForLater() throws {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "ticket-1"))
        KeychainHelper.saveCredentials(legacyCredentials)
        backend.phoneLocked = true

        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertEqual(try XCTUnwrap(KeychainHelper.loadConnection(dashboardID: id)).ticket, "ticket-1")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: id))
        // Still locked: the next load leaves the unread password alone.
        XCTAssertEqual(SavedDashboardMigrator.loadRegistry(defaults: defaults), registry)

        backend.phoneLocked = false
        XCTAssertEqual(SavedDashboardMigrator.loadRegistry(defaults: defaults), registry)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: id), legacyCredentials)
        XCTAssertNil(KeychainHelper.loadCredentials(), "the old record goes once handed over")
    }

    /// Only the password saved: the locked upgrade finds nothing it can
    /// read and commits an empty registry. The next load migrates again.
    func testPasswordOnlyUpgradeOnALockedPhoneMigratesOnceReadable() throws {
        KeychainHelper.saveCredentials(legacyCredentials)
        backend.phoneLocked = true

        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)

        backend.phoneLocked = false
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = try XCTUnwrap(registry.activeDashboardID)
        track(id)
        XCTAssertEqual(registry.dashboards.first?.normalizedURL, legacyURL)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: id), legacyCredentials)
        XCTAssertNil(KeychainHelper.loadCredentials())
        XCTAssertEqual(SavedDashboardMigrator.loadRegistry(defaults: defaults), registry)
    }

    /// A dashboard that has its own password by then keeps it.
    func testLeftoverOldPasswordNeverReplacesTheDashboardsOwn() throws {
        let id = track(UUID())
        SavedDashboardRegistryStore.save(SavedDashboardRegistry(
            activeDashboardID: id,
            dashboards: [SavedDashboard(id: id, label: "Mac", normalizedURL: legacyURL)]
        ))
        let own = DashboardCredentials(baseURL: legacyURL, username: "hermes", password: "newer", requiresFaceID: false)
        KeychainHelper.saveCredentials(own, dashboardID: id)
        KeychainHelper.saveCredentials(legacyCredentials)

        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)

        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: id), own)
        XCTAssertNil(KeychainHelper.loadCredentials())
    }

    // MARK: - Cross-dashboard isolation (scoped records)

    func testScopedRecordsAreIsolatedBetweenDashboards() throws {
        let a = track(UUID())
        let b = track(UUID())
        KeychainHelper.saveCredentials(legacyCredentials, dashboardID: a)
        KeychainHelper.saveConnection(HermesConnection(baseUrl: legacyURL, ticket: "a-ticket"), dashboardID: a)
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "a-id", clientSecret: "a-secret")!,
            origin: legacyURL,
            dashboardID: a
        )
        KeychainHelper.saveDashboardCookies(Data("a-cookies".utf8), dashboardID: a)

        // B reads nothing of A's.
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: b))
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: b))
        XCTAssertNil(KeychainHelper.loadCloudflareAccess(dashboardID: b, for: legacyURL))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: b))

        // Clearing B never touches A.
        KeychainHelper.clearCredentials(dashboardID: b)
        KeychainHelper.clearConnection(dashboardID: b)
        KeychainHelper.clearCloudflareAccess(dashboardID: b)
        KeychainHelper.clearDashboardCookies(dashboardID: b)
        XCTAssertNotNil(KeychainHelper.loadCredentials(dashboardID: a))
        XCTAssertEqual(try XCTUnwrap(KeychainHelper.loadConnection(dashboardID: a)).ticket, "a-ticket")
        XCTAssertEqual(try XCTUnwrap(KeychainHelper.loadCloudflareAccess(dashboardID: a, for: legacyURL)).clientID, "a-id")
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies(dashboardID: a))
    }

    func testScopedCloudflareAccessStillFailsClosedOnOriginMismatch() throws {
        let a = track(UUID())
        KeychainHelper.saveCloudflareAccess(
            CloudflareAccessCredentials.from(clientID: "cid", clientSecret: "csecret")!,
            origin: "https://mac.tailnet.ts.net",
            dashboardID: a
        )
        // A token saved for one gateway never satisfies a different host.
        XCTAssertNil(KeychainHelper.loadCloudflareAccess(dashboardID: a, for: "https://other.example.com"))
        XCTAssertNotNil(KeychainHelper.loadCloudflareAccess(dashboardID: a, for: "https://mac.tailnet.ts.net"))
    }

    func testLegacyReaderRetirementKeepsPushRegistration() {
        let registration = Data("push-registration".utf8)
        KeychainHelper.savePushRegistration(registration)
        defer { KeychainHelper.clearPushRegistration() }

        LegacyDashboardReader.retireLegacy()

        XCTAssertEqual(KeychainHelper.loadPushRegistration(), registration)
    }

    // MARK: - Remembered username

    func testRegistrySavedBeforeUsernamesDecodesWithoutOne() throws {
        let id = UUID()
        let json = """
        {"schemaVersion":1,"activeDashboardID":"\(id.uuidString)","dashboards":[{"id":"\(id.uuidString)","label":"Mac","normalizedURL":"https://mac.tailnet.ts.net"}]}
        """
        let registry = try JSONDecoder().decode(SavedDashboardRegistry.self, from: Data(json.utf8))
        XCTAssertEqual(registry.dashboard(with: id)?.label, "Mac")
        XCTAssertNil(registry.dashboard(with: id)?.username)

        var named = registry
        named.dashboards[0].username = "eric"
        let reloaded = try JSONDecoder().decode(SavedDashboardRegistry.self, from: JSONEncoder().encode(named))
        XCTAssertEqual(reloaded.dashboard(with: id)?.username, "eric")
    }

    // MARK: - A host that changed scheme (issue 4176)

    func testAnAddressOnTheOtherSchemeIsTheSameListener() {
        XCTAssertTrue(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan:9119", "http://mac.lan:9119"))
        XCTAssertTrue(SavedDashboardAddress.differsOnlyByScheme("http://mac.lan:9119", "https://MAC.lan:9119/"))
        // Each on its scheme's own port.
        XCTAssertTrue(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan", "http://mac.lan"))
        XCTAssertTrue(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan:443/hermes", "http://mac.lan:80/hermes"))
        // Another port, host or path may be another Hermes; the same scheme is no move.
        XCTAssertFalse(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan", "http://mac.lan:9119"))
        XCTAssertFalse(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan:8443", "http://mac.lan:9119"))
        XCTAssertFalse(SavedDashboardAddress.differsOnlyByScheme("https://other.lan:9119", "http://mac.lan:9119"))
        XCTAssertFalse(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan:9119/a", "http://mac.lan:9119/b"))
        XCTAssertFalse(SavedDashboardAddress.differsOnlyByScheme("https://mac.lan:9119", "https://mac.lan:9119"))

        let saved = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "http://mac.lan:9119")
        let registry = SavedDashboardRegistry(dashboards: [saved])
        XCTAssertEqual(registry.dashboard(onOtherSchemeOf: "https://mac.lan:9119")?.id, saved.id)
        XCTAssertNil(registry.dashboard(onOtherSchemeOf: "http://mac.lan:9119"))
    }

    // MARK: - One address spelled two ways (issue 4708)

    func testAnAddressSpelledAnotherWayIsTheSameListener() {
        XCTAssertTrue(SavedDashboardAddress.isSameListener("https://Mac.tailnet.ts.net", "https://mac.tailnet.ts.net"))
        XCTAssertTrue(SavedDashboardAddress.isSameListener("https://mac.lan:443", "https://mac.lan"))
        XCTAssertTrue(SavedDashboardAddress.isSameListener("http://MAC.lan:80/hermes/", "http://mac.lan/hermes"))
        // Another scheme is a move, not a spelling; another port or path may be another Hermes.
        XCTAssertFalse(SavedDashboardAddress.isSameListener("https://mac.lan", "http://mac.lan"))
        XCTAssertFalse(SavedDashboardAddress.isSameListener("https://mac.lan:8443", "https://mac.lan"))
        XCTAssertFalse(SavedDashboardAddress.isSameListener("https://mac.lan/Hermes", "https://mac.lan/hermes"))
        XCTAssertFalse(SavedDashboardAddress.isSameListener("https://other.lan", "https://mac.lan"))
        // An encoded slash is another path.
        XCTAssertFalse(SavedDashboardAddress.isSameListener("https://mac.lan/a%2Fb", "https://mac.lan/a/b"))

        let saved = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.lan")
        // A row an earlier build saved twice keeps resolving to itself.
        let twice = SavedDashboard(id: UUID(), label: "Mac 2", normalizedURL: "https://Mac.lan")
        let registry = SavedDashboardRegistry(dashboards: [saved, twice])
        XCTAssertEqual(registry.dashboard(atNormalizedURL: "https://mac.lan:443")?.id, saved.id)
        XCTAssertEqual(registry.dashboard(atNormalizedURL: "https://Mac.lan")?.id, twice.id)
        XCTAssertNil(registry.dashboard(atNormalizedURL: "https://mac.lan:8443"))

        var moving = SavedDashboard(id: UUID(), label: "Studio", normalizedURL: "https://studio.lan")
        moving.pendingURL = "https://new.lan"
        XCTAssertEqual(SavedDashboardRegistry(dashboards: [moving]).dashboard(claiming: "https://NEW.lan:443")?.id, moving.id)
    }
}
