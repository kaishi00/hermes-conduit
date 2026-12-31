//
//  AppStateMultiDashboardTests.swift
//  Conduit
//
//  Multi-dashboard switching semantics (#148): adoption, the dashboard-UUID
//  server-change identity, scoped sign-out/remove, and the collision rule
//  that a dashboard's identity is its UUID — never its URL. Auth isolation
//  between dashboards is covered by SavedDashboardRegistryTests; here the
//  focus is AppState behavior.
//

import Combine
import UIKit
import UserNotifications
import XCTest
@testable import Conduit

/// Whether an ask for the scheduled jobs has returned, or a switch is no
/// longer wanted.
@MainActor
private final class ScheduledJobsAskDone {
    var done = false
}

@MainActor
final class AppStateMultiDashboardTests: XCTestCase {

    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var backend: InMemoryKeychainBackend!
    private var createdDashboardIDs: [UUID] = []
    private var avatarsRoot: URL!
    private var legacyAvatarsDirectory: URL!

    override func setUp() {
        super.setUp()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppStateMultiDashboardTests.\(UUID().uuidString)", isDirectory: true)
        avatarsRoot = scratch.appendingPathComponent("profile-avatars", isDirectory: true)
        legacyAvatarsDirectory = scratch.appendingPathComponent("ProfileAvatars", isDirectory: true)
        defaultsSuite = "AppStateMultiDashboardTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
        backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        createdDashboardIDs = []
    }

    override func tearDown() {
        for id in createdDashboardIDs {
            KeychainHelper.clearConnection(dashboardID: id)
            KeychainHelper.clearCredentials(dashboardID: id)
            KeychainHelper.clearCloudflareAccess(dashboardID: id)
            KeychainHelper.clearDashboardCookies(dashboardID: id)
        }
        KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend())
        backend = nil
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: avatarsRoot.deletingLastPathComponent())
        super.tearDown()
    }

    private func track(_ id: UUID) -> UUID {
        createdDashboardIDs.append(id)
        return id
    }

    private func makeAppState(registry: SavedDashboardRegistry) -> AppState {
        AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: makeAppearanceStore()
        )
    }

    private func makeAppearanceStore() -> ProfileAppearanceStore {
        ProfileAppearanceStore(
            defaults: defaults,
            avatarsRoot: avatarsRoot,
            legacyAvatarDirectories: [avatarsRoot, legacyAvatarsDirectory]
        )
    }

    private func photoData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }.pngData()!
    }

    private func dashboard(_ label: String, _ url: String) -> SavedDashboard {
        SavedDashboard(id: UUID(), label: label, normalizedURL: url)
    }

    // MARK: - Busy mode on a profile switch

    /// The rest of a combined group signs in once the chat on screen has
    /// opened: a wait for the bots ahead of that chat (none on hand) reads
    /// them without starting it, and the hook runs once.
    func testTheGroupSignsInOnceTheChatOpenedNotWhenTheBotsAreAwaited() async {
        var reads = 0
        var opened = 0
        let botsRead = ConnectionBotsRead { reads += 1 }
        botsRead.onChatOpened = { opened += 1 }

        await botsRead.value()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(opened, 0, "Waiting for the bots ahead of the chat starts no sign-in")
        XCTAssertFalse(botsRead.ranChatOpenedHook, "The pass after the sync is then the group's first")

        botsRead.chatOpened()
        botsRead.chatOpened()
        await botsRead.value()
        XCTAssertEqual(opened, 1, "Once, when the chat has opened")
        XCTAssertTrue(botsRead.ranChatOpenedHook)
        XCTAssertEqual(reads, 1, "The read itself goes once")
    }

    /// A cancelled read runs no hook, so its connect's pass after the sync
    /// counts as the group's first.
    func testACancelledBotsReadRunsNoChatOpenedHook() async {
        var opened = 0
        let botsRead = ConnectionBotsRead {}
        botsRead.onChatOpened = { opened += 1 }
        botsRead.cancel()
        botsRead.chatOpened()
        await botsRead.value()
        XCTAssertEqual(opened, 0)
        XCTAssertFalse(botsRead.ranChatOpenedHook)
    }

    /// A profile switched to shows the busy mode it last had on this
    /// dashboard at once, before Hermes is asked again (#1443), and Hermes'
    /// own default when it never had one here.
    func testAProfileSwitchedToShowsItsLastBusyModeAtOnce() {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        defaults.set("server-a", forKey: AppState.chatResumeServerIdentityKey)
        defaults.set(BusyInputMode.queue.rawValue, forKey: "\(AppState.busyInputModeCachePrefix)server-a|work")
        defaults.set(BusyInputMode.steer.rawValue, forKey: "\(AppState.busyInputModeCachePrefix)server-b|home")

        appState.setActiveProfileForTesting("work")
        XCTAssertEqual(appState.busyInputMode, .queue)

        appState.setActiveProfileForTesting("home")
        XCTAssertEqual(appState.busyInputMode, .interrupt, "another server's cache is not this one's")
    }

    /// On the Webapp the busy mode is the profile's `display.busy_input_mode`,
    /// which Conduit for desktop reads too; unset is Hermes' Interrupt.
    func testTheWebappsBusyModeIsTheProfilesDisplaySetting() {
        XCTAssertEqual(AppState.profileBusyInputMode(in: ["display": ["busy_input_mode": "steer"]]), .steer)
        XCTAssertEqual(AppState.profileBusyInputMode(in: ["display": ["busy_input_mode": "Queue"]]), .queue)
        XCTAssertEqual(AppState.profileBusyInputMode(in: ["display": [String: Any]()]), .interrupt)
        XCTAssertEqual(AppState.profileBusyInputMode(in: [:]), .interrupt)
    }

    /// Profile discovery can adopt a fallback before the busy-mode read
    /// starts: a client still addressing the profile that went reads nothing
    /// and caches nothing under the new profile's key (issue 1727, #2308).
    func testABusyModeReadForAProfileTheConnectionLeftCommitsNothing() async {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        defaults.set("server-a", forKey: AppState.chatResumeServerIdentityKey)
        let workKey = "\(AppState.busyInputModeCachePrefix)server-a|work"
        defaults.set(BusyInputMode.queue.rawValue, forKey: workKey)
        appState.setActiveProfileForTesting("work")
        appState.busyInputMode = .steer

        let leftClient = HermesClient(
            connection: HermesConnection(baseUrl: "https://hermes.example", ticket: "ticket"),
            profile: "old"
        )
        await appState.loadBusyInputMode(using: leftClient)

        XCTAssertEqual(appState.busyInputMode, .steer, "the read for the profile that went shows nothing")
        XCTAssertEqual(defaults.string(forKey: workKey), BusyInputMode.queue.rawValue, "nor caches under the new profile's key")

        // A client that names no profile addresses the default one, so it
        // too is not the work profile's read.
        let defaultClient = HermesClient(
            connection: HermesConnection(baseUrl: "https://hermes.example", ticket: "ticket"),
            profile: nil
        )
        await appState.loadBusyInputMode(using: defaultClient)
        XCTAssertEqual(appState.busyInputMode, .steer, "a profile-less read is the default profile's")
        XCTAssertEqual(defaults.string(forKey: workKey), BusyInputMode.queue.rawValue)
    }

    /// Issue 3563: a message another device sent to the pane's chat, read
    /// from the store, is placed as the open chat's is: first in a chat
    /// that was empty, onto the chat's own unnumbered row, and not at all
    /// when the chat draws a row numbered after it.
    func testAKeptChatsStoredMessageIsPlacedAsTheOpenChatsIs() throws {
        let (appState, _, _) = heldSwitchFixture()
        let dashboardID = try XCTUnwrap(appState.activeDashboardID)
        func message(_ id: String, _ role: MessageRole, _ text: String, rowId: Int? = nil) -> ChatMessage {
            var message = ChatMessage(id: id, role: role, content: text, timestamp: "1")
            message.rowId = rowId
            return message
        }
        func keep(_ rows: [ChatMessage]) -> BackgroundChat {
            let chat = BackgroundChat(sessionIDs: ["beside"], durableSessionID: "beside", title: "Beside", dashboardID: dashboardID,
                                      profile: appState.activeProfile, isBotChat: false, rows: rows, streamingText: "")
            appState.backgroundChats = [chat]
            appState.besideChatIDs = ["beside"]
            return chat
        }

        let empty = keep([message("think", .reasoning, "Hm")])
        XCTAssertTrue(appState.noteUserMessageInBesideChat(sessionId: "beside", rowId: 3, text: "From my phone", fromStore: true))
        XCTAssertEqual(empty.state.messages.map(\.id), ["user-row-3", "think"], "empty as the turn began: it comes first")

        let sentHere = keep([message("a1", .assistant, "Earlier", rowId: 2), message("local", .user, "From  my phone")])
        XCTAssertTrue(appState.noteUserMessageInBesideChat(sessionId: "beside", rowId: 3, text: "From my phone", after: "local", fromStore: true))
        XCTAssertEqual(sentHere.state.messages.map(\.rowId), [2, 3], "the chat's own row takes Hermes' id")

        let newer = keep([message("a4", .assistant, "Later", rowId: 4)])
        XCTAssertFalse(appState.noteUserMessageInBesideChat(sessionId: "beside", rowId: 3, text: "From my phone", after: "a4", fromStore: true),
                       "not this turn's yet: the read goes on")
        XCTAssertEqual(newer.state.messages.count, 1)
        appState.besideChatIDs = nil
        appState.backgroundChats = []
    }

    /// Issue 3536: on the Webapp the busy mode is read from and saved to
    /// the profile's config, through the dashboard on screen.
    func testTheWebappsBusyModeIsReadAndSavedThroughTheProfilesConfig() async throws {
        let (appState, held, _) = heldSwitchFixture()
        defaults.set("server-a", forKey: AppState.chatResumeServerIdentityKey)
        appState.setActiveProfileForTesting("work")
        let workKey = "\(AppState.busyInputModeCachePrefix)server-a|work"
        let client = HermesClient(
            connection: HermesConnection(baseUrl: "https://hermes.example", ticket: "ticket"),
            profile: "work"
        )
        client.setSessionAuthorityForTesting(true)
        appState.client = client
        func configRequests() -> [HeldDashboardRequests.Sent] { held.sent.filter { $0.path.hasSuffix("/api/config") } }

        // A read applies the profile's value and keeps it under its key.
        let read = Task { await appState.loadBusyInputMode(using: client) }
        try await held.answer(["display": ["busy_input_mode": "queue"]], toPathEnding: "/api/config")
        await read.value
        XCTAssertEqual(appState.busyInputMode, .queue)
        XCTAssertEqual(defaults.string(forKey: workKey), BusyInputMode.queue.rawValue)
        XCTAssertEqual(configRequests().last?.query?.contains("profile=work"), true, configRequests().last?.query ?? "")

        // One a profile switch outdates lands nothing.
        let outdated = Task { await appState.loadBusyInputMode(using: client) }
        for _ in 0..<1_000 where configRequests().count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        appState.setActiveProfileForTesting("home")
        try await held.answer(["display": ["busy_input_mode": "steer"]], toPathEnding: "/api/config")
        await outdated.value
        XCTAssertNotEqual(appState.busyInputMode, .steer, "the read for the profile that went shows nothing")
        XCTAssertEqual(defaults.string(forKey: workKey), BusyInputMode.queue.rawValue)
        appState.setActiveProfileForTesting("work")
        XCTAssertEqual(appState.busyInputMode, .queue)

        // A save PUTs display.busy_input_mode into the profile's config.
        let save = Task { await appState.setBusyInputMode(.steer) }
        try await held.answer(["display": ["busy_input_mode": "queue"], "model": "m"], toPathEnding: "/api/config")
        try await held.answer(["ok": true], toPathEnding: "/api/config")
        let saved = await save.value
        XCTAssertTrue(saved)
        let put = try XCTUnwrap(configRequests().last)
        XCTAssertEqual(put.method, "PUT")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: put.body ?? Data()) as? [String: Any])
        let config = try XCTUnwrap(body["config"] as? [String: Any])
        XCTAssertEqual((config["display"] as? [String: Any])?["busy_input_mode"] as? String, "steer")
        XCTAssertEqual(Array(config.keys), ["display"], "only what changed: another client may have saved the rest since (issue 5282)")
        XCTAssertEqual(body["profile"] as? String, "work")
        XCTAssertEqual(defaults.string(forKey: workKey), BusyInputMode.steer.rawValue)

        // A save that fails puts the previous mode back and says so.
        let failing = Task { await appState.setBusyInputMode(.interrupt) }
        try await held.answer(["display": ["busy_input_mode": "steer"]], toPathEnding: "/api/config")
        try await held.answer(["detail": "down"], toPathEnding: "/api/config", status: 500)
        let failed = await failing.value
        XCTAssertFalse(failed)
        XCTAssertEqual(appState.busyInputMode, .steer)
        XCTAssertNotNil(appState.errorMessage)
    }

    /// Issue 3536 with #3535: a Webapp save cut short by a dashboard switch
    /// puts nothing back and reports nothing on the dashboard switched to.
    func testAWebappBusyModeSaveCutShortByASwitchPutsNothingBack() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        appState.setActiveProfileForTesting("work")
        let client = HermesClient(
            connection: HermesConnection(baseUrl: "https://hermes.example", ticket: "ticket"),
            profile: "work"
        )
        client.setSessionAuthorityForTesting(true)
        appState.client = client
        appState.busyInputMode = .queue

        let save = Task { await appState.setBusyInputMode(.steer) }
        for _ in 0..<1_000 where !held.sent.contains(where: { $0.path.hasSuffix("/api/config") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await appState.switchDashboard(to: vps.id)
        appState.errorMessage = nil
        let modeAfterSwitch = appState.busyInputMode
        try await held.answer(["display": [String: Any]()], toPathEnding: "/api/config")
        let saved = await save.value
        XCTAssertFalse(saved)
        XCTAssertEqual(appState.busyInputMode, modeAfterSwitch, "the switch's mode stands")
        XCTAssertNil(appState.errorMessage, "nothing to report on the dashboard switched to")
        XCTAssertFalse(held.sent.contains(where: { $0.method == "PUT" }), "nothing is written to the old dashboard")
    }

    // MARK: - Agent settings scope

    func testAgentSettingsScopeTellsApartDashboardsWhosePathsDifferInCase() {
        let upper = dashboard("Tenant", "https://hermes.example/Tenant")
        let lower = dashboard("tenant", "https://hermes.example/tenant")
        let registry = SavedDashboardRegistry(activeDashboardID: upper.id, dashboards: [upper, lower])
        let onUpper = makeAppState(registry: registry)
        onUpper.connection = HermesConnection(baseUrl: upper.normalizedURL, ticket: "ticket")
        var lowerRegistry = registry
        lowerRegistry.activeDashboardID = lower.id
        let onLower = makeAppState(registry: lowerRegistry)
        onLower.connection = HermesConnection(baseUrl: lower.normalizedURL, ticket: "ticket")

        // Answers waiting to be sent are kept by this scope: one dashboard's
        // must never go to (and be cleared by) the other.
        XCTAssertNotNil(onUpper.agentSettingsScope)
        XCTAssertNotEqual(onUpper.agentSettingsScope, onLower.agentSettingsScope)
    }

    // MARK: - Names

    func testADashboardOnAnIPAddressTakesItsHermesNameUntilRenamed() {
        let lan = dashboard("192.168.1.5", "http://192.168.1.5:9119")
        let web = dashboard("Furina", "https://furina.milim.dev")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: lan.id, dashboards: [lan, web]))
        appState.noteDashboardHermesName(lan.id, "Studio", hermesID: nil)
        appState.noteDashboardHermesName(web.id, "Raiden", hermesID: nil)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.label, "Studio")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: web.id)?.label, "Furina", "a DNS name keeps its own")
        XCTAssertEqual(SavedDashboardRegistryStore.load()?.dashboard(with: lan.id)?.label, "Studio", "saved")

        appState.renameDashboard(lan.id, to: "  Lab box  ")
        appState.noteDashboardHermesName(lan.id, "Cortana", hermesID: nil)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.label, "Lab box", "a name the person gave stays")
        appState.renameDashboard(web.id, to: "Lab box")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: web.id)?.label, "Lab box", "the person may reuse a name")

        appState.renameDashboard(lan.id, to: "")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.label, "Cortana", "empty goes back to Hermes' name")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.isNamed, false)
        appState.renameDashboard(web.id, to: " ")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: web.id)?.label, "Furina", "and the address's")

        // An edited address drops the old Hermes' name: an unnamed dashboard
        // takes the new address's, a named one keeps the person's.
        appState.renameDashboard(web.id, to: "Lab")
        appState.stageDashboardMove(lan.id, toNormalizedURL: "https://atelier.example.com")
        appState.settlePendingDashboardMove(lan.id)
        appState.stageDashboardMove(web.id, toNormalizedURL: "https://raiden.example.com")
        appState.settlePendingDashboardMove(web.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.label, "Atelier")
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: lan.id)?.hermesName)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: web.id)?.label, "Lab")
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: web.id)?.hermesName)
    }

    func testCombinedDashboardsThatStartAlikeAreNumbered() {
        var first = dashboard("192.168.1.5", "http://192.168.1.5:9119")
        var second = dashboard("192.168.1.6", "http://192.168.1.6:9119")
        first.combined = true
        second.combined = true
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: first.id, dashboards: [first, second]))
        XCTAssertEqual(appState.combinedDashboardBadge(first.id)?.letter, "1")
        XCTAssertEqual(appState.combinedDashboardBadge(second.id)?.letter, "2")
        appState.renameDashboard(second.id, to: "studio")
        XCTAssertEqual(appState.combinedDashboardBadge(first.id)?.letter, "1")
        XCTAssertEqual(appState.combinedDashboardBadge(second.id)?.letter, "S")
        XCTAssertEqual(appState.combinedDashboardBadge(second.id)?.name, "studio")
    }

    // MARK: - Adoption

    func testAdoptDashboardRegistersAndActivatesNewDashboard() {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        let url = "https://mac.tailnet.ts.net"
        let id = appState.adoptDashboard(forNormalizedURL: url)
        track(id)
        XCTAssertEqual(appState.activeDashboardID, id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: id)?.normalizedURL, url)
        // Persisted, not just in-memory.
        let persisted = SavedDashboardRegistryStore.load()
        XCTAssertEqual(persisted?.activeDashboardID, id)
    }

    func testAdoptDashboardResolvesExistingByURLWithoutDuplicates() {
        let existing = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(
            activeDashboardID: existing.id,
            dashboards: [existing]
        ))
        let id = appState.adoptDashboard(forNormalizedURL: "https://mac.tailnet.ts.net")
        XCTAssertEqual(id, existing.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.count, 1)
    }

    func testAdoptDashboardRelabelsLegacyURLIdentityForSameServer() {
        let url = "https://mac.tailnet.ts.net"
        defaults.set(url, forKey: AppState.chatResumeServerIdentityKey)
        let appState = makeAppState(registry: SavedDashboardRegistry())
        let id = appState.adoptDashboard(forNormalizedURL: url)
        track(id)
        XCTAssertEqual(
            defaults.string(forKey: AppState.chatResumeServerIdentityKey),
            id.uuidString
        )
    }

    func testAdoptDashboardDoesNotRelabelIdentityOfAnotherServer() {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        defaults.set("https://other.example.com", forKey: AppState.chatResumeServerIdentityKey)
        let id = appState.adoptDashboard(forNormalizedURL: "https://mac.tailnet.ts.net")
        track(id)
        XCTAssertEqual(
            defaults.string(forKey: AppState.chatResumeServerIdentityKey),
            "https://other.example.com"
        )
    }

    // MARK: - Add a dashboard closed without signing in

    func testClosingAddForgetsTheDashboardAnUnfinishedSignInSaved() throws {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        let flow = LoginFlowModel()
        flow.attach(appState)
        let url = "https://new.example.com"
        flow.noteUnsavedSignIn(at: url)
        // The single sign-on sheet saves the dashboard and its token as it opens.
        let id = track(try XCTUnwrap(appState.resolveDashboardID(forURL: url, registerIfMissing: true)))
        let token = try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "cf-id", clientSecret: "cf-secret"))
        KeychainHelper.saveCloudflareAccess(token, origin: url, dashboardID: id)

        flow.discardUnfinishedDashboards()

        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: id))
        XCTAssertNil(KeychainHelper.loadCloudflareAccess(dashboardID: id, for: url))
    }

    func testClosingAddKeepsDashboardsSavedBeforeOrSignedIn() throws {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        let savedURL = "https://saved.example.com"
        let saved = track(try XCTUnwrap(appState.resolveDashboardID(forURL: savedURL, registerIfMissing: true)))
        let flow = LoginFlowModel()
        flow.attach(appState)
        flow.noteUnsavedSignIn(at: savedURL)
        let signedInURL = "https://signed-in.example.com"
        flow.noteUnsavedSignIn(at: signedInURL)
        let signedIn = track(try XCTUnwrap(appState.resolveDashboardID(forURL: signedInURL, registerIfMissing: true)))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: signedInURL, username: "eric", password: "p", requiresFaceID: false),
            dashboardID: signedIn
        )

        flow.discardUnfinishedDashboards()

        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: saved))
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: signedIn))
    }

    // MARK: - Server-change identity (the boundary)

    func testSameDashboardUUIDIsNotAServerSwitch() {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        let first = appState.prepareChatResumeForConnection(to: mac.normalizedURL, dashboardID: mac.id)
        XCTAssertFalse(first)
        // A reconnect with the same UUID is still not a switch.
        let second = appState.prepareChatResumeForConnection(to: mac.normalizedURL, dashboardID: mac.id)
        XCTAssertFalse(second)
    }

    func testDashboardUUIDChangeIsAServerSwitchEvenWithMatchingURLs() {
        // The collision case: two dashboards that resolve to the same
        // address spelling must still be treated as different servers — the
        // UUID, not the URL, is the identity.
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let b = dashboard("Mac2", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]))
        defaults.set(a.id.uuidString, forKey: AppState.chatResumeServerIdentityKey)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))
        XCTAssertEqual(
            defaults.string(forKey: AppState.chatResumeServerIdentityKey),
            b.id.uuidString
        )
    }

    func testSwitchBackToFirstDashboardRetiresSecondIdentity() {
        // A -> B -> A: the second A connection is a NEW generation, never a
        // continuation of the first.
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let b = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]))
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
    }

    func testEachDashboardKeepsItsDraftsAcrossASwitch() {
        // Issue 2702: opening another combined dashboard's bot switches
        // dashboards, and every unsent draft went with the switch. Drafts
        // are the dashboard's own now: the same profile and id on the other
        // dashboard is another draft.
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let b = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]))
        let onA = ComposerDraftKey(dashboard: a.id, profile: "default", sessionID: "stored-a")
        let sameIDsOnB = ComposerDraftKey(dashboard: b.id, profile: "default", sessionID: "stored-a")
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        appState.composerDraftStore.save(ComposerDraft(text: "half a thought", attachments: []), for: onA)

        // A failed send's words on their way back to A's draft wait for A
        // too; a waiting message's go, since its file brings it back.
        let wordsBack = ComposerRestoreRequest(dashboardID: a.id, key: onA,
                                               draft: ComposerDraft(text: "sent from A", attachments: []),
                                               focuses: false, pending: nil)
        appState.composerRestoreRequests.append(wordsBack)

        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))
        XCTAssertEqual(appState.composerDraftStore.draft(for: onA).text, "half a thought")
        XCTAssertTrue(appState.composerDraftStore.draft(for: sameIDsOnB).isEmpty)
        XCTAssertEqual(appState.composerRestoreRequests.map(\.id), [wordsBack.id])
        XCTAssertFalse(appState.composerDraftKeysAreSameChat(onA, sameIDsOnB))

        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        XCTAssertEqual(appState.composerDraftStore.draft(for: onA).text, "half a thought")

        // Signing out of the dashboard not on screen takes its drafts with
        // it, and leaves the one on screen's.
        appState.composerDraftStore.save(ComposerDraft(text: "B's words", attachments: []), for: sameIDsOnB)
        appState.signOutDashboard(b.id)
        XCTAssertTrue(appState.composerDraftStore.draft(for: sameIDsOnB).isEmpty)
        XCTAssertEqual(appState.composerDraftStore.draft(for: onA).text, "half a thought")

        // A server with no dashboard has no key of its own: its strings
        // could collide, so the drafts clear as before.
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: "https://other.example.com", dashboardID: nil))
        XCTAssertTrue(appState.composerDraftStore.draft(for: onA).isEmpty)
        XCTAssertTrue(appState.composerRestoreRequests.isEmpty)
    }

    func testSigningOutOfTheDashboardOnScreenKeepsTheOthersDrafts() {
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let b = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]))
        let onA = ComposerDraftKey(dashboard: a.id, profile: "default", sessionID: "stored-a")
        let onB = ComposerDraftKey(dashboard: b.id, profile: "default", sessionID: "stored-a")
        appState.composerDraftStore.save(ComposerDraft(text: "A's words", attachments: []), for: onA)
        appState.composerDraftStore.save(ComposerDraft(text: "B's words", attachments: []), for: onB)

        appState.signOutDashboard(a.id)

        XCTAssertTrue(appState.composerDraftStore.draft(for: onA).isEmpty)
        XCTAssertEqual(appState.composerDraftStore.draft(for: onB).text, "B's words")
    }

    func testEachDashboardKeepsTheChatYouLeftThereAcrossASwitch() {
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let b = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]))
        let coordinator = appState.chatResumeCoordinator
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "on-a"), for: "default")

        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))
        // A's chat never reaches B, whose profile has the same name.
        XCTAssertNil(coordinator.lastSessionID(for: "default"))
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "on-b"), for: "default")

        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        XCTAssertEqual(coordinator.lastSessionID(for: "default"), "on-a")
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))
        XCTAssertEqual(coordinator.lastSessionID(for: "default"), "on-b")

        // Removing A takes the chat it kept with it.
        appState.removeDashboard(a.id)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        XCTAssertNil(coordinator.lastSessionID(for: "default"))
    }

    func testSigningOutOrMovingADashboardForgetsTheChatItKept() {
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let b = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a, b]))
        let coordinator = appState.chatResumeCoordinator
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "on-a"), for: "default")
        // A switch selects the target, then connects to it.
        appState.selectDashboardTarget(b.id)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))

        // Signing out of A, set aside, forgets its chat.
        appState.signOutDashboard(a.id)
        appState.selectDashboardTarget(a.id)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        XCTAssertNil(coordinator.lastSessionID(for: "default"))

        // A move of B, set aside, forgets its chat too.
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "on-a-again"), for: "default")
        appState.selectDashboardTarget(b.id)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: b.normalizedURL, dashboardID: b.id))
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "on-b"), for: "default")
        appState.selectDashboardTarget(a.id)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
        appState.stageDashboardMove(b.id, toNormalizedURL: "https://moved.example.com")
        appState.settlePendingDashboardMove(b.id)
        appState.selectDashboardTarget(b.id)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: "https://moved.example.com", dashboardID: b.id))
        XCTAssertNil(coordinator.lastSessionID(for: "default"))

        // And a move of the selected dashboard drops its live set.
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "on-moved"), for: "default")
        appState.stageDashboardMove(b.id, toNormalizedURL: "https://moved-again.example.com")
        appState.settlePendingDashboardMove(b.id)
        XCTAssertNil(coordinator.lastSessionID(for: "default"))
    }

    /// A switch from the Profiles sheet closes it once the switched-to
    /// dashboard is connected, not when the whole switch (its chat list
    /// included) ends; the row says Connecting… only until then.
    func testASwitchsSheetClosesOnceItsDashboardIsConnected() {
        let target = UUID()
        XCTAssertTrue(SavedDashboardsSwitchSection.closesForConnectedSwitch(connected: true, alreadyClosed: false, switchingTo: target, active: target))
        XCTAssertFalse(SavedDashboardsSwitchSection.closesForConnectedSwitch(connected: false, alreadyClosed: false, switchingTo: target, active: target),
                       "not before the socket is up")
        XCTAssertFalse(SavedDashboardsSwitchSection.closesForConnectedSwitch(connected: true, alreadyClosed: false, switchingTo: target, active: UUID()),
                       "another dashboard connecting isn't this switch's")
        XCTAssertFalse(SavedDashboardsSwitchSection.closesForConnectedSwitch(connected: true, alreadyClosed: false, switchingTo: nil, active: target),
                       "no switch from this sheet")
        XCTAssertFalse(SavedDashboardsSwitchSection.closesForConnectedSwitch(connected: true, alreadyClosed: true, switchingTo: target, active: target),
                       "closes once")

        XCTAssertTrue(SavedDashboardRowLabel.showsConnecting(isConnecting: false, isSwitching: true, isConnected: false))
        XCTAssertFalse(SavedDashboardRowLabel.showsConnecting(isConnecting: false, isSwitching: true, isConnected: true),
                       "connected while the switch still reads its chat list")
        XCTAssertTrue(SavedDashboardRowLabel.showsConnecting(isConnecting: true, isSwitching: false, isConnected: false))
        XCTAssertFalse(SavedDashboardRowLabel.showsConnecting(isConnecting: false, isSwitching: false, isConnected: true))
    }

    func testDashboardIdentityNeverCollidesWithURLOfAnotherServer() {
        // A dashboard UUID and a URL-shaped identity are disjoint: switching
        // between dashboard-scoped and URL-scoped connections is a server
        // change in both directions.
        let a = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: a.id, dashboards: [a]))
        defaults.set(a.id.uuidString, forKey: AppState.chatResumeServerIdentityKey)
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: "https://other.example.com", dashboardID: nil))
        XCTAssertTrue(appState.prepareChatResumeForConnection(to: a.normalizedURL, dashboardID: a.id))
    }

    func testUnparseableURLWithoutDashboardIdentityIsRejectedWithoutWrites() {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        defaults.set("https://previous.example.com", forKey: AppState.chatResumeServerIdentityKey)
        XCTAssertFalse(appState.prepareChatResumeForConnection(to: "not a url", dashboardID: nil))
        XCTAssertEqual(
            defaults.string(forKey: AppState.chatResumeServerIdentityKey),
            "https://previous.example.com"
        )
    }

    // MARK: - Switching

    func testSwitchToDashboardWithoutAuthSelectsTargetAndPresentsSignIn() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))

        await appState.switchDashboard(to: vps.id)

        // The target is selected BEFORE connecting, so a failed switch leaves
        // it selected; no other dashboard is auto-connected.
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertTrue(appState.showLogin)
        XCTAssertNil(appState.connection)
        // Still saved.
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: mac.id))
        // The sign-in seeds the target's own address.
        XCTAssertEqual(appState.lastDashboardURL, vps.normalizedURL)
    }

    /// Issue 2566: a dashboard switch closes the pane and every chat
    /// window; an idle followed chat there is let go, a running one stays
    /// followed.
    func testADashboardSwitchClosesThePaneAndChatWindows() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        func kept(_ id: String, running: Bool) -> BackgroundChat {
            let state = ChatState()
            state.messages = [ChatMessage(id: "r-\(id)", role: .assistant, content: "Hi", timestamp: "1")]
            state.turnState = running ? .running : .idle
            return BackgroundChat(sessionIDs: [id], durableSessionID: id, title: id, dashboardID: mac.id,
                                  profile: appState.activeProfile, isBotChat: false, state: state)
        }
        appState.backgroundChats = [kept("pane", running: false), kept("idle", running: false), kept("busy", running: true)]
        appState.besideChatIDs = ["pane"]
        appState.windowChatIDs = [["idle"], ["busy"]]

        await appState.switchDashboard(to: vps.id)

        XCTAssertNil(appState.besideChatIDs)
        XCTAssertTrue(appState.windowChatIDs.isEmpty)
        XCTAssertEqual(appState.backgroundChats.map(\.sessionIDs), [["busy"]], "Only the reply still coming stays followed")
    }

    /// Issue 5240: the switch closes the connection a floated live card is
    /// updated through, so the card goes too. The target's own card stays.
    func testADashboardSwitchTakesDownTheFloatingCardOfTheOneLeft() async throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status", "title": "Deploy", "live": "deploy",
            "status": ["state": "Step 1", "phase": "active"],
        ]]).first)
        for (owner, stays) in [(mac.id, false), (vps.id, true)] {
            let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
            addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
            appState.floatingLiveCard.float(
                card, dashboardID: owner, profile: "default", sessionID: "s1", sessionIDs: ["s1"], durableSessionID: "s1"
            )
            await appState.switchDashboard(to: vps.id)
            XCTAssertEqual(appState.floatingLiveCard.active != nil, stays)
        }
    }

    func testSwitchToUnknownDashboardIsInert() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        appState.showLogin = false

        await appState.switchDashboard(to: UUID())

        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertFalse(appState.showLogin)
    }

    func testSwitchToAlreadyActiveConnectedDashboardIsNoOp() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        appState.isConnected = true
        appState.showLogin = false

        await appState.switchDashboard(to: mac.id)

        XCTAssertFalse(appState.showLogin)
        XCTAssertEqual(appState.activeDashboardID, mac.id)
    }

    func testSwitchWithSavedCredentialsRestoresThroughCredentialPath() async {
        // A dashboard with scoped reusable credentials signs in WITHOUT the
        // login card: the credential restore path runs. The auth itself
        // cannot succeed against a closed loopback port, and the failure
        // falls back to the login surface — but the target stayed selected
        // and the login card is seeded with the dashboard's own address.
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let loopback = dashboard("Local", "http://127.0.0.1:1")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, loopback]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(
                baseURL: "http://127.0.0.1:1",
                username: "hermes",
                password: "unused",
                requiresFaceID: false
            ),
            dashboardID: loopback.id
        )

        await appState.switchDashboard(to: loopback.id)

        XCTAssertEqual(appState.activeDashboardID, loopback.id)
        XCTAssertNotNil(appState.lastConnectionFailure)
        XCTAssertTrue(appState.showLogin)
        XCTAssertEqual(appState.lastDashboardURL, loopback.normalizedURL)
    }

    // MARK: - An address edited in Settings

    /// What the Settings Connection page does when its tested setup is applied.
    @discardableResult
    private func applyFromSettings(
        _ result: ConnectionSetupResult,
        to appState: AppState,
        currentURL: String
    ) -> ConnectionSetupApplication {
        let plan = ConnectionSetupApplication.plan(
            result: result,
            currentDashboardURL: currentURL,
            savedCredentials: appState.savedCredentialsForDashboard(at: currentURL),
            savedCloudflareAccess: appState.dashboardScopedCloudflareAccess(for: currentURL)
        )
        plan.perform(appState: appState)
        return plan
    }

    func testAnEditedAddressKeepsItsDashboardAndWaitsForTheNextReconnect() {
        let home = dashboard("Home", "https://old.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: home.normalizedURL, username: "eric", password: "old", requiresFaceID: false),
            dashboardID: home.id
        )
        KeychainHelper.saveConnection(HermesConnection(baseUrl: home.normalizedURL, ticket: "live"), dashboardID: home.id)
        appState.isConnected = true

        applyFromSettings(
            ConnectionSetupResult(serverURL: "https://new.example.test", username: "eric", password: "next"),
            to: appState,
            currentURL: home.normalizedURL
        )

        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [home.id], "No second dashboard")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: home.id)?.password, "next")
        // The session in use keeps its address and saved ticket.
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, home.normalizedURL)
        XCTAssertNotNil(KeychainHelper.loadConnection(dashboardID: home.id))
    }

    func testTheNextLaunchMovesTheDashboardWithItsCloudflareToken() {
        let home = dashboard("Home", "https://hermes.example.test/old")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: home.normalizedURL, ticket: "old"), dashboardID: home.id)
        let access = CloudflareAccessCredentials(clientID: "id", clientSecret: "secret")
        KeychainHelper.saveCloudflareAccess(access, origin: home.normalizedURL, dashboardID: home.id)

        applyFromSettings(
            ConnectionSetupResult(serverURL: "https://hermes.example.test/new", username: "", password: ""),
            to: appState,
            currentURL: home.normalizedURL
        )
        // The token still opens the address in use until the move.
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: home.id, for: home.normalizedURL), access)

        // The next launch reads the move back from the saved registry.
        let relaunched = makeAppState(registry: SavedDashboardRegistryStore.load() ?? SavedDashboardRegistry())
        relaunched.loadSavedConnection()

        XCTAssertEqual(relaunched.savedDashboardRegistry.dashboards.map(\.id), [home.id])
        XCTAssertEqual(relaunched.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, "https://hermes.example.test/new")
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: home.id, for: "https://hermes.example.test/new"), access)
        // The old address's ticket can't reconnect at the new one.
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: home.id))
        XCTAssertTrue(relaunched.showLogin)
        XCTAssertEqual(relaunched.lastDashboardURL, "https://hermes.example.test/new")
    }

    func testSelectingADashboardWordsPluginAsksWithItsLastReportedManager() {
        let home = dashboard("Home", "https://home.example.test")
        let farm = dashboard("Farm", "https://farm.example.test")
        NotifierPluginStatus.Remembered.remember("Family farm", for: farm.id, in: defaults)
        addTeardownBlock { PluginUpdateAsk.setActive(managedBy: nil) }
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, farm]))
        XCTAssertNil(PluginUpdateAsk.managedBy)
        appState.selectDashboardTarget(farm.id)
        XCTAssertEqual(PluginUpdateAsk.managedBy, "Family farm")
        appState.selectDashboardTarget(home.id)
        XCTAssertNil(PluginUpdateAsk.managedBy)
    }

    func testSettingsListsTheSwitchedToDashboardsPluginPagesBeforeItsPluginAnswers() {
        let home = dashboard("Home", "https://home.example.test")
        let farm = dashboard("Farm", "https://farm.example.test")
        NotifierPluginStatus.Remembered.remember(
            .reported(version: "0.170.2", capabilities: [PulseClient.capability, "hermes-calls"]),
            for: farm.id, in: defaults
        )
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, farm]))
        // Home's plugin never said: nothing is listed ahead of its answer.
        XCTAssertFalse(appState.settingsListsPluginPage(false, capability: PulseClient.capability))

        appState.selectDashboardTarget(farm.id)
        XCTAssertEqual(appState.notifierPlugin.state, .unknown)
        XCTAssertTrue(appState.settingsListsPluginPage(appState.showsPulseSettings, capability: PulseClient.capability))
        XCTAssertTrue(appState.settingsListsPluginPage(appState.supportsHermesCalls, capability: "hermes-calls"))
        XCTAssertFalse(appState.settingsListsPluginPage(appState.canLinkRooms, capability: RoomLinksClient.capability))

        // Its answer decides from then on, and is kept for next time.
        appState.applyNotifierPluginReport(["ok": true, "version": "0.170.3", "capabilities": ["hermes-calls"], "name": "Barn"])
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: farm.id)?.hermesName, "Barn", "the report brings its Hermes' name")
        XCTAssertFalse(appState.settingsListsPluginPage(appState.showsPulseSettings, capability: PulseClient.capability))
        XCTAssertTrue(appState.settingsListsPluginPage(appState.supportsHermesCalls, capability: "hermes-calls"))
        XCTAssertEqual(NotifierPluginStatus.Remembered.capabilities(for: farm.id, in: defaults), ["hermes-calls"])

        // A plugin without the route forgets what it served.
        NotifierPluginStatus.Remembered.remember(.predatesCapabilities, for: farm.id, in: defaults)
        XCTAssertEqual(NotifierPluginStatus.Remembered.capabilities(for: farm.id, in: defaults), [])

        // A removed dashboard's goes with it.
        NotifierPluginStatus.Remembered.remember(.reported(version: nil, capabilities: ["pulse"]), for: home.id, in: defaults)
        appState.removeDashboard(home.id)
        XCTAssertEqual(NotifierPluginStatus.Remembered.capabilities(for: home.id, in: defaults), [])
    }

    func testSwitchingBackMovesTheDashboardAndForgetsThePasswordForTheOldAddress() async {
        let home = dashboard("Home", "http://127.0.0.1:1")
        let work = dashboard("Work", "https://work.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, work]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: home.normalizedURL, username: "eric", password: "old", requiresFaceID: false),
            dashboardID: home.id
        )

        applyFromSettings(
            ConnectionSetupResult(serverURL: "http://127.0.0.1:2", username: "", password: ""),
            to: appState,
            currentURL: home.normalizedURL
        )
        // Drafts kept through the switches: the old address's go with the
        // move, since the new host's ids may match them.
        let homeDraft = ComposerDraftKey(dashboard: home.id, profile: "default", sessionID: "s1")
        let workDraft = ComposerDraftKey(dashboard: work.id, profile: "default", sessionID: "s1")
        appState.composerDraftStore.save(ComposerDraft(text: "old host's words", attachments: []), for: homeDraft)
        appState.composerDraftStore.save(ComposerDraft(text: "work's words", attachments: []), for: workDraft)
        appState.selectDashboardTarget(work.id)
        await appState.switchDashboard(to: home.id)
        XCTAssertTrue(appState.composerDraftStore.draft(for: homeDraft).isEmpty)
        XCTAssertEqual(appState.composerDraftStore.draft(for: workDraft).text, "work's words")

        XCTAssertEqual(appState.activeDashboardID, home.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [home.id, work.id])
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, "http://127.0.0.1:2")
        // The setup applied had no password: the old address's one is not
        // sent to the new address.
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: home.id))
        XCTAssertTrue(appState.showLogin)
        XCTAssertEqual(appState.lastDashboardURL, "http://127.0.0.1:2")
    }

    func testAReconnectAtTheEditedAddressIsTheSameDashboard() {
        let home = dashboard("Home", "https://old.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]))

        applyFromSettings(
            ConnectionSetupResult(serverURL: "https://new.example.test", username: "", password: ""),
            to: appState,
            currentURL: home.normalizedURL
        )

        XCTAssertEqual(appState.adoptDashboard(forNormalizedURL: "https://new.example.test"), home.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [home.id])
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, "https://new.example.test")
    }

    func testAddingADashboardAtTheEditedAddressLeavesTheOldOneWhereItIs() {
        let home = dashboard("Home", "https://old.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: home.normalizedURL, username: "eric", password: "old", requiresFaceID: false),
            dashboardID: home.id
        )
        appState.isConnected = true

        applyFromSettings(
            ConnectionSetupResult(serverURL: "https://new.example.test", username: "eric", password: "next"),
            to: appState,
            currentURL: home.normalizedURL
        )
        // Add a dashboard, while Home is in use.
        let added = appState.resolveDashboardID(forURL: "https://new.example.test", registerIfMissing: true)

        XCTAssertNotNil(added)
        XCTAssertNotEqual(added, home.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, home.normalizedURL)
        XCTAssertEqual(appState.activeDashboardID, home.id)
        // The password saved for the move would send Home's next sign-in to
        // the added dashboard.
        XCTAssertNotEqual(KeychainHelper.loadCredentials(dashboardID: home.id)?.baseURL, "https://new.example.test")
    }

    // MARK: - A host that changed scheme (issue 4176)

    func testAHostNowOnHTTPSIsTheSameDashboardWithWhatItKept() {
        var foo = dashboard("Foo", "http://127.0.0.1:9119")
        foo.combined = true
        foo.named = true
        let bar = dashboard("Bar", "https://bar.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: bar.id, dashboards: [foo, bar]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: foo.normalizedURL, username: "eric", password: "kept", requiresFaceID: false),
            dashboardID: foo.id
        )
        defer { KeychainHelper.clearCredentials(dashboardID: foo.id) }
        let draft = ComposerDraftKey(dashboard: foo.id, profile: "default", sessionID: "s1")
        appState.composerDraftStore.save(ComposerDraft(text: "half a thought", attachments: []), for: draft)

        // Repair, the sign-in screen and Add Dashboard all register the
        // address they sign in at.
        let signedIn = appState.resolveDashboardID(forURL: "https://127.0.0.1:9119", registerIfMissing: true)

        XCTAssertEqual(signedIn, foo.id, "The address on https is Foo, not a Foo 2")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [foo.id, bar.id])
        let moved = appState.savedDashboardRegistry.dashboard(with: foo.id)
        XCTAssertEqual(moved?.normalizedURL, "https://127.0.0.1:9119")
        XCTAssertNil(moved?.pendingURL)
        XCTAssertEqual(moved?.label, "Foo")
        XCTAssertEqual(moved?.isCombined, true, "It stays in the combined group")
        let credentials = KeychainHelper.loadCredentials(dashboardID: foo.id)
        XCTAssertEqual(credentials?.baseURL, "https://127.0.0.1:9119")
        XCTAssertEqual(credentials?.password, "kept")
        XCTAssertEqual(appState.composerDraftStore.draft(for: draft).text, "half a thought", "The same Hermes keeps its drafts")
        XCTAssertEqual(appState.adoptDashboard(forNormalizedURL: "https://127.0.0.1:9119"), foo.id)
    }

    func testRemovingTheDuplicateThenSigningInOnHTTPSDoesNotBringItBack() {
        let foo = dashboard("Foo", "http://127.0.0.1:9119")
        let bar = dashboard("Bar", "https://bar.example.test")
        // What a build before the fix left: Foo 2 on https beside Foo.
        let duplicate = dashboard("Foo 2", "https://127.0.0.1:9119")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: bar.id, dashboards: [foo, bar, duplicate]))
        // While both are saved, neither is the other's.
        XCTAssertEqual(appState.resolveDashboardID(forURL: "https://127.0.0.1:9119", registerIfMissing: true), duplicate.id)
        XCTAssertNil(appState.dashboardChangingScheme(to: "https://127.0.0.1:9119"))

        appState.removeDashboard(duplicate.id)
        let signedIn = appState.adoptDashboard(forNormalizedURL: "https://127.0.0.1:9119")

        XCTAssertEqual(signedIn, foo.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [foo.id, bar.id])
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: foo.id)?.normalizedURL, "https://127.0.0.1:9119")
    }

    func testAnotherPortOrTheDashboardInUseIsADashboardOfItsOwn() {
        let foo = dashboard("Foo", "http://127.0.0.1:9119")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: foo.id, dashboards: [foo]))

        // Another port on the host may be another Hermes.
        let other = appState.resolveDashboardID(forURL: "https://127.0.0.1:8443", registerIfMissing: true)
        XCTAssertNotNil(other)
        XCTAssertNotEqual(other, foo.id)

        // The session in use never moves under itself.
        appState.isConnected = true
        let added = appState.resolveDashboardID(forURL: "https://127.0.0.1:9119", registerIfMissing: true)
        XCTAssertNotNil(added)
        XCTAssertNotEqual(added, foo.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: foo.id)?.normalizedURL, "http://127.0.0.1:9119")
    }

    func testRespellingADashboardsOwnAddressMovesItThere() {
        let mac = dashboard("Mac", "https://mac.lan")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        appState.noteDashboardHermesName(mac.id, "Studio", hermesID: nil)
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "https://Mac.lan", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: mac.id
        )

        // Its own address, spelled another way, isn't another dashboard's,
        // and a password saved under a third spelling goes with it.
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://mac.lan:443")
        appState.settlePendingDashboardMove(mac.id)

        let moved = appState.savedDashboardRegistry.dashboard(with: mac.id)
        XCTAssertEqual(moved?.normalizedURL, "https://mac.lan:443")
        XCTAssertNil(moved?.pendingURL)
        XCTAssertEqual(moved?.hermesName, "Studio", "the same Hermes")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id)?.password, "s3cret")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id)?.baseURL, "https://mac.lan:443")
    }

    func testAThirdSpellingsPasswordMovesToHTTPS() {
        let lan = dashboard("Lab", "http://192.168.1.10")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: lan.id, dashboards: [lan]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "http://192.168.1.10:80", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: lan.id
        )

        appState.stageDashboardMove(lan.id, toNormalizedURL: "https://192.168.1.10")
        appState.settlePendingDashboardMove(lan.id)

        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.normalizedURL, "https://192.168.1.10")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: lan.id)?.password, "s3cret")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: lan.id)?.baseURL, "https://192.168.1.10")
    }

    func testAPasswordThatCantMoveToHTTPSIsntLeftOnHTTP() {
        let lan = dashboard("Lab", "http://192.168.1.10")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: lan.id, dashboards: [lan]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "http://192.168.1.10:80", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: lan.id
        )
        backend.failingAccounts = [KeychainHelper.scopedAccount("hermes-conduit.credentials.v1", dashboardID: lan.id)]
        defer { backend.failingAccounts = [] }

        appState.stageDashboardMove(lan.id, toNormalizedURL: "https://192.168.1.10")
        appState.settlePendingDashboardMove(lan.id)

        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lan.id)?.normalizedURL, "https://192.168.1.10")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: lan.id), "Not sent to the old address over http")
    }

    /// Issue 4852: within one server, a password the Keychain won't write at
    /// the new spelling stays where it was, and the move waits for the next
    /// sign-in instead of signing the dashboard out of it.
    func testAPasswordTheKeychainWontMoveWithinOneServerStaysAndTheMoveWaits() {
        let mac = dashboard("Mac", "https://mac.lan")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        let password = DashboardCredentials(baseURL: "https://mac.lan", username: "hermes", password: "s3cret", requiresFaceID: false)
        KeychainHelper.saveCredentials(password, dashboardID: mac.id)
        let session = HermesConnection(baseUrl: "https://mac.lan", ticket: "ticket")
        KeychainHelper.saveConnection(session, dashboardID: mac.id)
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://mac.lan:443")
        backend.failingAccounts = [KeychainHelper.scopedAccount("hermes-conduit.credentials.v1", dashboardID: mac.id)]
        defer { backend.failingAccounts = [] }

        appState.settlePendingDashboardMove(mac.id)

        let waiting = appState.savedDashboardRegistry.dashboard(with: mac.id)
        XCTAssertEqual(waiting?.normalizedURL, "https://mac.lan")
        XCTAssertEqual(waiting?.pendingURL, "https://mac.lan:443", "still staged")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id), password, "the password stays")
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: mac.id)?.ticket, "ticket", "and so does its sign-in")

        backend.failingAccounts = []
        appState.settlePendingDashboardMove(mac.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.normalizedURL, "https://mac.lan:443")
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: mac.id)?.pendingURL)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id)?.password, "s3cret")
    }

    /// Issue 4851: editing a staged move to another spelling of the same
    /// server keeps the password saved for it; so does staging the
    /// dashboard's own server spelled another way.
    func testRespellingAStagedMoveKeepsItsPassword() {
        let mac = dashboard("Mac", "https://mac.lan")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        let password = DashboardCredentials(baseURL: "https://mac.lan:443", username: "hermes", password: "s3cret", requiresFaceID: false)
        KeychainHelper.saveCredentials(password, dashboardID: mac.id)
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://mac.lan:443")

        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://Mac.lan")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id), password, "the same server")

        // A move to another server still drops the password saved for the
        // move it replaces.
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://studio.lan")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id), password, "saved for the server it's on")
        let elsewhere = DashboardCredentials(baseURL: "https://studio.lan", username: "hermes", password: "other", requiresFaceID: false)
        KeychainHelper.saveCredentials(elsewhere, dashboardID: mac.id)
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://lab.lan")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: mac.id), "saved for a move called off")
    }

    /// A move to another server, respelled after Settings saved its
    /// password, settles with that password at the spelling it moved to.
    func testARespelledMoveToAnotherServerSettlesWithItsPassword() {
        let mac = dashboard("Mac", "https://mac.lan")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://studio.lan")
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "https://studio.lan", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: mac.id
        )
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://Studio.lan")

        appState.settlePendingDashboardMove(mac.id)

        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.normalizedURL, "https://Studio.lan")
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: mac.id)?.pendingURL)
        let saved = KeychainHelper.loadCredentials(dashboardID: mac.id)
        XCTAssertEqual(saved?.password, "s3cret", "the password saved for the move survives")
        XCTAssertEqual(saved?.baseURL, "https://Studio.lan")
    }

    /// The same move, with the Keychain refusing the respelled password:
    /// the move waits, still staged, with the password and its sign-in.
    func testARespelledMoveWhosePasswordWontMoveWaits() {
        let mac = dashboard("Mac", "https://mac.lan")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://studio.lan")
        let password = DashboardCredentials(baseURL: "https://studio.lan", username: "hermes", password: "s3cret", requiresFaceID: false)
        KeychainHelper.saveCredentials(password, dashboardID: mac.id)
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://Studio.lan")
        backend.failingAccounts = [KeychainHelper.scopedAccount("hermes-conduit.credentials.v1", dashboardID: mac.id)]
        defer { backend.failingAccounts = [] }

        appState.settlePendingDashboardMove(mac.id)

        let waiting = appState.savedDashboardRegistry.dashboard(with: mac.id)
        XCTAssertEqual(waiting?.normalizedURL, "https://mac.lan")
        XCTAssertEqual(waiting?.pendingURL, "https://Studio.lan", "still staged")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: mac.id), password, "the password stays")
    }

    /// Issue 4851: moves staged onto an address another dashboard took are
    /// called off however they spell it, with the passwords saved for them.
    func testMovesOntoATakenAddressAreCalledOffHoweverTheySpellIt() {
        let mac = dashboard("Mac", "https://mac.lan")
        let lab = dashboard("Lab", "https://lab.lan")
        let vps = dashboard("VPS", "https://vps.example")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, lab, vps]))
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://vps.example:443")
        appState.stageDashboardMove(lab.id, toNormalizedURL: "https://VPS.example")
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "https://VPS.example", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: lab.id
        )

        appState.settlePendingDashboardMove(mac.id)

        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: mac.id)?.pendingURL)
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: lab.id)?.pendingURL)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: lab.id)?.normalizedURL, "https://lab.lan")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: lab.id), "saved for the move called off")
    }

    /// Greptile on #4886: the dashboard already at a taken address keeps its
    /// own respelling and its password when another's move there is called off.
    func testTheDashboardAtATakenAddressKeepsItsOwnRespelling() {
        let mac = dashboard("Mac", "https://mac.lan")
        let vps = dashboard("VPS", "https://vps.example")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        appState.stageDashboardMove(vps.id, toNormalizedURL: "https://VPS.example:443")
        let password = DashboardCredentials(baseURL: "https://VPS.example:443", username: "hermes", password: "s3cret", requiresFaceID: false)
        KeychainHelper.saveCredentials(password, dashboardID: vps.id)
        appState.stageDashboardMove(mac.id, toNormalizedURL: "https://vps.example")

        appState.settlePendingDashboardMove(mac.id)

        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: mac.id)?.pendingURL)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: vps.id)?.pendingURL, "https://VPS.example:443")
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: vps.id), password)
    }

    private func appWithRefusedSession() throws -> (AppState, UUID) {
        KeychainHelper.saveConnection(HermesConnection(baseUrl: "https://mac.example.com", ticket: "legacy"))
        KeychainHelper.saveDashboardCookies(Data("legacy".utf8))
        backend.failingAccountPrefixes = ["hermes-conduit.connection.v1.", "hermes-conduit.dashboard-cookies.v1."]
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = track(try XCTUnwrap(registry.activeDashboardID))
        XCTAssertNotNil(registry.dashboard(with: id)?.pendingLegacySession)
        backend.failingAccountPrefixes = []
        return (makeAppState(registry: registry), id)
    }

    func testSignOutCancelsSessionRetryEvenWhenLegacyDeletesFail() throws {
        let (app, id) = try appWithRefusedSession()
        backend.failingDeletes = ["hermes-conduit.connection.v1", "hermes-conduit.dashboard-cookies.v1"]
        app.disconnect()
        XCTAssertNotNil(KeychainHelper.loadConnection())
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        XCTAssertNil(SavedDashboardRegistryStore.load()?.dashboard(with: id)?.pendingLegacySession)
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: id))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
    }

    func testSignOutSurvivesRefusedRegistrySaveAndRefusedLegacyDeletes() throws {
        let (app, id) = try appWithRefusedSession()
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        backend.failingDeletes = ["hermes-conduit.connection.v1", "hermes-conduit.dashboard-cookies.v1"]
        app.disconnect()
        XCTAssertNotNil(SavedDashboardRegistryStore.load()?.dashboard(with: id)?.pendingLegacySession)
        XCTAssertNotNil(KeychainHelper.loadConnection())
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        backend.failingAccounts = []
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: id))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
    }

    func testSignOutVetoSurvivesAnUncommittedMigrationAndANewDashboardID() throws {
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        let (app, _) = try appWithRefusedSession()
        backend.failingDeletes = ["hermes-conduit.connection.v1", "hermes-conduit.dashboard-cookies.v1"]
        app.disconnect()
        XCTAssertNil(SavedDashboardRegistryStore.load())
        XCTAssertNotNil(KeychainHelper.loadConnection())
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        backend.failingAccounts = []
        backend.failingDeletes = []
        let reloaded = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertTrue(reloaded.dashboards.isEmpty, "The cancelled ticket must not create a new owner")
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        XCTAssertNil(defaults.object(forKey: SavedDashboardMigrator.cancelledSessionKey))
    }

    func testCookieVetoSurvivesAnUncommittedMigrationWithoutDiscardingTheTicket() throws {
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        let (app, id) = try appWithRefusedSession()
        backend.failingDeletes = ["hermes-conduit.dashboard-cookies.v1"]
        app.clearDashboardCookiesIncludingLegacy(id)
        XCTAssertNil(SavedDashboardRegistryStore.load())
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        backend.failingAccounts = []
        backend.failingDeletes = []
        let reloaded = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let newID = track(try XCTUnwrap(reloaded.activeDashboardID))
        XCTAssertNotEqual(id, newID)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: newID)?.ticket, "legacy")
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: newID))
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
    }

    func testCookieVetoSuppressesOnlyTheMirrorOnACommittedRow() throws {
        let (app, id) = try appWithRefusedSession()
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        backend.failingDeletes = ["hermes-conduit.dashboard-cookies.v1"]
        app.clearDashboardCookiesIncludingLegacy(id)
        XCTAssertEqual(SavedDashboardRegistryStore.load()?.dashboard(with: id)?.pendingLegacySession?.cookies, true)
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        backend.failingAccounts = []
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "legacy")
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
        XCTAssertNil(defaults.object(forKey: SavedDashboardMigrator.cancelledCookiesKey))
    }

    func testClearingCookiesLeavesOnlyTheTicketToRetry() throws {
        let (app, id) = try appWithRefusedSession()
        backend.failingDeletes = ["hermes-conduit.dashboard-cookies.v1"]
        app.clearDashboardCookiesIncludingLegacy(id)
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "legacy")
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: id))
    }

    private let removedLegacyAccounts: Set<String> = [
        "hermes-conduit.connection.v1", "hermes-conduit.dashboard-cookies.v1",
        "hermes-conduit.credentials.v1", "hermes-conduit.cloudflare-access.v1"
    ]

    private func removalWithRefusedDeletes() throws -> (AppState, UUID) {
        let (app, id) = try appWithRefusedSession()
        // Model password and Cloudflare copies that also failed to land.
        KeychainHelper.saveCredentials(DashboardCredentials(
            baseURL: "https://MAC.example.com:443", username: "fixture", password: "old", requiresFaceID: false
        ))
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "fixture", clientSecret: "old")),
            origin: "https://mac.example.com"
        )
        backend.failingDeletes = removedLegacyAccounts
        return (app, id)
    }

    func testRemovalCannotRemigrateAfterRefusedLegacyDeletes() throws {
        let (app, id) = try removalWithRefusedDeletes()
        XCTAssertTrue(app.removeDashboard(id))
        XCTAssertTrue(try XCTUnwrap(SavedDashboardRegistryStore.load()).dashboards.isEmpty)
        XCTAssertNotNil(KeychainHelper.loadConnection())
        XCTAssertNotNil(KeychainHelper.loadCredentials())
        backend.failingDeletes = []
        let next = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(next.activeDashboardID)
        XCTAssertTrue(next.dashboards.isEmpty)
        for row in next.dashboards {
            XCTAssertNil(KeychainHelper.loadConnection(dashboardID: row.id))
        }
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        XCTAssertNil(KeychainHelper.loadCredentials())
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord())
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
    }

    func testRemovalRetriesLegacyCleanupWithoutAdoptingIntoFreshSignIn() throws {
        let (app, id) = try removalWithRefusedDeletes()
        backend.unreadableAccounts = ["hermes-conduit.credentials.v1"]
        XCTAssertTrue(app.removeDashboard(id))
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        backend.unreadableAccounts = []
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        let url = "https://mac.example.com"
        let fresh = track(app.registerDashboard(forNormalizedURL: url))
        XCTAssertNotEqual(fresh, id)
        app.retrySignInFromBackground() // newly registered, not yet active
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: url, ticket: "fresh"), dashboardID: fresh)
        let next = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(next.dashboards.map(\.id), [fresh])
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadDashboardCookies(dashboardID: fresh))
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: fresh)?.ticket, "fresh")
        XCTAssertNil(KeychainHelper.loadCredentials())
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(defaults.object(forKey: SavedDashboardMigrator.cancelledSessionKey))
        XCTAssertNil(SavedDashboardRegistryStore.load()?.removedLegacyAddresses)
    }

    func testRemovingAnotherDashboardDoesNotVetoLegacyAdoption() throws {
        let other = dashboard("Other", "https://mac.example.com:8443")
        let removed = dashboard("Mac", "https://mac.example.com")
        let app = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: other.id, dashboards: [removed, other]))
        KeychainHelper.saveCredentials(DashboardCredentials(
            baseURL: other.normalizedURL, username: "fixture", password: "other", requiresFaceID: false
        ))
        XCTAssertTrue(app.removeDashboard(removed.id))
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: other.id)?.password, "other")
    }

    func testRemovalOfInactiveLegacyOwnerPreservesOtherDashboard() throws {
        let (original, id) = try removalWithRefusedDeletes()
        let other = dashboard("Other", "https://other.example.com")
        let owner = try XCTUnwrap(original.savedDashboardRegistry.dashboard(with: id))
        let app = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: other.id, dashboards: [owner, other]))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: other.normalizedURL, ticket: "other"), dashboardID: other.id)
        XCTAssertTrue(app.removeDashboard(id))
        let next = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(next.activeDashboardID, other.id)
        XCTAssertEqual(next.dashboards.map(\.id), [other.id])
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: other.id)?.ticket, "other")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: other.id))
        backend.failingDeletes = []
        XCTAssertTrue(app.removeDashboard(other.id))
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
    }

    func testRemovedPasswordDoesNotDiscardAnotherListenersCloudflareToken() throws {
        let (app, id) = try removalWithRefusedDeletes()
        let other = "https://other.example.com"
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "other", clientSecret: "fixture")), origin: other
        )
        XCTAssertTrue(app.removeDashboard(id))
        backend.failingDeletes = []
        backend.failingAccountPrefixes = ["hermes-conduit.cloudflare-access.v1."]
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertEqual(KeychainHelper.loadCloudflareKeychainRecord()?.origin, other)
        backend.failingAccountPrefixes = []
        let otherID = track(app.registerDashboard(forNormalizedURL: other))
        app.retrySignInFromBackground()
        XCTAssertEqual(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: otherID)?.clientID, "other")
    }

    func testUnreadableRegistryCannotBypassOrOverwriteRemoval() throws {
        let (app, id) = try removalWithRefusedDeletes()
        XCTAssertTrue(app.removeDashboard(id))
        backend.unreadableAccounts = [KeychainHelper.dashboardRegistryAccount]
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertFalse(SavedDashboardRegistryStore.save(SavedDashboardRegistry()))
        backend.unreadableAccounts = []
        backend.failingDeletes = []
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertNil(KeychainHelper.loadCredentials())
    }

    func testRemovalVetoIsInFirstCommittedRegistry() throws {
        let (app, id) = try removalWithRefusedDeletes()
        var first: Data?
        backend.afterWrite = { account in
            if account == KeychainHelper.dashboardRegistryAccount, first == nil {
                first = KeychainHelper.loadDashboardRegistryData()
            }
        }
        XCTAssertTrue(app.removeDashboard(id))
        backend.afterWrite = nil
        // Simulate interruption immediately after the list write, before
        // cleanup or any new preferences have reached disk.
        defaults.removePersistentDomain(forName: defaultsSuite)
        XCTAssertTrue(KeychainHelper.saveDashboardRegistryData(try XCTUnwrap(first)))
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
    }

    func testRemovedDashboardCannotMigrateBackOnItsFormerScheme() throws {
        let (app, id) = try removalWithRefusedDeletes()
        KeychainHelper.saveCredentials(DashboardCredentials(
            baseURL: "http://mac.example.com", username: "fixture", password: "old", requiresFaceID: false
        ))
        XCTAssertTrue(app.removeDashboard(id))
        backend.failingDeletes = []
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertNil(KeychainHelper.loadCredentials())
    }

    func testEmptyForegroundRecoveryKeepsRemovalThroughRegistration() throws {
        let (app, id) = try removalWithRefusedDeletes()
        XCTAssertTrue(app.removeDashboard(id))
        backend.unreadableAccounts = [KeychainHelper.dashboardRegistryAccount]
        let relaunched = makeAppState(registry: SavedDashboardMigrator.loadRegistry(defaults: defaults))
        backend.unreadableAccounts = []
        relaunched.retrySignInFromBackground()
        XCTAssertNotNil(relaunched.savedDashboardRegistry.removedLegacyAddresses)
        let fresh = track(relaunched.registerDashboard(forNormalizedURL: "https://mac.example.com"))
        relaunched.retrySignInFromBackground()
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
    }

    func testFreshFormerSchemeCannotAdoptRemovedPassword() throws {
        let (app, id) = try removalWithRefusedDeletes()
        let old = "http://mac.example.com"
        KeychainHelper.saveCredentials(DashboardCredentials(baseURL: old, username: "fixture", password: "old", requiresFaceID: false))
        XCTAssertTrue(app.removeDashboard(id))
        let fresh = track(app.registerDashboard(forNormalizedURL: old))
        app.retrySignInFromBackground()
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCredentials())
    }

    func testFormerSchemeOwnerWaitsForSetAsideRestore() throws {
        let (app, id) = try removalWithRefusedDeletes()
        let other = dashboard("Other", "http://mac.example.com")
        KeychainHelper.saveCredentials(DashboardCredentials(
            baseURL: other.normalizedURL, username: "fixture", password: "other", requiresFaceID: false
        ))
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "other", clientSecret: "fixture")), origin: other.normalizedURL
        )
        XCTAssertTrue(SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [other]))))
        XCTAssertTrue(app.removeDashboard(id))
        backend.failingDeletes = []
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertNotNil(KeychainHelper.loadCredentials())
        XCTAssertNotNil(KeychainHelper.loadCloudflareKeychainRecord())
        backend.failingAccounts = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: other.id)?.password, "other")
        XCTAssertEqual(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: other.id)?.clientID, "other")
    }

    func testRemovalKeepsGuardForCopiedTicketWhoseDeleteWasRefused() throws {
        let url = "https://mac.example.com"
        KeychainHelper.saveConnection(HermesConnection(baseUrl: url, ticket: "old"))
        backend.failingDeletes = ["hermes-conduit.connection.v1"]
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let owner = try XCTUnwrap(registry.dashboards.first)
        XCTAssertNil(owner.pendingLegacySession)
        XCTAssertTrue(makeAppState(registry: registry).removeDashboard(owner.id))
        XCTAssertNotNil(SavedDashboardRegistryStore.load()?.removedLegacyAddresses)
        backend.failingDeletes = []
        XCTAssertTrue(SavedDashboardMigrator.loadRegistry(defaults: defaults).dashboards.isEmpty)
        XCTAssertNil(KeychainHelper.loadConnection())
    }

    func testDuplicateRestoreKeepsTheOtherDashboardsLegacySignIn() throws {
        let (app, id) = try removalWithRefusedDeletes()
        let other = dashboard("Other", "http://mac.example.com")
        KeychainHelper.saveCredentials(DashboardCredentials(
            baseURL: other.normalizedURL, username: "fixture", password: "other", requiresFaceID: false
        ))
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "other", clientSecret: "fixture")), origin: other.normalizedURL
        )
        XCTAssertTrue(SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [other]))))
        XCTAssertTrue(app.removeDashboard(id))
        let kept = track(app.registerDashboard(forNormalizedURL: other.normalizedURL))
        backend.failingDeletes = []
        let next = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(next.dashboards.map(\.id), [kept])
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: kept)?.password, "other")
        XCTAssertEqual(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: kept)?.clientID, "other")
    }

    func testRestoredRegistryDoesNotLoseItsRemovalHistory() throws {
        let (app, id) = try removalWithRefusedDeletes()
        XCTAssertTrue(app.removeDashboard(id))
        let saved = try XCTUnwrap(KeychainHelper.loadDashboardRegistryData())
        XCTAssertTrue(SavedDashboardRegistryStore.setAside(saved))
        let fresh = dashboard("Fresh", "https://mac.example.com")
        // Model a different build that set the registry aside whole, then
        // wrote a new readable registry without the removal history.
        XCTAssertTrue(KeychainHelper.saveDashboardRegistryData(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [fresh]))))
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh.id))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh.id))
    }

    private func restoredRemovalWithFreshRow() throws -> UUID {
        let (app, id) = try removalWithRefusedDeletes()
        XCTAssertTrue(app.removeDashboard(id))
        var history = try XCTUnwrap(SavedDashboardRegistryStore.load())
        history.dashboards.append(dashboard("Aside", "https://other.example.com"))
        XCTAssertTrue(SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(history)))
        let fresh = dashboard("Fresh", "https://mac.example.com")
        XCTAssertTrue(KeychainHelper.saveDashboardRegistryData(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [fresh]))))
        return fresh.id
    }

    func testRemovalSurvivesRefusedSetAsideRetirement() throws {
        let fresh = try restoredRemovalWithFreshRow()
        backend.failingDeletes.insert(KeychainHelper.setAsideDashboardRegistryAccount)
        let loaded = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(loaded.dashboards.map(\.id), [fresh])
        XCTAssertNotNil(loaded.removedLegacyAddresses)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
    }

    func testRemovalSurvivesRefusedRegistryRestoreWrite() throws {
        let fresh = try restoredRemovalWithFreshRow()
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        let loaded = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(loaded.dashboards.map(\.id), [fresh])
        XCTAssertNotNil(loaded.removedLegacyAddresses)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
    }

    func testUnreadableSetAsideDefersRemovalAndAdoption() throws {
        let fresh = try restoredRemovalWithFreshRow()
        backend.unreadableAccounts = [KeychainHelper.setAsideDashboardRegistryAccount]
        backend.failingDeletes = []
        let loaded = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let app = makeAppState(registry: loaded)
        app.retrySignInFromBackground()
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
        XCTAssertNotNil(KeychainHelper.loadCredentials())
        XCTAssertNotNil(KeychainHelper.loadCloudflareKeychainRecord())
        backend.unreadableAccounts = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
    }

    func testMovedOtherOwnerKeepsLegacyRecordsWithoutSendingAcrossOrigins() throws {
        let (original, id) = try removalWithRefusedDeletes()
        let owner = try XCTUnwrap(original.savedDashboardRegistry.dashboard(with: id))
        var other = dashboard("Other", "http://mac.example.com")
        let app = makeAppState(registry: SavedDashboardRegistry(dashboards: [owner, other]))
        KeychainHelper.saveCredentials(DashboardCredentials(
            baseURL: other.normalizedURL, username: "fixture", password: "other", requiresFaceID: false
        ))
        KeychainHelper.saveCloudflareAccess(
            try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "other", clientSecret: "fixture")), origin: other.normalizedURL
        )
        XCTAssertTrue(app.removeDashboard(id))
        var moved = app.savedDashboardRegistry
        other.normalizedURL = owner.normalizedURL
        moved.dashboards = [other]
        XCTAssertTrue(SavedDashboardRegistryStore.save(moved))
        backend.failingDeletes = []
        _ = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(KeychainHelper.loadCredentials()?.password, "other")
        XCTAssertEqual(KeychainHelper.loadCloudflareKeychainRecord()?.clientID, "other")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: other.id))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: other.id))
    }

    func testLastRowTrimRetainsEarlierRemovalHistory() throws {
        let fresh = try restoredRemovalWithFreshRow()
        let aside = try XCTUnwrap(SavedDashboardRegistryStore.setAsideRecords().first)
        let other = try XCTUnwrap(SavedDashboardRegistryStore.decode(aside).registry?.dashboards.first)
        backend.unreadableAccounts = [KeychainHelper.setAsideDashboardRegistryAccount]
        var loaded = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        loaded.dashboards.append(other)
        let app = makeAppState(registry: loaded)
        backend.unreadableAccounts = []
        XCTAssertTrue(app.removeDashboard(other.id))
        let after = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        XCTAssertEqual(after.dashboards.map(\.id), [fresh])
        XCTAssertTrue(after.removedLegacyOwner(of: "https://mac.example.com"))
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: fresh))
        XCTAssertNil(KeychainHelper.loadCloudflareKeychainRecord(dashboardID: fresh))
    }

    func testNonJSONSetAsideDoesNotDiscardTicketOnlyUpgrade() throws {
        let debris = Data("not JSON".utf8)
        XCTAssertTrue(SavedDashboardRegistryStore.setAside(debris))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: "https://mac.example.com", ticket: "fixture"))
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = track(try XCTUnwrap(registry.activeDashboardID))
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "fixture")
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [debris])
    }

    /// JSON that can't hold a dashboard doesn't hold the upgrade either; any
    /// object may be a later build's list and does (issue 5208).
    func testOnlySetAsideJSONWithAnObjectMayHoldADashboard() {
        let holds = { (text: String) in SavedDashboardRegistryStore.mayRestoreSetAside([Data(text.utf8)]) }
        for text in ["null", "3", "true", "\"words\"", "[]", "[1, null, [\"a\"]]", "not JSON"] {
            XCTAssertFalse(holds(text), text)
        }
        for text in ["{}", "{\"schemaVersion\": 99}", "[{\"id\": 1}]", "[[{}]]"] {
            XCTAssertTrue(holds(text), text)
        }
    }

    func testJSONFragmentSetAsideDoesNotDiscardTicketOnlyUpgrade() throws {
        let fragments = [Data("null".utf8), Data("3".utf8), Data("[]".utf8)]
        for fragment in fragments { XCTAssertTrue(SavedDashboardRegistryStore.setAside(fragment)) }
        KeychainHelper.saveConnection(HermesConnection(baseUrl: "https://mac.example.com", ticket: "fixture"))
        let registry = SavedDashboardMigrator.loadRegistry(defaults: defaults)
        let id = track(try XCTUnwrap(registry.activeDashboardID))
        XCTAssertEqual(KeychainHelper.loadConnection(dashboardID: id)?.ticket, "fixture")
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), fragments)
    }

    func testUnreadableSetAsideCannotBeOverwrittenAndRefusedClearIsRetried() throws {
        let row = dashboard("Other", "https://other.example.com")
        let data = try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [row]))
        XCTAssertTrue(SavedDashboardRegistryStore.setAside(data))
        XCTAssertTrue(KeychainHelper.saveDashboardRegistryData(Data("unreadable".utf8)))
        let key = KeychainHelper.setAsideDashboardRegistryAccount
        backend.unreadableAccounts = [key]
        XCTAssertFalse(SavedDashboardRegistryStore.setAside(Data("another".utf8)))
        XCTAssertFalse(SavedDashboardRegistryStore.save(SavedDashboardRegistry()))
        backend.unreadableAccounts = []
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [data])
        backend.failingDeletes = [key]
        XCTAssertNil(SavedDashboardRegistryStore.forgetSetAside(row.id, normalizedURL: row.normalizedURL))
        XCTAssertEqual(SavedDashboardRegistryStore.setAsideRecords(), [data])
        backend.failingDeletes = []
        XCTAssertNotNil(SavedDashboardRegistryStore.forgetSetAside(row.id, normalizedURL: row.normalizedURL))
        XCTAssertTrue(SavedDashboardRegistryStore.setAsideRecords().isEmpty)
    }

    func testStaleSaveKeepsRemovalOnlyWhileLegacyRecordsRemain() throws {
        let (app, id) = try removalWithRefusedDeletes()
        XCTAssertTrue(app.removeDashboard(id))
        XCTAssertTrue(SavedDashboardRegistryStore.save(SavedDashboardRegistry()))
        XCTAssertNotNil(SavedDashboardRegistryStore.load()?.removedLegacyAddresses)
        backend.failingDeletes = []
        LegacyDashboardReader.retireLegacy()
        XCTAssertTrue(SavedDashboardRegistryStore.save(SavedDashboardRegistry()))
        XCTAssertNil(SavedDashboardRegistryStore.load()?.removedLegacyAddresses)
    }

    func testRemovalRetiresPendingSessionOnlyWhenTheListWasSaved() throws {
        let (app, id) = try appWithRefusedSession()
        backend.failingAccounts = [KeychainHelper.dashboardRegistryAccount]
        XCTAssertFalse(app.removeDashboard(id))
        XCTAssertNil(defaults.object(forKey: SavedDashboardMigrator.cancelledSessionKey))
        XCTAssertNil(SavedDashboardRegistryStore.load()?.removedLegacyAddresses)
        XCTAssertNotNil(KeychainHelper.loadConnection())
        XCTAssertNotNil(KeychainHelper.loadDashboardCookies())
        backend.failingAccounts = []
        XCTAssertTrue(app.removeDashboard(id))
        XCTAssertNil(KeychainHelper.loadConnection())
        XCTAssertNil(KeychainHelper.loadDashboardCookies())
        XCTAssertNil(SavedDashboardRegistryStore.load()?.dashboard(with: id))
    }

    /// Issue 4710: a removal the list can't save removes nothing, and says so.
    func testARemovalTheListCantSaveRemovesNothing() {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        let password = DashboardCredentials(baseURL: vps.normalizedURL, username: "hermes", password: "s3cret", requiresFaceID: false)
        KeychainHelper.saveCredentials(password, dashboardID: vps.id)
        // A record this build can't read, which can't be set aside.
        KeychainHelper.saveDashboardRegistryData(Data("not a registry".utf8))
        backend.failingAccounts = [KeychainHelper.setAsideDashboardRegistryAccount]

        XCTAssertFalse(appState.removeDashboard(vps.id))
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [mac.id, vps.id])
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: vps.id), password, "Nothing torn down")
        XCTAssertTrue(appState.savedDashboardsUnsaved)

        // A change the store refuses stays on screen and is written again later.
        appState.renameDashboard(mac.id, to: "Studio")
        XCTAssertTrue(appState.savedDashboardsUnsaved)
        backend.failingAccounts = []
        appState.retryUnsavedDashboardRegistry()
        XCTAssertFalse(appState.savedDashboardsUnsaved)
        XCTAssertEqual(SavedDashboardRegistryStore.load()?.dashboard(with: mac.id)?.label, "Studio")

        XCTAssertTrue(appState.removeDashboard(vps.id))
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: vps.id))
    }

    /// Issue 4710: a removed dashboard leaves what's set aside too, by id and
    /// by address, so no restore brings it back; another id at its address
    /// takes its records with it.
    func testARemovedDashboardDoesntComeBackFromWhatsSetAside() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        let olderVPS = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://Hermes.example.com")
        let pi = dashboard("Pi", "https://pi.example.com")
        SavedDashboardRegistryStore.setAside(try JSONEncoder().encode(SavedDashboardRegistry(dashboards: [vps, olderVPS, pi])))
        SavedDashboardRegistryStore.setAside(Data("damaged".utf8))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: olderVPS.normalizedURL, username: "hermes", password: "old", requiresFaceID: false),
            dashboardID: olderVPS.id
        )
        defer {
            KeychainHelper.clearSetAsideDashboardRegistry()
            KeychainHelper.clearCredentials(dashboardID: olderVPS.id)
        }

        XCTAssertTrue(appState.removeDashboard(vps.id))

        let records = SavedDashboardRegistryStore.setAsideRecords()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.last, Data("damaged".utf8))
        let left = try JSONDecoder().decode(SavedDashboardRegistry.self, from: try XCTUnwrap(records.first))
        XCTAssertEqual(left.dashboards.map(\.id), [pi.id])
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: olderVPS.id))
    }

    /// Issue 4710: a copy at a removed dashboard's address that the list's
    /// own save set aside, and that couldn't then be taken out, is taken out
    /// at the next foreground, and the list reads as unsaved until it is.
    func testARefusedTrimAfterTheRemovalsSaveIsTriedAgain() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        // The main record also holds an entry at the VPS's address this
        // build can't read: the removal's save sets it aside.
        let older = UUID()
        let entries = [mac, vps].map { #"{"id":"\#($0.id.uuidString)","label":"\#($0.label)","normalizedURL":"\#($0.normalizedURL)"}"# }
        let saved = #"{"schemaVersion":1,"dashboards":[\#(entries.joined(separator: ",")),{"id":"\#(older.uuidString)","label":7,"normalizedURL":"https://hermes.example.com"}]}"#
        KeychainHelper.saveDashboardRegistryData(Data(saved.utf8))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: vps.normalizedURL, username: "hermes", password: "old", requiresFaceID: false),
            dashboardID: older
        )
        // Setting it aside lands; taking it out again doesn't.
        let aside = KeychainHelper.setAsideDashboardRegistryAccount
        let keychain: InMemoryKeychainBackend = backend
        keychain.afterWrite = { [weak keychain] account in
            // Taking its only row out deletes the record: refuse that too.
            if account == aside {
                keychain?.failingAccounts = [aside]
                keychain?.failingDeletes = [aside]
            }
        }
        defer {
            backend.afterWrite = nil
            backend.failingAccounts = []
            backend.failingDeletes = []
            KeychainHelper.clearSetAsideDashboardRegistry()
            KeychainHelper.clearCredentials(dashboardID: older)
        }

        // A Live Pages host count of its own (#5014).
        appState.noteLivePagesWidgetHostMoved(dashboardID: older)

        XCTAssertTrue(appState.removeDashboard(vps.id))
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [mac.id])
        XCTAssertTrue(appState.savedDashboardsUnsaved, "What's aside still holds it")
        XCTAssertEqual(appState.livePagesWidgetHost(for: older), 1, "Kept while it's still aside")
        XCTAssertEqual(SavedDashboardRegistryStore.unreadableDashboardIDs(), [older])
        XCTAssertEqual(appState.pendingSetAsideForgets.first?.aside, [older], "Not counted as saved meanwhile")

        XCTAssertEqual(appState.pendingSetAsideForgets.map(\.id), [vps.id])
        backend.afterWrite = nil
        backend.failingAccounts = []
        backend.failingDeletes = []
        appState.retryUnsavedDashboardRegistry()

        XCTAssertFalse(appState.savedDashboardsUnsaved)
        XCTAssertTrue(appState.pendingSetAsideForgets.isEmpty)
        XCTAssertEqual(SavedDashboardRegistryStore.unreadableDashboardIDs(), [])
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: older), "Its records go with it")
        XCTAssertEqual(appState.livePagesWidgetHost(for: older), 0, "and so does its Live Pages host count")
    }

    /// Issue 4710: a saved password is sent only to its dashboard's own
    /// address, so one left on http after a move to https never is.
    func testASavedPasswordIsOnlySentToItsDashboardsAddress() {
        let lan = dashboard("Lab", "https://192.168.1.10")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: lan.id, dashboards: [lan]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "http://192.168.1.10", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: lan.id
        )
        XCTAssertNil(appState.savedSignInCredentials(dashboardID: lan.id))
        XCTAssertFalse(appState.hasSavedSignIn(dashboardID: lan.id))

        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "https://192.168.1.10:443", username: "hermes", password: "s3cret", requiresFaceID: false),
            dashboardID: lan.id
        )
        XCTAssertEqual(appState.savedSignInCredentials(dashboardID: lan.id)?.password, "s3cret", "Another spelling of the same listener")
    }

    func testAnotherSpellingOfASavedAddressIsThatDashboard() {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))

        // The host as the iPhone capitalizes it while it's typed, and the
        // scheme's own port written out: one Hermes, one row (issue 4708).
        for spelling in ["https://Mac.tailnet.ts.net", "https://mac.tailnet.ts.net:443", "https://MAC.tailnet.ts.net:443/"] {
            XCTAssertEqual(appState.resolveDashboardID(forURL: spelling, registerIfMissing: true), mac.id, spelling)
        }
        XCTAssertEqual(appState.adoptDashboard(forNormalizedURL: "https://Mac.tailnet.ts.net"), mac.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [mac.id])
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.normalizedURL, "https://mac.tailnet.ts.net")

        // Another port or path on the host may be another Hermes.
        let otherPort = appState.resolveDashboardID(forURL: "https://mac.tailnet.ts.net:8443", registerIfMissing: true)
        let otherPath = appState.resolveDashboardID(forURL: "https://mac.tailnet.ts.net/hermes", registerIfMissing: true)
        XCTAssertNotNil(otherPort)
        XCTAssertNotNil(otherPath)
        XCTAssertNotEqual(otherPort, mac.id)
        XCTAssertNotEqual(otherPath, mac.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.count, 3)
    }

    func testAReconnectToTheOldSchemeNeverMovesTheDashboardBack() async {
        let foo = dashboard("Foo", "http://127.0.0.1:9119")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: foo.id, dashboards: [foo]))
        // The connection it held when its host went to https.
        appState.connection = HermesConnection(baseUrl: "http://127.0.0.1:9119", ticket: "old")
        XCTAssertFalse(appState.selectedDashboardMovedOffScheme(of: "http://127.0.0.1:9119"))

        // A sign-in at https moves it; the reconnect still armed for http
        // is stale and leaves it there.
        XCTAssertEqual(appState.resolveDashboardID(forURL: "https://127.0.0.1:9119", registerIfMissing: true), foo.id)
        XCTAssertTrue(appState.selectedDashboardMovedOffScheme(of: "http://127.0.0.1:9119"))
        await appState.reconnectForRetry(purpose: .automaticReturn)

        XCTAssertFalse(appState.isConnecting)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.count, 1)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: foo.id)?.normalizedURL, "https://127.0.0.1:9119")
        // Another port's connection is not this dashboard's old address.
        XCTAssertFalse(appState.selectedDashboardMovedOffScheme(of: "http://127.0.0.1:8080"))
    }

    func testASchemeMoveKeepsWhatItsHostReportedAndAnotherHostsMoveForgetsIt() {
        let foo = dashboard("Foo", "http://127.0.0.1:9119")
        let bar = dashboard("Bar", "https://bar.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: bar.id, dashboards: [foo, bar]))
        for id in [foo.id, bar.id] {
            appState.recordRelayGatewayID("gw-\(id.uuidString)", for: id, profile: "default")
            NotifierPluginStatus.Remembered.remember("hermes", for: id, in: defaults)
        }

        // The same host on https: its pairing and plugin status stay.
        XCTAssertEqual(appState.resolveDashboardID(forURL: "https://127.0.0.1:9119", registerIfMissing: true), foo.id)
        XCTAssertEqual(appState.relayGatewayIDs(of: foo.id), ["gw-\(foo.id.uuidString)"])
        XCTAssertEqual(NotifierPluginStatus.Remembered.managedBy(for: foo.id, in: defaults), "hermes")

        // Another host says for itself.
        appState.stageDashboardMove(bar.id, toNormalizedURL: "https://other.example.test")
        appState.settlePendingDashboardMove(bar.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: bar.id)?.normalizedURL, "https://other.example.test")
        XCTAssertTrue(appState.relayGatewayIDs(of: bar.id).isEmpty)
        XCTAssertNil(NotifierPluginStatus.Remembered.managedBy(for: bar.id, in: defaults))
    }

    func testRepairingOrEditingAnotherDashboardNeverTakesTheOtherSchemeOfOne() {
        let foo = dashboard("Foo", "http://127.0.0.1:9119")
        let bar = dashboard("Bar", "https://bar.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: bar.id, dashboards: [foo, bar]))

        // Repairing Bar at Foo's address on https is refused as Foo's.
        XCTAssertEqual(appState.repairAddressOwner("https://127.0.0.1:9119", repairing: bar.normalizedURL)?.id, foo.id)
        // Repairing Foo itself there is its own move.
        XCTAssertNil(appState.repairAddressOwner("https://127.0.0.1:9119", repairing: foo.normalizedURL))

        // Edit Connection on Bar says the same and writes nothing.
        let plan = ConnectionSetupApplication.plan(
            result: ConnectionSetupResult(serverURL: "https://127.0.0.1:9119", username: "", password: ""),
            currentDashboardURL: bar.normalizedURL,
            savedCredentials: nil,
            savedCloudflareAccess: nil
        )
        XCTAssertEqual(plan.perform(appState: appState), .addressBelongsToDashboard(label: "Foo"))
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: foo.id)?.normalizedURL, "http://127.0.0.1:9119")
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: bar.id)?.pendingURL)
    }

    func testADashboardGoingBackToHTTPLeavesItsPasswordBehind() {
        let foo = dashboard("Foo", "https://127.0.0.1:9119")
        let appState = makeAppState(registry: SavedDashboardRegistry(dashboards: [foo]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: foo.normalizedURL, username: "eric", password: "kept", requiresFaceID: false),
            dashboardID: foo.id
        )
        defer { KeychainHelper.clearCredentials(dashboardID: foo.id) }

        XCTAssertEqual(appState.resolveDashboardID(forURL: "http://127.0.0.1:9119", registerIfMissing: true), foo.id)

        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: foo.id)?.normalizedURL, "http://127.0.0.1:9119")
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: foo.id), "A password saved for https is never sent in the clear")
    }

    func testAnotherDevicesListNeverAddsASavedDashboardsOtherScheme() throws {
        let foo = dashboard("Foo", "http://127.0.0.1:9119")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: foo.id, dashboards: [foo]))
        appState.isConnected = true
        let slot = try XCTUnwrap(appState.syncedPreferenceSlots.first { $0.key == "app.dashboards" })

        slot.write(["http://127.0.0.1:9119", "https://127.0.0.1:9119", "https://new.example.test"])

        XCTAssertEqual(
            appState.savedDashboardRegistry.dashboards.map(\.normalizedURL),
            ["http://127.0.0.1:9119", "https://new.example.test"]
        )
    }

    func testASignInWriteAtTheEditedAddressMovesTheSelectedDashboard() {
        let home = dashboard("Home", "https://old.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: home.normalizedURL, ticket: "old"), dashboardID: home.id)

        applyFromSettings(
            ConnectionSetupResult(serverURL: "https://new.example.test", username: "", password: ""),
            to: appState,
            currentURL: home.normalizedURL
        )
        // A Cloudflare token or browser grant saved before connecting there
        // (Home is selected, not in use).
        let target = appState.resolveDashboardID(forURL: "https://new.example.test", registerIfMissing: true)

        XCTAssertEqual(target, home.id)
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.map(\.id), [home.id], "No second dashboard")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, "https://new.example.test")
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: home.id))
        XCTAssertEqual(appState.adoptDashboard(forNormalizedURL: "https://new.example.test"), home.id)
    }

    func testCancellingAnEditedAddressForgetsThePasswordSavedForIt() {
        let home = dashboard("Home", "https://old.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: home.normalizedURL, username: "eric", password: "old", requiresFaceID: false),
            dashboardID: home.id
        )
        appState.isConnected = true

        applyFromSettings(
            ConnectionSetupResult(serverURL: "https://new.example.test", username: "eric", password: "next"),
            to: appState,
            currentURL: home.normalizedURL
        )
        // Re-applying the address in use, with nothing typed, cancels it.
        applyFromSettings(
            ConnectionSetupResult(serverURL: home.normalizedURL, username: "", password: ""),
            to: appState,
            currentURL: home.normalizedURL
        )

        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: home.id)?.pendingURL)
        // Its next sign-in can't reach the cancelled address as a second
        // dashboard.
        XCTAssertNotEqual(KeychainHelper.loadCredentials(dashboardID: home.id)?.baseURL, "https://new.example.test")
        let relaunched = makeAppState(registry: SavedDashboardRegistryStore.load() ?? SavedDashboardRegistry())
        relaunched.loadSavedConnection()
        XCTAssertEqual(relaunched.savedDashboardRegistry.dashboards.map(\.id), [home.id])
        XCTAssertEqual(relaunched.savedDashboardRegistry.dashboard(with: home.id)?.normalizedURL, home.normalizedURL)
    }

    func testAnEditedAddressThatIsAnotherSavedDashboardChangesNothing() {
        let home = dashboard("Home", "https://old.example.test")
        let vps = dashboard("VPS", "https://vps.example.test")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, vps]))
        let homeCredentials = DashboardCredentials(baseURL: home.normalizedURL, username: "eric", password: "old", requiresFaceID: false)
        let vpsCredentials = DashboardCredentials(baseURL: vps.normalizedURL, username: "ops", password: "vps", requiresFaceID: false)
        KeychainHelper.saveCredentials(homeCredentials, dashboardID: home.id)
        KeychainHelper.saveCredentials(vpsCredentials, dashboardID: vps.id)
        let registryBefore = appState.savedDashboardRegistry

        let plan = ConnectionSetupApplication.plan(
            result: ConnectionSetupResult(serverURL: vps.normalizedURL, username: "eric", password: "next"),
            currentDashboardURL: home.normalizedURL,
            savedCredentials: appState.savedCredentialsForDashboard(at: home.normalizedURL),
            savedCloudflareAccess: appState.dashboardScopedCloudflareAccess(for: home.normalizedURL)
        )

        // Settings says which dashboard has that address.
        XCTAssertEqual(plan.perform(appState: appState), .addressBelongsToDashboard(label: "VPS"))
        XCTAssertEqual(appState.savedDashboardRegistry, registryBefore)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: home.id), homeCredentials)
        XCTAssertEqual(KeychainHelper.loadCredentials(dashboardID: vps.id), vpsCredentials)
    }

    // MARK: - Sign out / remove scoping

    func testSignOutActiveDashboardClearsOnlyItsScopedRecords() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: mac.normalizedURL, username: "u", password: "p", requiresFaceID: false),
            dashboardID: mac.id
        )
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: vps.normalizedURL, username: "u2", password: "p2", requiresFaceID: false),
            dashboardID: vps.id
        )

        appState.signOutDashboard(mac.id)

        // The active dashboard's auth is gone...
        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: mac.id))
        // ...its metadata stays saved and selected...
        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: mac.id))
        // ...and the other dashboard is untouched.
        XCTAssertNotNil(try XCTUnwrap(KeychainHelper.loadCredentials(dashboardID: vps.id)))
        XCTAssertFalse(appState.isConnected)
        XCTAssertTrue(appState.showLogin)
    }

    func testSignOutInactiveDashboardClearsOnlyThatDashboard() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: vps.normalizedURL, username: "u", password: "p", requiresFaceID: false),
            dashboardID: vps.id
        )

        appState.signOutDashboard(vps.id)

        XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: vps.id))
        // Metadata stays; the active dashboard is unaffected.
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: vps.id))
        XCTAssertEqual(appState.activeDashboardID, mac.id)
    }

    func testSignOutKeepsTheUsernameAndCloudflareTokenForTheNextSignIn() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        let token = try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "cf-id", clientSecret: "cf-secret"))
        for entry in [mac, vps] {
            KeychainHelper.saveCredentials(
                DashboardCredentials(baseURL: entry.normalizedURL, username: "eric-\(entry.label)", password: "p", requiresFaceID: false),
                dashboardID: entry.id
            )
            KeychainHelper.saveCloudflareAccess(token, origin: entry.normalizedURL, dashboardID: entry.id)
        }

        // The active dashboard takes the full disconnect; the other the
        // scoped sign-out.
        appState.signOutDashboard(mac.id)
        appState.signOutDashboard(vps.id)

        for entry in [mac, vps] {
            // The password is gone; the username and the Cloudflare token
            // stay for the next sign-in.
            XCTAssertNil(KeychainHelper.loadCredentials(dashboardID: entry.id))
            XCTAssertEqual(appState.savedSignIn(for: entry.id), .signInNeeded)
            XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: entry.id)?.username, "eric-\(entry.label)")
            XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: entry.id, for: entry.normalizedURL), token)
        }
        XCTAssertEqual(SavedDashboardRegistryStore.load()?.dashboard(with: mac.id)?.username, "eric-Mac")
    }

    func testRemoveDashboardDeletesItsCloudflareToken() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        let token = try XCTUnwrap(CloudflareAccessCredentials.from(clientID: "cf-id", clientSecret: "cf-secret"))
        for entry in [mac, vps] {
            KeychainHelper.saveCloudflareAccess(token, origin: entry.normalizedURL, dashboardID: entry.id)
        }

        appState.removeDashboard(vps.id)
        XCTAssertNil(KeychainHelper.loadCloudflareAccess(dashboardID: vps.id, for: vps.normalizedURL))
        XCTAssertEqual(KeychainHelper.loadCloudflareAccess(dashboardID: mac.id, for: mac.normalizedURL), token)

        appState.removeDashboard(mac.id)
        XCTAssertNil(KeychainHelper.loadCloudflareAccess(dashboardID: mac.id, for: mac.normalizedURL))
    }

    func testSavedSignInNamesWhatEachDashboardCanSignInWith() {
        let home = dashboard("Home", "https://home.example")
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        let fresh = dashboard("Fresh", "https://fresh.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home, mac, review, fresh]))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: home.normalizedURL, username: "u", password: "p", requiresFaceID: true),
            dashboardID: home.id
        )
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: mac.normalizedURL, username: "u", password: "p", requiresFaceID: false),
            dashboardID: mac.id
        )
        KeychainHelper.saveConnection(HermesConnection(baseUrl: review.normalizedURL, ticket: "t"), dashboardID: review.id)

        XCTAssertEqual(appState.savedSignIn(for: home.id), .biometric)
        XCTAssertEqual(appState.savedSignIn(for: mac.id), .password)
        XCTAssertEqual(appState.savedSignIn(for: review.id), .session)
        XCTAssertEqual(appState.savedSignIn(for: fresh.id), .signInNeeded)
        XCTAssertFalse(SavedSignInKind.signInNeeded.canSignInWithoutTyping)
        XCTAssertTrue(SavedSignInKind.session.canSignInWithoutTyping)
    }

    func testASignInRemembersItsUsernameAndABlankOneNeverReplacesIt() {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))

        appState.rememberDashboardUsername("  eric ", dashboardID: mac.id)
        appState.rememberDashboardUsername("   ", dashboardID: mac.id)
        // An unknown dashboard is ignored.
        appState.rememberDashboardUsername("someone", dashboardID: UUID())

        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.username, "eric")
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.count, 1)
    }

    func testRemoveActiveDashboardLeavesDisconnectedWithoutAutoConnect() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: mac.normalizedURL, ticket: "t"), dashboardID: mac.id)

        appState.removeDashboard(mac.id)

        // The dashboard is gone along with its secure state...
        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: mac.id))
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: mac.id))
        XCTAssertNil(appState.activeDashboardID)
        // ...Conduit is disconnected with the selection/add flow, and the
        // other saved dashboard is NOT auto-connected.
        XCTAssertTrue(appState.showLogin)
        XCTAssertFalse(appState.isConnected)
        XCTAssertNil(appState.connection)
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: vps.id))
    }

    func testRemovingADashboardDropsExtraHeadersOnlyWhenNoOtherDashboardSharesTheOrigin() {
        let active = dashboard("Active", "https://shared.example/two")
        let sibling = dashboard("Sibling", "https://shared.example/one")
        let solo = dashboard("Solo", "https://solo.example")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, sibling, solo]))
        addTeardownBlock {
            CustomHeaderStore.shared.removeHeaders(forServerURL: "https://shared.example")
            CustomHeaderStore.shared.removeHeaders(forServerURL: "https://solo.example")
        }
        CustomHeaderStore.shared.setHeaders([CustomHeader(name: "X-Shared", value: "s")], forServerURL: sibling.normalizedURL)
        CustomHeaderStore.shared.setHeaders([CustomHeader(name: "X-Solo", value: "o")], forServerURL: solo.normalizedURL)

        appState.removeDashboard(sibling.id)
        appState.removeDashboard(solo.id)

        // The active dashboard still reaches the shared origin, so its
        // headers stay; nothing else uses the solo origin, so they go.
        XCTAssertEqual(CustomHeaderStore.shared.headers(forServerURL: active.normalizedURL).map(\.name), ["X-Shared"])
        XCTAssertTrue(CustomHeaderStore.shared.headers(forServerURL: solo.normalizedURL).isEmpty)
    }

    func testRemovingADashboardForgetsItsClientCertificateOnlyWhenNothingUsesTheOrigin() async {
        let active = dashboard("Active", "https://shared.example/two")
        let sibling = dashboard("Sibling", "https://shared.example/one")
        let solo = dashboard("Solo", "https://solo.example")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, sibling, solo]))
        appState.serverSignOutQueue = ServerSignOutQueue(send: { _ in nil }, load: { [] }, save: { _ in })
        let store = ClientCertificateStore(load: { [:] }, persist: { _ in true })
        appState.clientCertificateStore = store
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: ClientCertificatesTests.pkcs12, password: "conduit") else { return XCTFail() }
        store.setCertificate(stored, forServerURL: sibling.normalizedURL)
        store.setCertificate(stored, forServerURL: solo.normalizedURL)

        appState.removeDashboard(sibling.id)
        appState.removeDashboard(solo.id)
        await appState.forgetUnusedClientCertificatesAfterSignOuts().value

        // The active dashboard still reaches the shared origin, so its
        // certificate stays; nothing else uses the solo origin, so it goes.
        XCTAssertNotNil(store.summary(forServerURL: active.normalizedURL))
        XCTAssertNil(store.summary(forServerURL: solo.normalizedURL))
    }

    func testMovingADashboardOffAnOriginRetiresItsClientCertificate() async {
        let active = dashboard("Active", "https://active.example")
        let moving = dashboard("Moving", "https://old.example")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, moving]))
        appState.serverSignOutQueue = ServerSignOutQueue(send: { _ in nil }, load: { [] }, save: { _ in })
        let store = ClientCertificateStore(load: { [:] }, persist: { _ in true })
        appState.clientCertificateStore = store
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: ClientCertificatesTests.pkcs12, password: "conduit") else { return XCTFail() }
        store.setCertificate(stored, forServerURL: moving.normalizedURL)
        store.setCertificate(stored, forServerURL: "https://new.example")

        appState.stageDashboardMove(moving.id, toNormalizedURL: "https://new.example")
        await appState.forgetUnusedClientCertificatesAfterSignOuts().value
        XCTAssertNotNil(store.summary(forServerURL: "https://old.example"), "kept while the move is only staged")

        appState.settlePendingDashboardMove(moving.id)
        await appState.forgetUnusedClientCertificatesAfterSignOuts().value
        XCTAssertNil(store.summary(forServerURL: "https://old.example"))
        XCTAssertNotNil(store.summary(forServerURL: "https://new.example"))
    }

    func testAnOriginADashboardIsMovingOntoKeepsItsClientCertificateUntilTheMoveIsCalledOff() async {
        let active = dashboard("Active", "https://active.example")
        let leaving = dashboard("Leaving", "https://target.example")
        let arriving = dashboard("Arriving", "https://elsewhere.example")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: active.id, dashboards: [active, leaving, arriving]))
        appState.serverSignOutQueue = ServerSignOutQueue(send: { _ in nil }, load: { [] }, save: { _ in })
        let store = ClientCertificateStore(load: { [:] }, persist: { _ in true })
        appState.clientCertificateStore = store
        guard case .success(let stored) = ClientCertificateReader.read(pkcs12: ClientCertificatesTests.pkcs12, password: "conduit") else { return XCTFail() }
        store.setCertificate(stored, forServerURL: leaving.normalizedURL)

        appState.stageDashboardMove(arriving.id, toNormalizedURL: "https://target.example")
        appState.removeDashboard(leaving.id)
        await appState.forgetUnusedClientCertificatesAfterSignOuts().value
        // Retired, but the staged move still needs the origin.
        XCTAssertNotNil(store.summary(forServerURL: "https://target.example"))

        appState.stageDashboardMove(arriving.id, toNormalizedURL: arriving.normalizedURL)
        await appState.forgetUnusedClientCertificatesAfterSignOuts().value
        XCTAssertNil(store.summary(forServerURL: "https://target.example"), "the move called off, nothing uses it")
    }

    func testRemoveInactiveDashboardNeverTouchesActiveOrOthers() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let desktop = dashboard("Desktop", "https://192.168.1.5:8080")
        let appState = makeAppState(registry: SavedDashboardRegistry(
            activeDashboardID: mac.id,
            dashboards: [mac, vps, desktop]
        ))
        KeychainHelper.saveConnection(HermesConnection(baseUrl: vps.normalizedURL, ticket: "vps-t"), dashboardID: vps.id)

        appState.removeDashboard(vps.id)

        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: vps.id))
        XCTAssertNil(KeychainHelper.loadConnection(dashboardID: vps.id))
        XCTAssertEqual(appState.activeDashboardID, mac.id)
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: desktop.id))
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.count, 2)
    }

    func testRemovingOneOfAGroupOfTwoTakesTheOtherOutOfIt() {
        var mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        var vps = dashboard("VPS", "https://hermes.example.com")
        let desktop = dashboard("Desktop", "https://192.168.1.5:8080")
        mac.combined = true
        vps.combined = true
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps, desktop]))

        appState.removeDashboard(vps.id)

        // The one left is in no group, and its switch says so (issue 4707).
        XCTAssertEqual(appState.savedDashboardRegistry.dashboard(with: mac.id)?.isCombined, false)
        XCTAssertEqual(SavedDashboardRegistryStore.load()?.dashboard(with: mac.id)?.isCombined, false)
        // Combining another later makes no group with it behind the person's back.
        appState.setDashboardCombined(desktop.id, true)
        XCTAssertTrue(appState.savedDashboardRegistry.combinedGroupIDs.isEmpty)
    }

    func testRemovingOneOfALargerGroupOrALoneSwitchKeepsTheRest() {
        var mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        var vps = dashboard("VPS", "https://hermes.example.com")
        var desktop = dashboard("Desktop", "https://192.168.1.5:8080")
        mac.combined = true
        vps.combined = true
        desktop.combined = true
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps, desktop]))

        // Three less one is still a group.
        appState.removeDashboard(vps.id)
        XCTAssertEqual(appState.savedDashboardRegistry.combinedGroupIDs, [mac.id, desktop.id])

        // A switch turned on alone, the first step of a group, stays on when
        // a dashboard outside it goes.
        var lone = dashboard("Lone", "https://lone.example.com")
        lone.combined = true
        let other = dashboard("Other", "https://other.example.com")
        let second = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: lone.id, dashboards: [lone, other]))
        second.removeDashboard(other.id)
        XCTAssertEqual(second.savedDashboardRegistry.dashboard(with: lone.id)?.isCombined, true)
    }

    // MARK: - Selection persistence

    func testSelectDashboardTargetPersistsAcrossRegistryReloads() {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))

        appState.selectDashboardTarget(vps.id)

        XCTAssertEqual(SavedDashboardRegistryStore.load()?.activeDashboardID, vps.id)
    }

    /// One Hermes saved at two addresses is one from the start when its
    /// plugin names the install (plugin 0.297+), with no chat both lists
    /// share (issues 2741, 2761); two installs stay two; an id from an
    /// older plugin's answer, or a malformed one, counts for nothing.
    func testOneHermesIDMakesTwoAddressesOneHermesFromTheStart() {
        let lan = UUID(), web = UUID(), other = UUID(), outside = UUID()
        func saved(_ id: UUID, _ hermes: String?) -> SavedDashboard {
            var dashboard = SavedDashboard(id: id, label: "x", normalizedURL: "https://\(id.uuidString).example")
            dashboard.hermesID = hermes
            return dashboard
        }
        let one = String(repeating: "a", count: 32), two = String(repeating: "b", count: 32)
        let evidence = AppState.addingHermesIDs(
            [lan: [], web: [], other: ["chat-9"]],
            registry: [saved(lan, one), saved(web, one), saved(other, two), saved(outside, one)]
        )
        XCTAssertNil(evidence[outside], "a dashboard outside the group gives none")
        let groups = AppState.oneHermesGroups(evidence)
        XCTAssertNotNil(groups[lan])
        XCTAssertEqual(groups[lan], groups[web])
        XCTAssertNotEqual(groups[lan], groups[other])
        XCTAssertEqual(NotifierPluginStatus.hermesID(from: ["ok": true, "hermes_id": one]), one)
        XCTAssertNil(NotifierPluginStatus.hermesID(from: ["ok": true]))
        XCTAssertNil(NotifierPluginStatus.hermesID(from: ["ok": true, "hermes_id": "not-an-id"]))
        XCTAssertNil(NotifierPluginStatus.hermesID(from: ["ok": false, "hermes_id": one]))
    }
}

// MARK: - Switch retirement (review hardening)

extension AppStateMultiDashboardTests {

    func testSwitchToAuthlessDashboardRetiresOutgoingConnectionRuntime() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        // A live-looking outgoing session, exactly as a real connection
        // leaves it: the stored server identity names the outgoing dashboard
        // and its scoped connection record exists.
        defaults.set(mac.id.uuidString, forKey: AppState.chatResumeServerIdentityKey)
        KeychainHelper.saveConnection(HermesConnection(baseUrl: mac.normalizedURL, ticket: "mac-ticket"), dashboardID: mac.id)
        appState.isConnected = true
        appState.isConnecting = false
        appState.sessions = [SessionSummary(
            id: "runtime-1",
            storedSessionId: nil,
            alternateIds: [],
            title: "t",
            model: "m",
            updatedLabel: "",
            profile: nil,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )]
        appState.cronJobs = [CronJob(enabled: true, id: "mac-job")]

        await appState.switchDashboard(to: vps.id)

        // The outgoing dashboard's runtime is retired, not left streaming
        // behind the new target's sign-in surface...
        XCTAssertFalse(appState.isConnected)
        XCTAssertNil(appState.connection)
        XCTAssertTrue(appState.sessions.isEmpty, "the outgoing server's session catalog is retired at the switch boundary")
        XCTAssertTrue(appState.cronJobs.isEmpty, "so are its scheduled jobs (issue 2094)")
        // ...the target is selected and presents its sign-in...
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertTrue(appState.showLogin)
        // ...and the outgoing dashboard stays saved with its auth intact.
        XCTAssertNotNil(appState.savedDashboardRegistry.dashboard(with: mac.id))
        XCTAssertNotNil(KeychainHelper.loadConnection(dashboardID: mac.id))
    }

    /// A second ask for the scheduled jobs joins the read out rather than
    /// returning with nothing read: the Tasks tab's task restarted mid-read
    /// (away and back) cancels the first ask, and the read still lands for
    /// the second, from one request. A finished read doesn't hold the next
    /// one back.
    func testAScheduledJobsAskJoinsTheReadOutWhenTheFirstIsCancelled() async throws {
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: UUID())
        addTeardownBlock { @MainActor in
            held.releaseAll()
            held.bridge.invalidate()
        }
        let appState = makeAppState(registry: SavedDashboardRegistry())
        appState.installDashboardTicketBridgeForTesting(held.bridge)

        let first = Task { await appState.loadCronJobs() }
        try await held.waitForRequests(1)
        first.cancel()
        let secondDone = ScheduledJobsAskDone()
        let second = Task {
            await appState.loadCronJobs()
            secondDone.done = true
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(secondDone.done, "the second ask waits for the read out")
        XCTAssertEqual(held.sent.count, 1, "and sends nothing of its own")
        XCTAssertTrue(appState.cronJobsLoading)

        try await held.answer(["jobs": [["id": "j1", "enabled": true, "name": "Morning"]]])
        await second.value
        await first.value
        XCTAssertTrue(secondDone.done)
        XCTAssertEqual(appState.cronJobs.map(\.id), ["j1"], "the read landed though the first ask was cancelled")
        XCTAssertFalse(appState.cronJobsLoading)

        let again = Task { await appState.loadCronJobs() }
        try await held.waitForRequests(2)
        try await held.answer(["jobs": [[String: Any]]()])
        await again.value
        XCTAssertEqual(held.sent.count, 2, "a finished read doesn't hold the next back")
        XCTAssertTrue(appState.cronJobs.isEmpty)
    }

    /// A failed read says so, ends the spinner and doesn't hold the next
    /// ask back (issue 2109).
    func testAFailedScheduledJobsReadSaysSoAndTheNextAskReadsAgain() async throws {
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: UUID())
        addTeardownBlock { @MainActor in
            held.releaseAll()
            held.bridge.invalidate()
        }
        let appState = makeAppState(registry: SavedDashboardRegistry())
        appState.installDashboardTicketBridgeForTesting(held.bridge)

        let first = Task { await appState.loadCronJobs() }
        try await held.answer(["error": "down"], toPathEnding: "/api/cron/jobs", status: 500)
        await first.value
        XCTAssertFalse(appState.cronJobsLoading)
        XCTAssertNotNil(appState.errorMessage, "the failed read says so")

        let again = Task { await appState.loadCronJobs() }
        try await held.answer(["jobs": [["id": "j1", "enabled": true, "name": "Morning"]]], toPathEnding: "/api/cron/jobs")
        await again.value
        XCTAssertEqual(appState.cronJobs.map(\.id), ["j1"])
    }

    /// Profile A, B, then A again while A's first read is out: that read's
    /// end neither clears the newer A read's hold nor commits over it, as
    /// each read carries its own token (issue 2109).
    func testAnOlderScheduledJobsReadDoesNotEndTheNewerReadForTheSameProfile() async throws {
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: UUID())
        addTeardownBlock { @MainActor in
            held.releaseAll()
            held.bridge.invalidate()
        }
        let appState = makeAppState(registry: SavedDashboardRegistry())
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        let profile = appState.activeProfile

        let older = Task { await appState.loadCronJobs() }
        try await held.waitForRequests(1)
        appState.setActiveProfileForTesting("work")
        let other = Task { await appState.loadCronJobs() }
        // The work read is out before the switch back, so it reads "work".
        for _ in 0..<1_000 where held.sent.filter({ $0.path.hasSuffix("/api/cron/jobs") }).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        appState.setActiveProfileForTesting(profile)
        let newer = Task { await appState.loadCronJobs() }
        for _ in 0..<1_000 where held.sent.filter({ $0.path.hasSuffix("/api/cron/jobs") }).count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(held.sent.filter { $0.path.hasSuffix("/api/cron/jobs") }.count, 3, "each profile change starts its own read")

        let cronReads = held.sent.indices.filter { held.sent[$0].path.hasSuffix("/api/cron/jobs") }
        let olderPlace = cronReads[0], newerPlace = cronReads[2]
        XCTAssertFalse(held.sent[newerPlace].query?.contains("work") ?? false)

        // The newer read lands first, then the older one: the older read
        // neither overwrites the newer list nor ends anything (#2113 review).
        try await held.answer(["jobs": [["id": "new", "enabled": true, "name": "New"]]], at: newerPlace)
        await newer.value
        XCTAssertEqual(appState.cronJobs.map(\.id), ["new"])
        XCTAssertFalse(appState.cronJobsLoading)
        try await held.answer(["jobs": [["id": "old", "enabled": true, "name": "Old"]]], at: olderPlace)
        await older.value
        XCTAssertEqual(appState.cronJobs.map(\.id), ["new"], "the older read commits nothing over the newer")

        held.releaseAll()
        await other.value
        XCTAssertFalse(appState.cronJobsLoading)
    }

    /// Pause answered while an older list read is still out: that read
    /// predates the action, so it lands on nothing and the job stays as
    /// Hermes answered it (issue 4267).
    func testAScheduledJobsActionOutlastsAnOlderListRead() async throws {
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: UUID())
        addTeardownBlock { @MainActor in
            held.releaseAll()
            held.bridge.invalidate()
        }
        let appState = makeAppState(registry: SavedDashboardRegistry())
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        let job = CronJob(enabled: true, id: "j1")
        appState.cronJobs = [job]

        let read = Task { await appState.loadCronJobs() }
        for _ in 0..<1_000 where !held.sent.contains(where: { $0.path.hasSuffix("/api/cron/jobs") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let action = Task { await appState.performCronAction(.pause, for: job) }
        try await held.answer(["id": "j1", "enabled": false, "name": "Morning"], toMethod: "POST")
        let paused = await action.value
        XCTAssertTrue(paused)
        XCTAssertEqual(appState.cronJobs.map(\.enabled), [false])

        // The list is read again after the pause, for what the older read
        // would have brought of the other jobs.
        for _ in 0..<1_000 where held.sent.filter({ $0.path.hasSuffix("/api/cron/jobs") }).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(held.sent.filter { $0.path.hasSuffix("/api/cron/jobs") }.count, 2)

        // The older read answers first, as it was sent first.
        try await held.answer(["jobs": [["id": "j1", "enabled": true, "name": "Morning"]]], toPathEnding: "/api/cron/jobs")
        await read.value
        XCTAssertEqual(appState.cronJobs.map(\.enabled), [false], "the read from before the pause puts nothing back")

        try await held.answer(["jobs": [
            ["id": "j1", "enabled": false, "name": "Morning"],
            ["id": "j2", "enabled": true, "name": "Noon"],
        ]], toPathEnding: "/api/cron/jobs")
        for _ in 0..<1_000 where appState.cronJobs.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appState.cronJobs.map(\.id), ["j1", "j2"], "the read after the pause lands")
        XCTAssertEqual(appState.cronJobs.map(\.enabled), [false, true])
        XCTAssertFalse(appState.cronJobsLoading)
    }

    /// A delete that lands after the profile changed is done on Hermes and
    /// leaves the new profile's list alone: its read, started since, lands
    /// (issue 4267).
    func testAScheduledJobsDeleteLandingAfterAProfileChangeLeavesTheNewProfilesRead() async throws {
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1", dashboardID: UUID())
        addTeardownBlock { @MainActor in
            held.releaseAll()
            held.bridge.invalidate()
        }
        let appState = makeAppState(registry: SavedDashboardRegistry())
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        let job = CronJob(enabled: true, id: "j1")
        appState.cronJobs = [job]

        let delete = Task { await appState.deleteCronJob(job) }
        try await held.waitForRequests(1, method: "DELETE")
        appState.setActiveProfileForTesting("work")
        let read = Task { await appState.loadCronJobs() }
        for _ in 0..<1_000 where !held.sent.contains(where: { $0.path.hasSuffix("/api/cron/jobs") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await held.answer([String: Any](), toMethod: "DELETE")
        let deleted = await delete.value
        XCTAssertTrue(deleted)

        try await held.answer(["jobs": [["id": "w1", "enabled": true, "name": "Work"]]], toPathEnding: "/api/cron/jobs")
        await read.value
        XCTAssertEqual(appState.cronJobs.map(\.id), ["w1"], "the new profile's own read lands")
        XCTAssertFalse(appState.cronJobsLoading)
    }

    func testFailedCredentialSwitchDoesNotBlockLaterSelection() async {
        // Switch to a credential dashboard whose auth fails (closed loopback
        // port), then switch to an authless dashboard: the later selection
        // wins, the failure surface belongs to it, and no connection is
        // installed. This is the sequential shape of the rapid-switch rule;
        // the in-flight overlap is fenced by the switch-generation guard in
        // restoreSavedCredentials/restoreSavedConnection.
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let loopback = dashboard("Local", "http://127.0.0.1:1")
        let desktop = dashboard("Desktop", "https://192.168.1.5:8080")
        let appState = makeAppState(registry: SavedDashboardRegistry(
            activeDashboardID: mac.id,
            dashboards: [mac, loopback, desktop]
        ))
        KeychainHelper.saveCredentials(
            DashboardCredentials(baseURL: "http://127.0.0.1:1", username: "u", password: "p", requiresFaceID: false),
            dashboardID: loopback.id
        )

        await appState.switchDashboard(to: loopback.id)
        XCTAssertEqual(appState.activeDashboardID, loopback.id)
        XCTAssertTrue(appState.showLogin)

        await appState.switchDashboard(to: desktop.id)

        XCTAssertEqual(appState.activeDashboardID, desktop.id)
        XCTAssertTrue(appState.showLogin)
        XCTAssertNil(appState.connection)
        XCTAssertFalse(appState.isConnected)
        // All three dashboards remain saved.
        XCTAssertEqual(appState.savedDashboardRegistry.dashboards.count, 3)
    }

    // MARK: - Native OAuth grants on switch

    private func makeAppState(
        registry: SavedDashboardRegistry,
        mintTicket: @escaping @MainActor (String) async throws -> String
    ) -> AppState {
        AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(mintTicket: mintTicket),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: makeAppearanceStore()
        )
    }

    private func grant() -> NativeOAuthTokenSet {
        NativeOAuthTokenSet(accessToken: "access", refreshToken: "refresh", expiresAt: 4_000_000_000, provider: "self-hosted", userID: "user")
    }

    /// A dashboard whose only saved sign-in is its OAuth grant (the saved
    /// session was cleared, or the first ticket never arrived) mints a
    /// ticket from that grant on a switch, the way cold launch does,
    /// instead of opening a sign-in it doesn't need.
    func testSwitchToAGrantOnlyDashboardMintsATicketFromTheGrant() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        var minted: [String] = []
        let appState = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            mintTicket: { baseURL in
                minted.append(baseURL)
                throw DashboardTicketBridgeError.signInRequired
            }
        )
        KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: track(vps.id))

        await appState.switchDashboard(to: vps.id)

        XCTAssertEqual(minted, [vps.normalizedURL], "The switch asks the grant for a ticket")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertTrue(appState.showLogin, "A refused grant ends at sign-in")
        XCTAssertNotNil(appState.pendingLoginFailure, "...saying why")
    }

    /// A switch runs to its end when the task that asked for it is
    /// cancelled halfway. A notification tap's route restarts when the
    /// switch retires the outgoing connection, and cancelling the target's
    /// sign-in there left Conduit on the login screen, connected to neither
    /// dashboard (issue 1888).
    func testCancellingTheCallerDoesNotStopASwitchHalfway() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        var caller: Task<Void, Never>?
        var mintSawCancellation: Bool?
        let appState = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            mintTicket: { _ in
                caller?.cancel()
                mintSawCancellation = Task.isCancelled
                throw DashboardTicketBridgeError.signInRequired
            }
        )
        KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: track(vps.id))

        caller = Task { await appState.switchDashboard(to: vps.id) }
        await caller?.value

        XCTAssertEqual(mintSawCancellation, false, "The caller's cancellation never reaches the target's sign-in")
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertFalse(appState.isConnecting, "Nothing is left connecting")
        XCTAssertNotNil(appState.pendingLoginFailure, "The sign-in ran to its answer")
    }

    /// Removing a dashboard while a switch to it is still signing in ends
    /// that switch: its answer never adds the dashboard back or selects it.
    func testRemovingADashboardMidSwitchEndsTheSwitch() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        var appState: AppState!
        appState = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            mintTicket: { _ in
                appState.removeDashboard(vps.id)
                return "ticket"
            }
        )
        KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: track(vps.id))

        await appState.switchDashboard(to: vps.id)

        XCTAssertNil(appState.savedDashboardRegistry.dashboard(with: vps.id), "The removed dashboard stays removed")
        XCTAssertNil(appState.activeDashboardID)
        XCTAssertNil(appState.connection, "Nothing connects to it")
    }

    /// Disconnecting while a switch is still signing in ends that switch:
    /// its answer never connects the dashboard the user just left.
    func testDisconnectingMidSwitchEndsTheSwitch() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        var appState: AppState!
        appState = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            mintTicket: { _ in
                appState.disconnect()
                return "ticket"
            }
        )
        KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: track(vps.id))

        await appState.switchDashboard(to: vps.id)

        XCTAssertNil(appState.connection, "Nothing connects after Disconnect")
        XCTAssertFalse(appState.isConnecting)
    }

    /// The sign-in screen's row for that dashboard: a tap reaches the grant
    /// and, when it is refused, shows why. It never does nothing.
    func testTappingAGrantOnlyDashboardRowIsNeverADeadTap() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        var minted = 0
        let appState = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            mintTicket: { _ in
                minted += 1
                throw DashboardTicketBridgeError.signInRequired
            }
        )
        KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: track(vps.id))
        XCTAssertEqual(appState.savedSignIn(for: vps.id), .session)
        let flow = LoginFlowModel()
        flow.attach(appState)

        await flow.open(vps)
        await flow.open(vps)

        XCTAssertEqual(minted, 2, "Every tap tries the grant")
        XCTAssertNotNil(appState.pendingLoginFailure, "The refusal is shown under the row")
    }

    /// A widget launch that expires while the ticket is minted stops before
    /// connecting and is settled on sign-in, as the other saved sign-ins are.
    func testAnExpiredWidgetLaunchStopsAGrantSwitchBeforeConnecting() async {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let vps = dashboard("VPS", "https://hermes.example.com")
        var leaseIsCurrent = true
        let appState = makeAppState(
            registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]),
            mintTicket: { _ in
                leaseIsCurrent = false
                return "ticket"
            }
        )
        KeychainHelper.saveNativeOAuthTokens(grant(), dashboardID: track(vps.id))

        await appState.switchDashboard(to: vps.id, widgetLease: WidgetLaunchLease(isCurrent: { leaseIsCurrent }))

        XCTAssertNil(appState.connection, "Nothing connects for an expired launch")
        XCTAssertFalse(appState.isConnecting)
        XCTAssertTrue(appState.showLogin)
        XCTAssertNotNil(KeychainHelper.loadNativeOAuthTokens(dashboardID: vps.id), "The grant stays for the next try")
    }

    // MARK: - Dashboard-scoped profile presentation (profile bleed)

    func testDefaultProfileNameAndPhotoDoNotFollowADashboardSwitch() throws {
        // Every Hermes server has a "default" profile. The label and photo
        // chosen for it on the primary dashboard must not appear on another.
        let primary = dashboard("Primary", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: primary.id, dashboards: [primary, review]))
        appState.saveDefaultProfileName("Atlas")
        try appState.saveProfileAvatarOnDevice(photoData(), for: "default")
        XCTAssertEqual(appState.profileDisplayName("default"), "Atlas")
        XCTAssertNotNil(appState.profileAvatarURL(for: "default"))

        appState.selectDashboardTarget(review.id)

        XCTAssertEqual(appState.defaultProfileName, ProfileAppearanceStore.defaultName)
        XCTAssertEqual(appState.profileDisplayName("default"), ProfileAppearanceStore.defaultName)
        XCTAssertNil(appState.profileAvatarURL(for: "default"))

        appState.saveDefaultProfileName("Reviewer")
        appState.selectDashboardTarget(primary.id)

        XCTAssertEqual(appState.defaultProfileName, "Atlas")
        XCTAssertNotNil(appState.profileAvatarURL(for: "default"))
        // A fresh launch reads the same per-dashboard state back.
        let relaunched = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: review.id, dashboards: [primary, review]))
        XCTAssertEqual(relaunched.defaultProfileName, "Reviewer")
        XCTAssertNil(relaunched.profileAvatarURL(for: "default"))
    }

    func testLegacyGlobalAppearanceIsAdoptedByTheFirstDashboardOnly() throws {
        let primary = dashboard("Primary", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        defaults.set("Atlas", forKey: ProfileAppearanceStore.legacyDefaultNameKey)
        try FileManager.default.createDirectory(at: avatarsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyAvatarsDirectory, withIntermediateDirectories: true)
        try photoData().write(to: avatarsRoot.appendingPathComponent(ProfileAppearanceStore.fileName(for: "default")))
        try photoData().write(to: legacyAvatarsDirectory.appendingPathComponent(ProfileAppearanceStore.fileName(for: "coder")))

        // Upgrade launch while the second dashboard is selected: the legacy
        // values still belong to the first one.
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: review.id, dashboards: [primary, review]))

        XCTAssertEqual(appState.defaultProfileName, ProfileAppearanceStore.defaultName)
        XCTAssertTrue(appState.profileAvatarURLs.isEmpty)
        XCTAssertNil(defaults.object(forKey: ProfileAppearanceStore.legacyDefaultNameKey))

        appState.selectDashboardTarget(primary.id)

        XCTAssertEqual(appState.defaultProfileName, "Atlas")
        XCTAssertEqual(Set(appState.profileAvatarURLs.keys), ["default", "coder"])
        // Loose legacy files were moved, so later loads cannot rediscover
        // them for another dashboard.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: avatarsRoot.appendingPathComponent(ProfileAppearanceStore.fileName(for: "default")).path
        ))
    }

    func testAChatsChecklistIsSavedOnlyThroughItsOwnDashboard() throws {
        // #1745: a tick queued on one Hermes must not be sent to the other
        // after a switch, which would accept the chat's ids and answer saved.
        let primary = dashboard("Primary", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: primary.id, dashboards: [primary, review]))
        let bridge = DashboardTicketBridge(baseURL: primary.normalizedURL)
        appState.installDashboardTicketBridgeForTesting(bridge)
        XCTAssertTrue(try appState.richChecklistBridge(for: primary.id) === bridge)

        appState.selectDashboardTarget(review.id)
        XCTAssertThrowsError(try appState.richChecklistBridge(for: primary.id), "the switch is under way")
        let reviewBridge = DashboardTicketBridge(baseURL: review.normalizedURL)
        appState.installDashboardTicketBridgeForTesting(reviewBridge)
        XCTAssertThrowsError(try appState.richChecklistBridge(for: primary.id), "the other Hermes")
        XCTAssertTrue(try appState.richChecklistBridge(for: review.id) === reviewBridge)
    }

    func testHiddenModelsAreRememberedPerDashboard() {
        let primary = dashboard("Primary", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: primary.id, dashboards: [primary, review]))
        appState.saveModelVisibility(ModelVisibility(hiddenProviders: ["openrouter"], hiddenModels: []))

        appState.selectDashboardTarget(review.id)
        XCTAssertEqual(appState.modelVisibility, ModelVisibility())

        appState.selectDashboardTarget(primary.id)
        XCTAssertEqual(appState.modelVisibility.hiddenProviders, ["openrouter"])
    }

    func testSwitchLandsOnTheTargetDashboardsOwnProfile() async {
        let primary = dashboard("Primary", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        defaults.set("work", forKey: "conduit.activeProfile")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: primary.id, dashboards: [primary, review]))
        appState.prepareChatResumeForConnection(to: primary.normalizedURL, dashboardID: primary.id)
        XCTAssertEqual(appState.activeProfile, "work")

        await appState.switchDashboard(to: review.id)

        // The review server was never used with "work": it starts on default.
        XCTAssertEqual(appState.activeDashboardID, review.id)
        XCTAssertEqual(appState.activeProfile, "default")
        XCTAssertEqual(defaults.string(forKey: "conduit.activeProfile"), "default")

        await appState.switchDashboard(to: primary.id)

        XCTAssertEqual(appState.activeProfile, "work")
    }

    func testRemovingADashboardDropsItsAppearance() throws {
        let primary = dashboard("Primary", "https://mac.tailnet.ts.net")
        let review = dashboard("Review", "https://review.example.com")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: review.id, dashboards: [primary, review]))
        appState.saveDefaultProfileName("Reviewer")
        try appState.saveProfileAvatarOnDevice(photoData(), for: "default")

        appState.removeDashboard(review.id)

        let store = makeAppearanceStore()
        XCTAssertEqual(store.loadDefaultName(dashboardID: review.id), ProfileAppearanceStore.defaultName)
        XCTAssertTrue(store.loadAvatarURLs(dashboardID: review.id).isEmpty)
    }

    // MARK: - Photos from Hermes

    func testMirroredPhotoKeepsHermesBytesAndIsScopedToItsDashboard() throws {
        let primary = UUID()
        let review = UUID()
        let store = makeAppearanceStore()
        let png = photoData()

        let saved = try store.saveMirroredAvatar(png, for: "coder", dashboardID: primary)
        let url = saved.url
        XCTAssertTrue(saved.changed)
        XCTAssertFalse(try store.saveMirroredAvatar(png, for: "coder", dashboardID: primary).changed, "the same bytes are not rewritten")

        XCTAssertEqual(try Data(contentsOf: url), png, "the Hermes bytes are kept as they are, transparency included")
        XCTAssertTrue(store.isMirrored("coder", dashboardID: primary))
        XCTAssertFalse(store.isMirrored("coder", dashboardID: review))
        XCTAssertEqual(store.loadAvatarURLs(dashboardID: primary)["coder"], url)
        XCTAssertThrowsError(try store.saveMirroredAvatar(Data("not an image".utf8), for: "coder", dashboardID: primary))
        XCTAssertEqual(try Data(contentsOf: url), png, "an unreadable answer leaves the copy alone")
    }

    func testDevicePhotoAndRemovalClearTheMirrorMark() throws {
        let primary = UUID()
        let store = makeAppearanceStore()
        _ = try store.saveMirroredAvatar(photoData(), for: "default", dashboardID: primary)

        _ = try store.saveAvatar(photoData(), for: "default", dashboardID: primary)
        XCTAssertFalse(store.isMirrored("default", dashboardID: primary), "a device pick is not a Hermes copy")
        XCTAssertNotNil(store.avatarData(for: "default", dashboardID: primary))

        _ = try store.saveMirroredAvatar(photoData(), for: "default", dashboardID: primary)
        store.removeAvatar(for: "default", dashboardID: primary)
        XCTAssertFalse(store.isMirrored("default", dashboardID: primary))
        XCTAssertNil(store.avatarData(for: "default", dashboardID: primary))

        _ = try store.saveMirroredAvatar(photoData(), for: "default", dashboardID: primary)
        store.removeAll(dashboardID: primary)
        XCTAssertFalse(store.isMirrored("default", dashboardID: primary))
    }

    func testRosterSyncFetchesUploadsOrDropsByWhereThePhotoCameFrom() {
        // Hermes has a picture: it wins, whatever is on the device.
        XCTAssertEqual(ProfileAvatarSyncAction.action(hermesHasAvatar: true, hasPhotoOnDevice: false, photoIsMirror: false), .fetch)
        XCTAssertEqual(ProfileAvatarSyncAction.action(hermesHasAvatar: true, hasPhotoOnDevice: true, photoIsMirror: false), .fetch)
        XCTAssertEqual(ProfileAvatarSyncAction.action(hermesHasAvatar: true, hasPhotoOnDevice: true, photoIsMirror: true), .fetch)
        // A photo picked here before photos moved to Hermes carries over.
        XCTAssertEqual(ProfileAvatarSyncAction.action(hermesHasAvatar: false, hasPhotoOnDevice: true, photoIsMirror: false), .upload)
        // A copy of a picture removed elsewhere goes.
        XCTAssertEqual(ProfileAvatarSyncAction.action(hermesHasAvatar: false, hasPhotoOnDevice: true, photoIsMirror: true), .dropMirror)
        XCTAssertEqual(ProfileAvatarSyncAction.action(hermesHasAvatar: false, hasPhotoOnDevice: false, photoIsMirror: false), .keep)
    }

    // MARK: - Avatar images

    private func photoData(_ color: UIColor, side: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }.pngData()!
    }

    private func averageColor(of image: UIImage) throws -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let cgImage = try XCTUnwrap(image.cgImage)
        // CoreGraphics owns the one-pixel buffer, so no pointer outlives its array.
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (CGFloat(pixel[0]) / 255, CGFloat(pixel[1]) / 255, CGFloat(pixel[2]) / 255)
    }

    func testAvatarImagesAreDownsampledAndFollowSavesAndRemoval() throws {
        let store = makeAppearanceStore()
        let dashboardID = UUID()
        let url = try store.saveAvatar(photoData(.red, side: 1_200), for: "default", dashboardID: dashboardID)

        let first = try XCTUnwrap(ProfileAvatarImageCache.image(at: url))
        let firstImage = try XCTUnwrap(first.cgImage)
        XCTAssertLessThanOrEqual(CGFloat(max(firstImage.width, firstImage.height)), ProfileAvatarImageCache.maxPixelSize)
        XCTAssertTrue(ProfileAvatarImageCache.image(at: url) === first, "a second read comes from the cache")
        XCTAssertGreaterThan(try averageColor(of: first).red, 0.8)

        // A new photo is written to the same file name.
        let replacedURL = try store.saveAvatar(photoData(.blue, side: 600), for: "default", dashboardID: dashboardID)
        XCTAssertEqual(replacedURL, url)
        let replaced = try XCTUnwrap(ProfileAvatarImageCache.image(at: url))
        XCTAssertGreaterThan(try averageColor(of: replaced).blue, 0.8)
        XCTAssertLessThan(try averageColor(of: replaced).red, 0.2)

        store.removeAvatar(for: "default", dashboardID: dashboardID)
        XCTAssertNil(ProfileAvatarImageCache.image(at: url))

        // A photo saved where a read had failed is read again.
        _ = try store.saveAvatar(photoData(.green, side: 300), for: "default", dashboardID: dashboardID)
        let restored = try XCTUnwrap(ProfileAvatarImageCache.image(at: url))
        XCTAssertGreaterThan(try averageColor(of: restored).green, 0.6)
    }
}

// MARK: - Finish setting up

extension AppStateMultiDashboardTests {
    func testANewDashboardOffersFinishSetupUntilItEnds() {
        let appState = makeAppState(registry: SavedDashboardRegistry())
        let id = track(appState.adoptDashboard(forNormalizedURL: "https://mac.tailnet.ts.net"))
        XCTAssertEqual(appState.dashboardsFinishingSetup, [id])
        // Only a connected dashboard shows the card.
        XCTAssertFalse(appState.showsFinishSetup)
        appState.isConnected = true
        XCTAssertTrue(appState.showsFinishSetup)

        appState.endFinishSetup()
        XCTAssertTrue(appState.dashboardsFinishingSetup.isEmpty)
        XCTAssertFalse(appState.showsFinishSetup)
        // Connecting again doesn't bring it back.
        _ = appState.adoptDashboard(forNormalizedURL: "https://mac.tailnet.ts.net")
        XCTAssertTrue(appState.dashboardsFinishingSetup.isEmpty)
    }

    func testDashboardsSavedBeforeAreNotOfferedFinishSetup() {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        _ = appState.adoptDashboard(forNormalizedURL: mac.normalizedURL)
        XCTAssertTrue(appState.dashboardsFinishingSetup.isEmpty)
    }

    func testRemovingADashboardForgetsItsFinishSetup() throws {
        let mac = dashboard("Mac", "https://mac.tailnet.ts.net")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac]))
        let added = track(try XCTUnwrap(appState.resolveDashboardID(forURL: "https://hermes.example.com", registerIfMissing: true)))
        XCTAssertEqual(appState.dashboardsFinishingSetup, [added])

        appState.removeDashboard(added)
        XCTAssertTrue(appState.dashboardsFinishingSetup.isEmpty)
    }

    func testFinishSetupPluginStepFollowsTheHostsReport() {
        let current = NotifierPluginStatus.recommendedVersion
        let running = NotifierPluginStatus.Runtime(loadedVersion: current, restartNeeded: false, bootID: nil)
        let reported = NotifierPluginStatus.State.reported(version: current, capabilities: Set(NotifierPluginStatus.usedCapabilities))
        XCTAssertEqual(FinishSetupStatus.plugin(NotifierPluginStatus(state: .unknown), updating: false), .unknown)
        XCTAssertEqual(FinishSetupStatus.plugin(NotifierPluginStatus(state: .predatesCapabilities), updating: false), .install)
        XCTAssertEqual(FinishSetupStatus.plugin(NotifierPluginStatus(state: .predatesCapabilities), updating: true), .updating)
        var listedOld = NotifierPluginStatus(state: .predatesCapabilities)
        listedOld.hostCopy = .old
        XCTAssertEqual(FinishSetupStatus.plugin(listedOld, updating: false), .update)
        listedOld.hostCopy = .missing
        XCTAssertEqual(FinishSetupStatus.plugin(listedOld, updating: false), .install)
        listedOld.hostCopy = nil
        XCTAssertEqual(FinishSetupStatus.plugin(listedOld, updating: false), .install)
        // On the host but not running: no Install for a copy Hermes already has.
        listedOld.hostCopy = .notServed
        XCTAssertEqual(FinishSetupStatus.plugin(listedOld, updating: false), .notRunning)
        XCTAssertEqual(FinishSetupStatus.plugin(listedOld, updating: true), .updating)
        XCTAssertEqual(FinishSetupStatus.plugin(NotifierPluginStatus(state: reported, runtime: running), updating: false), .done)
        XCTAssertEqual(
            FinishSetupStatus.plugin(NotifierPluginStatus(
                state: .reported(version: "0.10.0", capabilities: Set(NotifierPluginStatus.usedCapabilities))
            ), updating: false),
            .update
        )
        var waiting = running
        waiting.restartNeeded = true
        XCTAssertEqual(FinishSetupStatus.plugin(NotifierPluginStatus(state: reported, runtime: waiting), updating: false), .restart)
    }

    func testFinishSetupNotificationsStepNeedsIOSPermissionToo() {
        XCTAssertEqual(FinishSetupStatus.notifications(enabled: false, authorization: .notDetermined), .off)
        XCTAssertEqual(FinishSetupStatus.notifications(enabled: true, authorization: .authorized), .done)
        XCTAssertEqual(FinishSetupStatus.notifications(enabled: true, authorization: .provisional), .done)
        // Registered but iOS not asked (a reinstall keeps the registration).
        XCTAssertEqual(FinishSetupStatus.notifications(enabled: true, authorization: .notDetermined), .off)
        XCTAssertEqual(FinishSetupStatus.notifications(enabled: true, authorization: .denied), .denied)
        XCTAssertEqual(FinishSetupStatus.notifications(enabled: false, authorization: .denied), .denied)

        XCTAssertTrue(FinishSetupStatus(plugin: .done, notifications: .done, voiceReady: true).isComplete)
        XCTAssertFalse(FinishSetupStatus(plugin: .unknown, notifications: .done, voiceReady: true).isComplete)
        XCTAssertFalse(FinishSetupStatus(plugin: .done, notifications: .off, voiceReady: true).isComplete)
        XCTAssertFalse(FinishSetupStatus(plugin: .done, notifications: .done, voiceReady: false).isComplete)
    }
}

// MARK: - Answers from the dashboard switched away from

extension AppStateMultiDashboardTests {

    private final class Finished {
        var value = false
    }

    /// Connected to Mac through a bridge whose requests the test answers;
    /// VPS is the dashboard switched to (authless, so nothing connects).
    /// Helper models read the same kept slots as Voice replies, list
    /// each slot but Pulse's, and a pick Hermes' price check asks about
    /// comes back for the user to confirm, not as a refusal.
    func testHelperModelsShareTheSlotsAndAskBeforeAnExpensivePick() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let load = Task { try await appState.loadHelperModels() }
        try await held.waitForRequests(1)
        try await held.answer(["tasks": [
            ["task": "title_generation", "provider": "auto", "model": ""],
            ["task": "voice_chat", "provider": "openrouter", "model": "fast/model", "reasoning_effort": "none"],
            ["task": "pulse_memory", "provider": "auto", "model": "", "label": "Pulse memory", "plugin": "conduit_push"],
        ]])
        let slots = try await load.value
        XCTAssertEqual(slots.map(\.id), ["title_generation", "voice_chat"])
        XCTAssertEqual(appState.keptHelperModels()?.map(\.id), ["title_generation", "voice_chat"])
        XCTAssertEqual(appState.keptVoiceReplyModel()?.model, "fast/model", "Voice replies opens on the same read")
        XCTAssertEqual(appState.keptHelperModel(task: "title_generation")?.followsChats, true)

        let pick = VoiceReplyModelSetting(task: "title_generation", provider: "openrouter", model: "big/model", reasoningEffort: nil)
        let save = Task { await appState.setHelperModel(pick, confirmed: false) }
        try await held.waitForRequests(2)
        try await held.answer(["ok": false, "confirm_required": true, "confirm_message": "big/model costs $75 per million tokens."])
        let result = await save.value
        XCTAssertEqual(result, .needsConfirmation("big/model costs $75 per million tokens."))
        XCTAssertEqual(held.sent.map(\.path), [AppState.KeptRoute.modelAuxiliary, "/api/model/set"])

        // Taken with the user's yes: the kept slots follow the save before
        // the read after it answers, or if it never does.
        let confirmed = Task { await appState.setHelperModel(pick, confirmed: true) }
        try await held.waitForRequests(3)
        try await held.answer(["ok": true, "scope": "auxiliary", "tasks": ["title_generation"]])
        let confirmedResult = await confirmed.value
        XCTAssertEqual(confirmedResult, .saved)
        XCTAssertEqual(appState.keptHelperModel(task: "title_generation")?.model, "big/model")
        XCTAssertEqual(appState.keptHelperModel(task: "title_generation")?.provider, "openrouter")
        XCTAssertEqual(appState.keptVoiceReplyModel()?.model, "fast/model", "the other slots stay as kept")
        // The read after the save answers before the test ends, so nothing
        // of this AppState is left running once it's gone.
        try await held.waitForRequests(4)
        try await held.answer(["tasks": [
            ["task": "title_generation", "provider": "openrouter", "model": "big/model"],
            ["task": "voice_chat", "provider": "openrouter", "model": "fast/model", "reasoning_effort": "none"],
        ]])
        for _ in 0..<100 where appState.keptHelperModels(includingSetElsewhere: true)?.count != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appState.keptHelperModels(includingSetElsewhere: true).map { Set($0.map(\.id)) },
                       Set(["title_generation", "voice_chat"]), "the read after the save is kept")
    }

    /// Edit Bot > Work's Watch Model reads and saves the work watch's slot in
    /// the bot's own profile, kept apart from the open profile's slots.
    func testAnotherProfilesHelperModelIsReadAndSavedInThatProfile() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let load = Task { try await appState.loadHelperModels(inProfile: "second") }
        try await held.waitForRequests(1)
        try await held.answer(["tasks": [
            ["task": HelperModelSlot.workWatch, "provider": "auto", "model": "", "label": "Conduit work watch", "plugin": "conduit_push"],
        ]])
        let slots = try await load.value
        XCTAssertEqual(slots.map(\.id), [HelperModelSlot.workWatch])
        XCTAssertEqual(held.sent.first?.query, "profile=second")
        XCTAssertEqual(appState.keptHelperModel(task: HelperModelSlot.workWatch, inProfile: "second")?.followsChats, true)
        XCTAssertNil(appState.keptHelperModels(), "the open profile's kept slots are untouched")

        let pick = VoiceReplyModelSetting(task: HelperModelSlot.workWatch, provider: "openrouter", model: "fast/watch", reasoningEffort: nil)
        let save = Task { await appState.setHelperModel(pick, confirmed: true, profile: "second") }
        try await held.waitForRequests(2)
        try await held.answer(["ok": true, "scope": "auxiliary", "tasks": [HelperModelSlot.workWatch]])
        let saved = await save.value
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(held.sent.map(\.path), [AppState.KeptRoute.modelAuxiliary, "/api/model/set"],
                       "no read of the open profile follows another profile's save")
        XCTAssertEqual(held.sent.last?.query, "profile=second")
        XCTAssertEqual(appState.keptHelperModel(task: HelperModelSlot.workWatch, inProfile: "second")?.model, "fast/watch")
        XCTAssertNil(appState.keptHelperModels())

        // Another profile's save leaves the open profile's read under way
        // shared: a reader asking after the save joins it.
        let open = Task { try await appState.loadHelperModels() }
        try await held.waitForRequests(3)
        let again = Task { await appState.setHelperModel(pick, confirmed: true, profile: "second") }
        try await held.waitForRequests(4)
        try await held.answer(["ok": true, "scope": "auxiliary", "tasks": [HelperModelSlot.workWatch]], at: 1)
        let savedAgain = await again.value
        XCTAssertEqual(savedAgain, .saved)
        let joined = Task { try await appState.loadHelperModels() }
        for _ in 0..<5 { await Task.yield() }
        try await held.answer(["tasks": [["task": "title_generation", "provider": "auto", "model": ""]]])
        let openSlots = try await open.value
        let joinedSlots = try await joined.value
        XCTAssertEqual(openSlots.map(\.id), ["title_generation"])
        XCTAssertEqual(joinedSlots.map(\.id), ["title_generation"])
        XCTAssertEqual(held.sent.count, 4, "the reader after the save joined the open profile's read")
    }

    /// The Model page and its Helper models section read together: one
    /// request answers both.
    func testHelperModelReadersAskingTogetherShareOneRead() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let page = Task { try await appState.loadHelperModels() }
        try await held.waitForRequests(1)
        let section = Task { try await appState.loadHelperModels() }
        for _ in 0..<5 { await Task.yield() }
        try await held.answer(["tasks": [["task": "title_generation", "provider": "auto", "model": ""]]])
        let pageSlots = try await page.value
        let sectionSlots = try await section.value
        XCTAssertEqual(pageSlots.map(\.id), ["title_generation"])
        XCTAssertEqual(sectionSlots.map(\.id), ["title_generation"])
        XCTAssertEqual(held.sent.map(\.path), [AppState.KeptRoute.modelAuxiliary], "one request for both")
    }

    /// A read asked after a save isn't answered by one asked before it: it
    /// joins the read the save starts.
    func testAHelperModelSaveDropsTheSharedRead() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let before = Task { try await appState.loadHelperModels() }
        try await held.waitForRequests(1)
        let pick = VoiceReplyModelSetting(task: "title_generation", provider: "openrouter", model: "big/model", reasoningEffort: nil)
        let save = Task { await appState.setHelperModel(pick, confirmed: true) }
        try await held.waitForRequests(2)
        try await held.answer(["ok": true, "scope": "auxiliary", "tasks": ["title_generation"]], at: 1)
        let saved = await save.value
        XCTAssertEqual(saved, .saved)
        try await held.waitForRequests(3)
        let after = Task { try await appState.loadHelperModels() }
        for _ in 0..<5 { await Task.yield() }

        try await held.answer(["tasks": [["task": "title_generation", "provider": "auto", "model": ""]]])
        _ = try await before.value
        try await held.answer(["tasks": [["task": "title_generation", "provider": "openrouter", "model": "big/model"]]])
        let afterSlots = try await after.value
        XCTAssertEqual(afterSlots.first?.setting.model, "big/model", "the read after the save")
        XCTAssertEqual(held.sent.map(\.path), [AppState.KeptRoute.modelAuxiliary, "/api/model/set", AppState.KeptRoute.modelAuxiliary],
                       "the read after the save joined the save's own")
    }

    /// A read is shared across spellings of one profile, as a save drops it.
    func testHelperModelReadersShareOneReadAcrossAProfilesSpellings() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let first = Task { try await appState.loadHelperModels() }
        try await held.waitForRequests(1)
        appState.setActiveProfileForTesting(" Default ")
        let second = Task { try await appState.loadHelperModels() }
        for _ in 0..<5 { await Task.yield() }
        try await held.answer(["tasks": [["task": "title_generation", "provider": "auto", "model": ""]]],
                              toPathEnding: AppState.KeptRoute.modelAuxiliary)
        let firstSlots = try await first.value
        let secondSlots = try await second.value
        XCTAssertEqual(firstSlots.map(\.id), ["title_generation"])
        XCTAssertEqual(secondSlots.map(\.id), ["title_generation"])
        XCTAssertEqual(held.sent.filter { $0.path == AppState.KeptRoute.modelAuxiliary }.count, 1, "one request for both")
    }

    /// A save drops its own profile's read even when that profile isn't
    /// open: a switch leaves a read under way, and switching back mustn't
    /// join it and show the pick from before the save.
    func testAHelperModelSaveDropsItsProfilesReadAfterASwitchAway() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let before = Task { try await appState.loadHelperModels() }
        try await held.waitForRequests(1)
        appState.setActiveProfileForTesting("second")
        let pick = VoiceReplyModelSetting(task: "title_generation", provider: "openrouter", model: "big/model", reasoningEffort: nil)
        let save = Task { await appState.setHelperModel(pick, confirmed: true, profile: "default") }
        try await held.answer(["ok": true, "scope": "auxiliary", "tasks": ["title_generation"]], toPathEnding: "/api/model/set")
        let saved = await save.value
        XCTAssertEqual(saved, .saved)
        appState.setActiveProfileForTesting("default")
        let after = Task { try await appState.loadHelperModels() }
        let reads = { held.sent.filter { $0.path == AppState.KeptRoute.modelAuxiliary }.count }
        for _ in 0..<200 where reads() < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(reads(), 2, "the read after the save is its own, not the one from before it")
        try await held.answer(["tasks": [["task": "title_generation", "provider": "auto", "model": ""]]],
                              toPathEnding: AppState.KeptRoute.modelAuxiliary)
        _ = try await before.value
        try await held.answer(["tasks": [["task": "title_generation", "provider": "openrouter", "model": "big/model"]]],
                              toPathEnding: AppState.KeptRoute.modelAuxiliary)
        let afterSlots = try await after.value
        XCTAssertEqual(afterSlots.first?.setting.model, "big/model", "the pick from the save, not from before it")
    }

    private func heldSwitchFixture() -> (appState: AppState, held: HeldDashboardRequests, vps: SavedDashboard) {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        let appState = makeAppState(registry: SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps]))
        let held = HeldDashboardRequests(baseURL: mac.normalizedURL, dashboardID: mac.id)
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        addTeardownBlock { @MainActor in held.releaseAll() }
        return (appState, held, vps)
    }

    /// Issue 5271: a switch that ends a Classic call first tells the Hermes
    /// left that the call is over, while its bridge still works, or its
    /// calls would be held back until the presence ran out.
    func testASwitchThatEndsAClassicCallLetsGoOfItsCallPresence() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        // The server used last, which the switch leaves: it ends the call.
        let left = try XCTUnwrap(appState.activeDashboardID)
        defaults.set(left.uuidString, forKey: AppState.chatResumeServerIdentityKey)
        appState.applyNotifierPluginReport(["ok": true, "version": "0.326.0", "capabilities": ["hermes-call-presence"]])
        let controller = appState.voiceConversationController
        defer { controller.stop() }
        controller.beginVoiceTurn(sessionID: "session")
        try await held.waitForRequests(1, method: "PUT")
        try await held.answer(["ok": true], toMethod: "PUT")

        let switching = Task { await appState.switchDashboard(to: vps.id) }
        try await held.waitForRequests(2, method: "PUT")
        XCTAssertEqual(appState.activeDashboardID, left, "nothing changes until it has gone")
        XCTAssertFalse(held.bridge.isInvalidated)
        let release = try XCTUnwrap(held.requests(method: "PUT").last)
        XCTAssertTrue(release.path.hasSuffix("/calls/presence"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: release.body ?? Data()) as? [String: Any])
        XCTAssertEqual(body["hold_s"] as? Int, 0)
        try await held.answer(["ok": true], toMethod: "PUT")
        await switching.value
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertFalse(controller.hasConversationSession)
        XCTAssertTrue(held.bridge.isInvalidated)
        XCTAssertNil(appState.hermesCallPresenceTask)
        XCTAssertEqual(held.requests(method: "PUT").count, 2)
    }

    /// A Hermes that never answers holds a switch up for a moment only, and
    /// a switch nobody wants any more leaves the call its presence.
    func testASwitchWaitsOnlyAMomentForTheCallPresence() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let left = try XCTUnwrap(appState.activeDashboardID)
        defaults.set(left.uuidString, forKey: AppState.chatResumeServerIdentityKey)
        appState.applyNotifierPluginReport(["ok": true, "version": "0.326.0", "capabilities": ["hermes-call-presence"]])
        let controller = appState.voiceConversationController
        defer { controller.stop() }
        controller.beginVoiceTurn(sessionID: "session")
        try await held.waitForRequests(1, method: "PUT")
        try await held.answer(["ok": true], toMethod: "PUT")

        let givenUp = ScheduledJobsAskDone()
        let dropped = Task { await appState.switchDashboard(to: vps.id, stillWanted: { !givenUp.done }) }
        try await held.waitForRequests(2, method: "PUT")
        givenUp.done = true
        try await held.answer(["ok": true], toMethod: "PUT")
        await dropped.value
        XCTAssertEqual(appState.activeDashboardID, left)
        XCTAssertTrue(controller.isConversationInUse)
        try await held.waitForRequests(3, method: "PUT")  // held again
        try await held.answer(["ok": true], toMethod: "PUT")

        await appState.switchDashboard(to: vps.id)  // never answered
        XCTAssertEqual(appState.activeDashboardID, vps.id)
        XCTAssertFalse(controller.hasConversationSession)
    }

    private func macSession(_ id: String) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: nil,
            alternateIds: [],
            title: "On the Mac",
            model: "m",
            updatedLabel: "",
            profile: nil,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }

    /// A model save whose /api/model/set landed before a profile switch on
    /// the same dashboard still writes that profile's config: Hermes already
    /// uses the new model there, and the defaults must say so. The catalog
    /// and the model's info are read again after, so the copies kept for the
    /// Model page follow the save (#1533).
    func testAModelSaveLandedBeforeAProfileSwitchStillWritesItsProfileConfig() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let save = Task { await appState.setProfileMainModel(provider: "p", model: "m", reasoning: "low") }
        try await held.waitForRequests(1)       // /api/model/set
        appState.setActiveProfileForTesting("work")
        try await held.answer()                 // the model change landed
        try await held.waitForRequests(2)       // the captured profile's config read
        try await held.answer(["model": ["default": "old"]])
        try await held.waitForRequests(3)       // ... and its write
        try await held.answer()
        let saved = await save.value
        try await held.waitForRequests(4)       // the catalog
        try await held.answer()
        try await held.waitForRequests(5)       // the model's info
        try await held.answer()

        XCTAssertTrue(saved)
        XCTAssertEqual(held.sent.map(\.method), ["POST", "GET", "PUT", "GET", "GET"])
        XCTAssertEqual(held.sent.suffix(2).map(\.path), ["/api/model/options", "/api/model/info"])
        XCTAssertTrue(held.sent.allSatisfy { !$0.path.contains("work") }, "every request is the captured profile's")
        XCTAssertNil(appState.errorMessage)
    }

    func testAnArchiveAnsweredAfterASwitchChangesNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let archive = Task { await appState.archiveSession(self.macSession("mac-1")) }
        try await held.answer()             // the mutation snapshot read
        try await held.waitForRequests(2)   // the archive itself

        await appState.switchDashboard(to: vps.id)
        try await held.answer()             // the Mac archived it, after the switch
        let archived = await archive.value

        XCTAssertFalse(archived)
        XCTAssertTrue(appState.archivedSessions.isEmpty, "the Mac's chat never lands in the VPS's Archived list")
        XCTAssertNil(appState.pinSyncNotice, "nothing about the Mac's chat is said over the VPS")
    }

    /// #3287's review (issue 3324): archiving and restoring take the same
    /// chat's rows from the Archived list, never another chat there that
    /// only shares one of its aliases (`isRemovedWith`).
    func testArchiveAndRestoreLeaveAnArchivedChatThatSharesOnlyAnAlias() async throws {
        let (appState, held, _) = heldSwitchFixture()
        var chat = macSession("mac-1")
        chat.alternateIds = ["run-shared"]
        var sibling = macSession("mac-2")
        sibling.alternateIds = ["run-shared"]
        sibling.isArchived = true
        var sameChatEarlier = macSession("run-old")
        sameChatEarlier.storedSessionId = chat.durableKey
        sameChatEarlier.isArchived = true
        appState.sessions = [chat]
        appState.archivedSessions = [sibling, sameChatEarlier]

        let archive = Task { await appState.archiveSession(chat) }
        try await held.answer()             // the mutation snapshot read
        try await held.waitForRequests(2)   // the archive itself
        try await held.answer()
        let archived = await archive.value
        XCTAssertTrue(archived)
        XCTAssertEqual(appState.archivedSessions.map(\.id), ["mac-1", "mac-2"],
                       "the same chat's older row goes, the alias-only sibling stays")
        XCTAssertTrue(appState.sessions.isEmpty)

        var restoring = chat
        restoring.isArchived = true
        let restore = Task { await appState.restoreArchivedSession(restoring) }
        try await held.waitForRequests(3)   // the mutation snapshot read
        try await held.answer()
        try await held.waitForRequests(4)   // the restore itself
        try await held.answer()
        let restored = await restore.value
        XCTAssertTrue(restored)
        XCTAssertEqual(appState.archivedSessions.map(\.id), ["mac-2"], "the sibling stays archived")
        XCTAssertEqual(appState.sessions.map(\.id), ["mac-1"], "only the restored chat comes back")
        XCTAssertEqual(appState.sessions.first?.isArchived, false)
    }

    func testADeleteAnsweredAfterASwitchSaysNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let store = appState.offlineChatCacheForTesting
        store.record(
            dashboardID: mac,
            profile: appState.activeProfile,
            sessionID: "mac-1",
            title: "On the Mac",
            messages: [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")],
            sessions: [macSession("mac-1")]
        )
        let artifactsPage = try XCTUnwrap(ArtifactsClient.keptRoute(
            ArtifactSource(profile: appState.activeProfile, sessionIDs: []), filter: .all, query: "", showMissing: true
        ))
        store.recordAnswer(
            ["ok": true, "items": [["session_id": "mac-1", "message_id": 2], ["session_id": "mac-2", "message_id": 1]]],
            route: artifactsPage, dashboardID: mac, profile: appState.activeProfile
        )
        // A call in the chat (issue 3141): it lets go of the deleted chat
        // even though Hermes answered after the switch.
        let callChat = VoiceThreadTarget(runtimeSessionID: "mac-1", storedSessionID: nil, title: "On the Mac")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(callChat)
        let delete = Task { await appState.deleteSession(self.macSession("mac-1")) }
        try await held.answer()
        try await held.waitForRequests(2)

        await appState.switchDashboard(to: vps.id)
        // The call is the Mac's, going on across the switch.
        appState.liveCallDashboardID = mac
        appState.minimisedLiveVoice = .gptLive
        appState.voiceBackgroundJobSupervisor.attachLiveThread(callChat)
        try await held.answer()
        let deleted = await delete.value

        XCTAssertFalse(deleted, "the delete's result belongs to the Mac, not the dashboard now showing")
        XCTAssertTrue(appState.voiceBackgroundJobSupervisor.isDeletedChat(callChat), "the call's supervisor knows its chat is gone")
        XCTAssertNil(appState.voiceBackgroundJobSupervisor.liveThread, "and the call let go of it")
        // Issue 3147: it was deleted on the Mac. The VPS's chat under the
        // same id isn't gone, and a call there can be attached to it.
        appState.minimisedLiveVoice = nil
        appState.liveCallDashboardID = nil
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.isDeletedChat(callChat))
        XCTAssertNil(appState.pinSyncNotice)
        XCTAssertNil(store.loadTranscript("mac-1", dashboardID: mac, profile: "default"), "the Mac's saved copy of the deleted chat still goes (#1040)")
        XCTAssertNil(store.load(dashboardID: mac, profile: "default")?.lastSessionID)
        let rows = store.keptAnswer(artifactsPage, dashboardID: mac, profile: "default")?["items"] as? [[String: Any]]
        XCTAssertEqual(rows?.compactMap { $0["session_id"] as? String }, ["mac-2"], "and its rows the Mac's kept Artifacts page (#1533)")
    }

    /// Issue 3147: another profile's chat deleted from All, answered after
    /// a switch. What the phone keeps for the Mac follows the delete; the
    /// VPS's chat under the same id, in a profile of the same name, keeps
    /// its YOLO override, its star, its pins and its place in a call.
    func testAnotherProfilesDeleteAnsweredAfterASwitchKeepsToItsDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        // All lists the row under its own profile once the dashboard lists it.
        appState.profiles = ["default", "work"]
        var row = macSession("work-1")
        row.profile = "work"
        let store = appState.offlineChatCacheForTesting
        store.record(
            dashboardID: mac,
            profile: "work",
            sessionID: "work-1",
            title: "On the Mac",
            messages: [ChatMessage(id: "m", role: .user, content: "hi", timestamp: "1")],
            sessions: [row]
        )
        let pin = PinnedReply(sessionID: "work-1", message: ChatMessage(id: "a", role: .assistant, content: "Plan", timestamp: ""),
                              chatTitle: "On the Mac")
        let macPins = PinnedReplyOwner(dashboard: AppState.dashboardPreferenceBucket(mac), profile: "work")
        let vpsPins = PinnedReplyOwner(dashboard: AppState.dashboardPreferenceBucket(vps.id), profile: "work")
        appState.setPinnedReplies([pin], of: macPins)
        appState.setPinnedReplies([pin], of: vpsPins)
        appState.persistPinnedReplies()
        let delete = Task { await appState.deleteOtherProfileSession(row) }
        try await held.answer()             // the mutation snapshot read
        try await held.waitForRequests(2)   // the delete itself

        await appState.switchDashboard(to: vps.id)
        // The VPS has a chat under the same id.
        appState.sessionYoloStore.setOverride(true, for: "work", sessionID: "work-1")
        appState.setSessionStarred(row, starred: true, profile: "work")
        try await held.answer()             // the Mac deleted it, after the switch
        let deleted = await delete.value

        XCTAssertFalse(deleted, "the delete's result belongs to the Mac, not the dashboard now showing")
        XCTAssertNil(store.loadTranscript("work-1", dashboardID: mac, profile: "work"), "the Mac's saved copy goes (#1040)")
        XCTAssertTrue(appState.pinnedReplies(of: macPins).isEmpty, "and its pinned replies there")
        XCTAssertEqual(appState.pinnedReplies(of: vpsPins).map(\.id), [pin.id], "the VPS's pins under that id stay")
        XCTAssertEqual(appState.sessionYoloStore.storedOverride(for: "work", sessionID: "work-1"), true)
        XCTAssertTrue(appState.sessionStars.isStarred(row, profile: "work"))
        XCTAssertNil(appState.pinSyncNotice, "nothing about the Mac's chat is said over the VPS")
        XCTAssertFalse(
            appState.voiceBackgroundJobSupervisor.isDeletedChat(
                VoiceThreadTarget(runtimeSessionID: "work-1", storedSessionID: nil, title: "", profile: "work")),
            "a call on the VPS can still be attached to its chat under that id"
        )
    }

    /// Issue 3147: a bot deleted on the Mac, answered after a switch. Its
    /// pinned replies go from the Mac; the VPS's profile of the same name
    /// keeps its pins and its stars, and no failure is said over the VPS.
    func testABotDeleteAnsweredAfterASwitchKeepsToItsDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        appState.isConnected = true
        let bot = BotProfile(
            name: "helper", botTitle: nil, displayName: "Helper", profileDescription: "", model: nil, provider: nil,
            hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "helper-chat", resolvedID: nil, lastActive: nil, preview: nil),
            lastActive: nil
        )
        XCTAssertTrue(appState.canDeleteBot(bot))
        let pin = PinnedReply(sessionID: "helper-1", message: ChatMessage(id: "a", role: .assistant, content: "Plan", timestamp: ""),
                              chatTitle: "Helper")
        let macPins = PinnedReplyOwner(dashboard: AppState.dashboardPreferenceBucket(mac), profile: "helper")
        let vpsPins = PinnedReplyOwner(dashboard: AppState.dashboardPreferenceBucket(vps.id), profile: "helper")
        appState.setPinnedReplies([pin], of: macPins)
        appState.setPinnedReplies([pin], of: vpsPins)
        appState.persistPinnedReplies()
        let delete = Task { await appState.deleteBot(bot) }
        func deleteSent() -> Bool { held.sent.contains { $0.method == "DELETE" && $0.path.hasSuffix("/api/profiles/helper") } }
        for _ in 0..<1_000 where !deleteSent() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(deleteSent())

        await appState.switchDashboard(to: vps.id)
        // The VPS has a profile of the same name, with a starred chat.
        var vpsChat = macSession("helper-1")
        vpsChat.profile = "helper"
        appState.setSessionStarred(vpsChat, starred: true, profile: "helper")
        try await held.answer([String: Any](), toPathEnding: "/api/profiles/helper")   // the Mac deleted it, after the switch
        let failure = await delete.value

        XCTAssertNil(failure, "Hermes deleted it: no failure is said over the VPS")
        XCTAssertTrue(appState.pinnedReplies(of: macPins).isEmpty, "its pinned replies go from the Mac")
        XCTAssertEqual(appState.pinnedReplies(of: vpsPins).map(\.id), [pin.id], "the VPS's profile of that name keeps its own")
        XCTAssertTrue(appState.sessionStars.isStarred(vpsChat, profile: "helper"), "and its stars")
    }

    func testLivePageReadsFollowTheKeptBridgeWithoutAScreenReconnect() {
        let (appState, _, vps) = heldSwitchFixture()
        let source = PageSource(profile: "helper", dashboardID: vps.id)
        let own = PageSource(profile: "helper")
        appState.isConnected = true
        let original = appState.pageBridge(for: own)
        XCTAssertNotNil(original)
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let first = DashboardTicketBridge(baseURL: vps.normalizedURL)
        let second = DashboardTicketBridge(baseURL: vps.normalizedURL)
        for bridge in [first, second] {
            appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
                client: HermesClient(connection: connection, profile: "default"),
                bridge: bridge, connection: connection, keptAt: Date())
            XCTAssertEqual(appState.pageBridge(for: source), ObjectIdentifier(bridge))
            XCTAssertEqual(appState.pageBridge(for: own), original)
        }
        appState.keptDashboardRuntimes[vps.id] = nil
        XCTAssertNil(appState.pageBridge(for: source))
    }

    /// Stage 4c (#4059 review): a kept chat on another combined dashboard
    /// asks its guesses of that dashboard's bridge, under its own profile,
    /// never the dashboard on screen's.
    func testAFarKeptChatsGuessesGoToItsOwnDashboard() throws {
        let (appState, held, vps) = heldSwitchFixture()
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge, connection: connection, keptAt: Date())
        let far = BackgroundChat(sessionIDs: ["far-1"], durableSessionID: "far-1", title: "On the VPS", dashboardID: vps.id,
                                 profile: "helper", isBotChat: false, rows: [], streamingText: "")

        let kept = appState.predictiveTarget(profile: far.profile, keptChat: far)
        XCTAssertTrue(kept.bridge === farHeld.bridge, "its own dashboard's bridge")
        XCTAssertFalse(kept.bridge === held.bridge)
        XCTAssertTrue(kept.path.contains("helper"), kept.path)
        let onScreen = appState.predictiveTarget(profile: appState.activeProfile)
        XCTAssertTrue(onScreen.bridge === held.bridge, "the chat on screen's stays the screen's")
    }

    /// Issue 3147: another combined dashboard's chat deleted in place, on
    /// its own runtime, with a chat under the same id on the dashboard on
    /// screen. Only the far chat goes: the screen's keeps its row, its YOLO
    /// override, its star, its place in the Archived list and its call.
    /// Issue 4458: a link naming the far chat open in place by its stored
    /// id is the chat on screen, so nothing hides while it opens; another
    /// chat of that dashboard is still another chat.
    func testALinkToTheFarChatOnScreenByItsStoredIdHidesNothing() throws {
        let (appState, _, vps) = heldSwitchFixture()
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        var farRow = macSession("far-runtime")
        farRow.storedSessionId = "far-stored"
        kept.runtime.sessions = [farRow, macSession("far-other")]
        appState.sessions = [macSession("screen-chat")]
        // The chat id first: setting it notes the chat on screen's dashboard
        // (the one in scope, the Mac's), which would clear a far owner set before.
        appState.activeSessionId = "far-runtime"
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "default")

        let toStored = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["far-stored"]), generation: toStored, dashboardID: vps.id)
        XCTAssertFalse(appState.chatScreenAwaitsAnotherChat, "the far chat on screen, by its stored id")
        appState.finishChatViewportTransition(generation: toStored)

        let toOther = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["far-other"]), generation: toOther, dashboardID: vps.id)
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat, "another of its dashboard's chats")
        appState.finishChatViewportTransition(generation: toOther)
    }

    /// GLM on #4652: the hang-up's stored-id lookup asks the call's own
    /// client, then its dashboard's now by that dashboard's id (the
    /// hang-up has handed the call's state back by then), and never the
    /// screen's while another dashboard shows.
    func testAHangUpsStoredIDLookupAsksTheCallsDashboardByItsID() throws {
        let (appState, _, vps) = heldSwitchFixture()
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        let reconnected = try XCTUnwrap(kept.runtime.client)
        kept.runtime.isConnected = true
        let started = HermesClient(connection: connection, profile: "default")

        let clients = appState.storedChatIDClients(using: started, dashboardID: vps.id, screenIsTheCalls: false)
        XCTAssertEqual(clients.count, 2)
        XCTAssertTrue(clients[0] === started, "the call's own client first")
        XCTAssertTrue(clients[1] === reconnected, "then its dashboard's now")
        XCTAssertFalse(clients.contains { $0 === appState.client }, "never the screen's while another dashboard shows")

        kept.runtime.isConnected = false
        XCTAssertEqual(appState.storedChatIDClients(using: started, dashboardID: vps.id, screenIsTheCalls: false).count, 1,
                       "a dropped connection isn't waited for")
        XCTAssertTrue(appState.storedChatIDClients(using: nil, dashboardID: vps.id, screenIsTheCalls: false).isEmpty)
    }

    /// Issue 4534: two far chats sharing one runtime id. The screen holds
    /// only that id, so opening the other by its stored id is another chat:
    /// the chat being left hides while it opens. The shared id itself still
    /// names the chat on screen.
    func testAFarChatSharingTheRuntimeIdOnScreenIsAnotherChat() throws {
        let (appState, _, vps) = heldSwitchFixture()
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        var farRow = macSession("far-runtime")
        farRow.storedSessionId = "far-stored"
        var twin = macSession("far-runtime")
        twin.storedSessionId = "far-twin"
        kept.runtime.sessions = [farRow, twin]
        appState.sessions = [macSession("screen-chat")]
        appState.activeSessionId = "far-runtime"
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "default")

        let toTwin = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["far-twin"]), generation: toTwin, dashboardID: vps.id)
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat, "the other chat on the shared runtime id")
        appState.finishChatViewportTransition(generation: toTwin)

        // A push and Needs you name both ids: the twin's stored id still makes it another chat (GLM on #4649).
        let toTwinByBoth = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["far-runtime", "far-twin"]), generation: toTwinByBoth, dashboardID: vps.id)
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat, "the twin named by both its ids")
        appState.finishChatViewportTransition(generation: toTwinByBoth)

        // The chat on screen named by both its ids reads the same way: with
        // twins on the runtime id they can't be told apart, so it's covered
        // briefly rather than the twin left showing (the ruling's trade-off).
        let toSelfByBoth = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["far-runtime", "far-stored"]), generation: toSelfByBoth, dashboardID: vps.id)
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat, "the stored id is one only some chats on the runtime id carry")
        appState.finishChatViewportTransition(generation: toSelfByBoth)

        let toShared = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["far-runtime"]), generation: toShared, dashboardID: vps.id)
        XCTAssertFalse(appState.chatScreenAwaitsAnotherChat, "the id on screen")
        appState.finishChatViewportTransition(generation: toShared)

        let once = AppState.farChatIDsOnScreen("far-runtime", rows: [farRow, farRow])
        XCTAssertEqual(once.ids, ["far-runtime", "far-stored"], "one chat listed twice keeps its ids")
        XCTAssertTrue(once.twins.isEmpty)
        XCTAssertEqual(AppState.farChatIDsOnScreen("far-runtime", rows: [farRow, twin]).twins, ["far-stored", "far-twin"])
    }

    func testAFarChatsDeleteLeavesTheScreensChatUnderItsIdAlone() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        let screenChat = macSession("chat-1")
        appState.sessions = [screenChat]
        kept.runtime.sessions = [macSession("chat-1"), macSession("chat-2")]
        var archived = macSession("chat-2")
        archived.isArchived = true
        appState.archivedSessions = [archived]
        let profile = appState.activeProfile
        appState.sessionYoloStore.setOverride(true, for: profile, sessionID: "chat-1")
        appState.setSessionStarred(screenChat, starred: true, profile: profile)
        let callChat = VoiceThreadTarget(runtimeSessionID: "chat-1", storedSessionID: nil, title: "On the Mac")
        appState.voiceBackgroundJobSupervisor.attachLiveThread(callChat)
        // Its category (issue 3658): the screen's chat filed here, the far
        // one filed on the VPS, under the same id.
        appState.fileChat(screenChat, under: "Work")
        let vpsCategories = AppState.dashboardPreferenceBucket(vps.id)
        ChatCategories(chats: [profile: ["chat-1": "Far", "chat-3": "Far"]]).save(to: appState.defaults, scope: vpsCategories)

        for id in ["chat-1", "chat-2"] {
            var farRow = macSession(id)
            farRow.combinedDashboardID = vps.id
            let delete = Task { await appState.deleteSession(farRow) }
            try await farHeld.answer()      // the mutation snapshot read
            try await farHeld.answer()      // the VPS deleted it
            let deleted = await delete.value
            XCTAssertTrue(deleted, "\(id) is deleted on its own dashboard")
        }

        XCTAssertTrue(kept.runtime.sessions.isEmpty, "its rows leave its own dashboard's list")
        XCTAssertTrue(held.sent.isEmpty, "nothing went to the dashboard on screen")
        XCTAssertEqual(appState.sessions.map(\.id), ["chat-1"])
        XCTAssertEqual(appState.archivedSessions.map(\.id), ["chat-2"], "the Archived list is the dashboard on screen's")
        XCTAssertEqual(appState.sessionYoloStore.storedOverride(for: profile, sessionID: "chat-1"), true)
        XCTAssertTrue(appState.isSessionStarred(screenChat))
        XCTAssertEqual(appState.chatCategory(screenChat), "Work", "the screen's chat keeps its category")
        XCTAssertEqual(ChatCategories(defaults: appState.defaults, scope: AppState.dashboardPreferenceBucket(appState.dashboardIDOnScreen)).chats,
                       [profile: ["chat-1": "Work"]], "and so does the screen's saved copy")
        XCTAssertEqual(ChatCategories(defaults: appState.defaults, scope: vpsCategories).chats,
                       [profile: ["chat-3": "Far"]], "the deleted chat leaves the VPS's categories")
        XCTAssertEqual(appState.voiceBackgroundJobSupervisor.liveThread, callChat, "a call in the screen's chat stays in it")
        XCTAssertFalse(appState.voiceBackgroundJobSupervisor.isDeletedChat(callChat))
        // With no chat of that id here, what was kept under it was the far
        // chat's, and goes with it.
        appState.sessions = []
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.idsKeptOnlyForTheDeletedChat(["chat-1", "chat-9"]) },
                       ["chat-1", "chat-9"])
        appState.sessions = [screenChat]
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.idsKeptOnlyForTheDeletedChat(["chat-1", "chat-9"]) },
                       ["chat-9"])
        XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1"]), ["chat-1"], "deleted on screen, it is its own")
    }

    /// Issue 3252: a far chat Hermes deleted takes its star from its own
    /// dashboard's stars even when the delete's answer is no longer the
    /// screen's (its kept connection let go while the delete was out), and
    /// the screen's star under that id stays.
    func testAFarChatsStarGoesWithItsDeleteWhenTheAnswerIsFenced() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        let screenChat = macSession("chat-1")
        appState.sessions = [screenChat]
        kept.runtime.sessions = [macSession("chat-1")]
        appState.setSessionStarred(screenChat, starred: true, profile: appState.activeProfile)
        var farRow = macSession("chat-1")
        farRow.combinedDashboardID = vps.id
        appState.toggleFarSessionStarred(farRow, in: vps.id)
        XCTAssertTrue(appState.isFarSessionStarred(farRow, in: vps.id))

        let delete = Task { await appState.deleteSession(farRow) }
        try await farHeld.answer()      // the mutation snapshot read
        appState.keptDashboardRuntimes[vps.id] = nil   // let go while the delete is out
        try await farHeld.answer()      // the VPS deleted it
        _ = await delete.value

        XCTAssertFalse(appState.isFarSessionStarred(farRow, in: vps.id), "Starred doesn't list a chat that's gone")
        appState.farSessionStarsByDashboard = [:]
        XCTAssertFalse(appState.isFarSessionStarred(farRow, in: vps.id), "nor do its saved stars")
        XCTAssertTrue(appState.isSessionStarred(screenChat), "the screen's chat under that id keeps its star")
    }

    /// Issue 3252: a reachable far chat deleted end to end on the profile
    /// its dashboard uses: its own dashboard's stars lose it, and the
    /// screen's star, Archived list and pin under the same id stay.
    func testAReachableFarChatsDeleteTakesOnlyItsOwnDashboardsStar() async throws {
        try await deleteAReachableFarChat(id: "chat-1", profile: nil)
    }

    /// The same for a far chat of another profile there, on a fixture of
    /// its own.
    func testAReachableFarChatOfAnotherProfileDeletesTheSameWay() async throws {
        try await deleteAReachableFarChat(id: "chat-2", profile: "atlas")
    }

    private func deleteAReachableFarChat(id: String, profile: String?) async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        // Its dashboard lists both profiles, so a row of the other one is
        // deleted under it, not the one its client uses.
        kept.runtime.profiles = ["default", "atlas"]
        appState.keptDashboardRuntimes[vps.id] = kept
        let screenProfile = appState.activeProfile
        do {
            let screenChat = macSession(id)
            var archived = macSession(id)
            archived.isArchived = true
            appState.sessions = [screenChat]
            appState.archivedSessions = [archived]
            appState.setSessionStarred(screenChat, starred: true, profile: screenProfile)
            appState.setLocalPin(screenChat, pinned: true, profile: screenProfile)
            var farListed = macSession(id)
            farListed.profile = profile
            kept.runtime.sessions = [farListed]
            var farRow = farListed
            farRow.combinedDashboardID = vps.id
            appState.toggleFarSessionStarred(farRow, in: vps.id)
            XCTAssertTrue(appState.isFarSessionStarred(farRow, in: vps.id))

            let delete = Task { await appState.deleteSession(farRow) }
            try await farHeld.answer()      // the mutation snapshot read
            try await farHeld.answer()      // the VPS deleted it
            _ = await delete.value

            let on = profile ?? "the profile in use"
            XCTAssertFalse(appState.isFarSessionStarred(farRow, in: vps.id), "its dashboard's stars lose it (\(on))")
            appState.farSessionStarsByDashboard = [:]
            XCTAssertFalse(appState.isFarSessionStarred(farRow, in: vps.id), "and its saved stars (\(on))")
            XCTAssertTrue(appState.isSessionStarred(screenChat), "the screen's chat under that id keeps its star (\(on))")
            XCTAssertTrue(appState.isSessionPinned(screenChat), "and its pin (\(on))")
            XCTAssertEqual(appState.archivedSessions.map(\.id), [id], "and the screen's Archived list (\(on))")
        }
    }

    /// Issue 3147: what is kept by profile and chat id alone (the YOLO
    /// override, the cached presentation, where the list was left) and a
    /// dashboard's runtime-id mapping stay with another chat that answers
    /// to the same id: a chat of the deleted one's own dashboard sharing
    /// an alias, or another combined dashboard's chat open in place.
    func testADeleteLeavesWhatAnotherChatUnderOneOfItsIdsKeeps() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        let farProfile = appState.act(onRuntime: kept.runtime) { appState.activeProfile }

        // A far chat deleted next to a chat of its own dashboard that
        // shares one of its alternate ids.
        var deleted = macSession("chat-2")
        deleted.alternateIds = ["run-shared", "run-own"]
        var sibling = macSession("chat-3")
        sibling.alternateIds = ["run-shared"]
        kept.runtime.sessions = [deleted, sibling]
        XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.idsNoOtherChatHereLists(deleted) }, ["chat-2", "run-own"],
                       "checked against its own dashboard's rows")
        XCTAssertEqual(appState.idsNoOtherChatHereLists(deleted), ["chat-2", "run-shared", "run-own"],
                       "no row of the dashboard on screen lists them")
        // Another profile's row that lists one keeps its own state under
        // other keys; a row of the same profile shares it.
        appState.profiles = ["default", "work"]
        var otherProfiles = macSession("chat-8")
        otherProfiles.profile = "work"
        otherProfiles.alternateIds = ["run-own"]
        appState.sessions = [otherProfiles]
        XCTAssertEqual(appState.idsNoOtherChatHereLists(deleted), ["chat-2", "run-shared", "run-own"])
        var sameProfiles = macSession("chat-9")
        sameProfiles.alternateIds = ["run-own"]
        appState.sessions = [sameProfiles]
        XCTAssertEqual(appState.idsNoOtherChatHereLists(deleted), ["chat-2", "run-shared"])
        // The same chat listed a second time, under a new runtime id, is
        // no other chat.
        var listedAgain = macSession("chat-2-again")
        listedAgain.storedSessionId = deleted.durableKey
        listedAgain.alternateIds = ["run-own"]
        appState.sessions = [listedAgain]
        XCTAssertEqual(appState.idsNoOtherChatHereLists(deleted), ["chat-2", "run-shared", "run-own"])
        appState.sessions = []
        for id in ["chat-2", "run-shared", "run-own"] {
            appState.sessionYoloStore.setOverride(true, for: farProfile, sessionID: id)
        }
        let farIndex = kept.runtime.conversationIdentityIndex
        _ = farIndex.record(runtimeID: "run-shared", durableID: "chat-3", profile: farProfile, source: .catalog)
        _ = farIndex.record(runtimeID: "run-own", durableID: "chat-2", profile: farProfile, source: .catalog)

        var farRow = deleted
        farRow.combinedDashboardID = vps.id
        let delete = Task { await appState.deleteSession(farRow) }
        try await farHeld.answer()      // the mutation snapshot read
        try await farHeld.answer()      // the VPS deleted it
        let wasDeleted = await delete.value

        XCTAssertTrue(wasDeleted)
        XCTAssertTrue(held.sent.isEmpty, "nothing went to the dashboard on screen")
        XCTAssertNil(appState.sessionYoloStore.storedOverride(for: farProfile, sessionID: "chat-2"))
        XCTAssertNil(appState.sessionYoloStore.storedOverride(for: farProfile, sessionID: "run-own"))
        XCTAssertEqual(appState.sessionYoloStore.storedOverride(for: farProfile, sessionID: "run-shared"), true,
                       "the chat that shares the alias keeps what is under it")
        XCTAssertEqual(farIndex.durableID(forRuntime: "run-shared", profile: farProfile), "chat-3", "and its runtime id's mapping")
        XCTAssertNil(farIndex.durableID(forRuntime: "run-own", profile: farProfile))
        // Issue 3256: the row that only shares an alias stays listed until the next read too.
        XCTAssertEqual(kept.runtime.sessions.map(\.id), ["chat-3"], "the sibling row isn't taken off the list")
        // What a removal takes: the same chat under another runtime id goes,
        // another chat sharing only an alias stays, a row carrying the
        // removed chat's own id goes.
        var underAnotherID = macSession("run-new")
        underAnotherID.storedSessionId = deleted.durableKey
        underAnotherID.alternateIds = ["run-shared"]
        var ownedAlias = macSession("chat-4")
        ownedAlias.alternateIds = ["chat-2"]
        XCTAssertTrue(appState.isRemovedWith(underAnotherID, deleted))
        XCTAssertFalse(appState.isRemovedWith(sibling, deleted))
        XCTAssertTrue(appState.isRemovedWith(ownedAlias, deleted))
        XCTAssertFalse(appState.isRemovedWith(macSession("chat-5"), deleted))
        // The same chat under another runtime id goes even with no alias shared.
        var sameChatNoAlias = macSession("run-newer")
        sameChatNoAlias.storedSessionId = deleted.durableKey
        XCTAssertTrue(appState.isRemovedWith(sameChatNoAlias, deleted))
        // A removed row under a runtime id: a row carrying its stored id as
        // an alias carries its own id, so it goes.
        var underRuntime = macSession("run-old")
        underRuntime.storedSessionId = "chat-9"
        var carriesStored = macSession("run-other")
        carriesStored.alternateIds = ["chat-9"]
        XCTAssertTrue(appState.isRemovedWith(carriesStored, underRuntime))
        // The profile cache takes what the lists take: the alias-only
        // sibling stays cached, the same chat under another id goes.
        appState.sessionCatalogCache.removeSessions(where: { _ in true })
        _ = appState.sessionCatalogCache.commit(
            liveSessions: [sibling, sameChatNoAlias], liveKey: "cache-test:exclude",
            cronSessions: [], cronKey: "cache-test:cron", historyMarkers: [:],
            at: appState.sessionCatalogCache.mutationGeneration
        )
        appState.sessionCatalogCache.removeSessions { appState.isRemovedWith($0, deleted) }
        XCTAssertEqual(appState.sessionCatalogCache.sessions(forKey: "cache-test:exclude").map(\.id), ["chat-3"])

        // A chat deleted on the dashboard on screen while another combined
        // dashboard's chat under the same id is open in place: what is kept
        // under the ids that chat answers to is now its own.
        let profile = appState.activeProfile
        var farOpen = macSession("chat-1")
        farOpen.alternateIds = ["run-far"]
        kept.runtime.sessions = [farOpen]
        appState.activeSessionId = "chat-1"
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: profile)
        XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1", "run-far", "chat-7"], profile: profile), ["chat-7"])
        // Its dashboard lists it twice: both rows' ids are the open chat's.
        var farOpenAgain = macSession("chat-1-again")
        farOpenAgain.alternateIds = ["chat-1", "run-far-again"]
        kept.runtime.sessions = [farOpen, farOpenAgain]
        XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1", "run-far", "run-far-again", "chat-7"], profile: profile), ["chat-7"])
        kept.runtime.sessions = [farOpen]
        XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1", "chat-7"], profile: "another-profile"), ["chat-1", "chat-7"],
                       "another profile's chat is kept under other keys")
        // One Hermes saved twice lists the same chat on both: its ids all go,
        // from the screen with the far copy open and from the far scope.
        var twinRow = macSession("chat-1")
        twinRow.combinedDashboardID = vps.id
        var registry = appState.savedDashboardRegistry
        registry.dashboards = registry.dashboards.map { dashboard in
            var dashboard = dashboard
            dashboard.combined = true
            return dashboard
        }
        appState.savedDashboardRegistry = registry
        appState.sessions = [macSession("chat-1")]
        appState.combinedDashboardChats[vps.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(kept.bridge), profiles: [farProfile], sessions: [twinRow], at: Date()
        )
        if let onScreen = appState.dashboardIDOnScreen, appState.combinedHermesTwins(of: vps.id) == [onScreen] {
            XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1", "run-far"], profile: profile), ["chat-1", "run-far"],
                           "the far copy open in place is the same chat")
            XCTAssertEqual(appState.act(onRuntime: kept.runtime) { appState.idsKeptOnlyForTheDeletedChat(["chat-1"], profile: farProfile) },
                           ["chat-1"], "deleted on its other address, the screen's copy is the same chat")
            // Issue 3256: another chat of that Hermes deleted while this one is
            // open in place leaves what is kept under the open chat's ids.
            XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-5", "run-far"], profile: profile), ["chat-5"],
                           "only the far chat open in place being the one deleted lets every id go")
            // Open in place under a runtime id the deleted row doesn't list:
            // its stored id tells it is the same chat.
            var farUnderRuntime = macSession("run-open")
            farUnderRuntime.storedSessionId = "chat-1"
            kept.runtime.sessions = [farUnderRuntime]
            appState.activeSessionId = "run-open"
            XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1"], profile: profile), ["chat-1"])
            kept.runtime.sessions = [farOpen]
            appState.activeSessionId = "chat-1"
        } else {
            XCTFail("the two dashboards weren't found to be one Hermes")
        }
        appState.combinedDashboardChats[vps.id] = nil
        appState.sessions = []
        appState.farChat = nil
        XCTAssertEqual(appState.idsKeptOnlyForTheDeletedChat(["chat-1", "chat-7"], profile: profile), ["chat-1", "chat-7"],
                       "with no far chat open, it is all the deleted chat's")
    }

    /// Issue 3147: another combined dashboard's chat archived in place
    /// clears the YOLO override under its own stored id, and leaves the
    /// dashboard on screen's chat under the same id its override, its pin
    /// and its lists.
    func testAFarChatsArchiveClearsItsOwnOverrideAndLeavesTheScreensPins() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        let profile = appState.activeProfile
        let farProfile = appState.act(onRuntime: kept.runtime) { appState.activeProfile }
        let screenChat = macSession("chat-1")
        appState.sessions = [screenChat]
        appState.setLocalPin(screenChat, pinned: true, profile: profile)
        let pinsBefore = appState.pinnedSessionIDsByProfile[profile] ?? []
        XCTAssertFalse(pinsBefore.isEmpty)
        var farChat = macSession("chat-1")
        farChat.storedSessionId = "stored-far"
        kept.runtime.sessions = [farChat]
        appState.sessionYoloStore.setOverride(true, for: profile, sessionID: "chat-1")
        appState.sessionYoloStore.setOverride(true, for: farProfile, sessionID: "stored-far")

        var farRow = farChat
        farRow.combinedDashboardID = vps.id
        let archive = Task { await appState.archiveSession(farRow) }
        try await farHeld.answer()      // the mutation snapshot read
        try await farHeld.answer()      // the VPS archived it
        let archived = await archive.value

        XCTAssertTrue(archived, "archived on its own dashboard")
        XCTAssertTrue(kept.runtime.sessions.isEmpty, "its row leaves its own dashboard's list")
        XCTAssertTrue(held.sent.isEmpty, "nothing went to the dashboard on screen")
        XCTAssertNil(appState.sessionYoloStore.storedOverride(for: farProfile, sessionID: "stored-far"),
                     "the override under its stored id goes with it")
        XCTAssertEqual(appState.sessionYoloStore.storedOverride(for: profile, sessionID: "chat-1"), true,
                       "the screen's chat under the same id keeps its own")
        XCTAssertEqual(appState.pinnedSessionIDsByProfile[profile] ?? [], pinsBefore, "the pins are the dashboard on screen's")
        XCTAssertTrue(appState.archivedSessions.isEmpty, "and so is the Archived list")
        XCTAssertEqual(appState.sessions.map(\.id), ["chat-1"])
    }

    func testArchivedConversationsAnsweredAfterASwitchAreNotShownOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let load = Task { await appState.loadArchivedSessions() }
        try await held.waitForRequests(1)

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["sessions": [
            ["id": "mac-archived", "title": "On the Mac", "message_count": 3, "profile": "default"],
        ]])
        await load.value

        XCTAssertTrue(appState.archivedSessions.isEmpty)
        XCTAssertNil(appState.errorMessage)
    }

    /// Tool cards saved off is the kept choice at once, so the open chat and
    /// its offline copy draw without them before the config is read again.
    func testSavingToolCardsKeepsTheNewChoice() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let save = Task { await appState.setProfileSetting("display.tool_progress", value: .text("off")) }
        try await held.answer(["display": [String: Any]()])   // the config read
        try await held.answer()                                  // the write
        let saved = await save.value

        XCTAssertTrue(saved)
        XCTAssertFalse(appState.displayPreferences.showToolProgress)
    }

    /// Open tool cards saved is the kept choice at once, so runs in the
    /// open chat open or fold with it; Always leaves Conduit's own key as
    /// it is (desktop#1114).
    func testSavingOpenToolCardsKeepsTheNewChoice() async throws {
        let (appState, held, _) = heldSwitchFixture()
        for (raw, expand, openRunning) in [
            // Always keeps the other key as it was, from either side.
            ("running", false, true), ("always", true, true), ("never", false, false), ("always", true, false),
        ] {
            let save = Task { await appState.setProfileSetting(ToolCardsOpenMode.settingKey, value: .text(raw)) }
            try await held.answer(["display": [String: Any]()])   // the config read
            try await held.answer()                                  // the write
            let saved = await save.value

            XCTAssertTrue(saved, raw)
            XCTAssertEqual(appState.displayPreferences.expandToolsByDefault, expand, raw)
            XCTAssertEqual(appState.displayPreferences.openRunningSteps, openRunning, raw)
        }
        let refused = await appState.setProfileSetting(ToolCardsOpenMode.settingKey, value: .text("sometimes"))
        XCTAssertFalse(refused)
    }

    /// Saving Open thinking (issue 4257) moves the chat on screen at once,
    /// and a value it doesn't know is refused before anything is sent.
    func testSavingOpenThinkingKeepsTheNewChoice() async throws {
        let (appState, held, _) = heldSwitchFixture()
        for raw in ["always", "running", "never"] {
            let save = Task { await appState.setProfileSetting(ThinkingOpenMode.configKey, value: .text(raw)) }
            try await held.answer(["display": [String: Any]()])   // the config read
            try await held.answer()                                  // the write
            let saved = await save.value

            XCTAssertTrue(saved, raw)
            XCTAssertEqual(appState.displayPreferences.openThinking.rawValue, raw)
        }
        let refused = await appState.setProfileSetting(ThinkingOpenMode.configKey, value: .text("sometimes"))
        XCTAssertFalse(refused)
        XCTAssertEqual(appState.displayPreferences.openThinking, .never)
    }

    /// Saving While running moves the chat on screen at once, an unknown value is refused before
    /// anything is sent, and an unread config reads as the chats read it: unset or unknown is Whole
    /// turn.
    func testSavingWhileRunningKeepsTheNewChoice() async throws {
        let (appState, held, _) = heldSwitchFixture()
        for raw in ["step", "turn"] {
            let save = Task { await appState.setProfileSetting(RunningScope.configKey, value: .text(raw)) }
            try await held.answer(["display": [String: Any]()])   // the config read
            try await held.answer()                                  // the write
            let saved = await save.value

            XCTAssertTrue(saved, raw)
            XCTAssertEqual(appState.displayPreferences.runningScope.rawValue, raw)
        }
        let refused = await appState.setProfileSetting(RunningScope.configKey, value: .text("phase"))
        XCTAssertFalse(refused)
        XCTAssertEqual(appState.displayPreferences.runningScope, .turn)
        let load = Task { await appState.loadProfileSettings(keys: [RunningScope.configKey]) }
        try await held.answer(["display": ["conduit_running_scope": " Phase "]])
        let settings = await load.value
        XCTAssertEqual(settings[RunningScope.configKey], .text("turn"))
    }

    /// A display choice whose save lands after a switch away is kept for the
    /// profile it was saved on, so a return there whose config read fails
    /// still draws it; the dashboard switched to keeps its own.
    func testADisplaySaveLandingAfterASwitchIsKeptForItsOwnProfile() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = appState.activeDashboardID
        let profile = appState.activeProfile
        let save = Task { await appState.setProfileSetting(ThinkingOpenMode.configKey, value: .text("always")) }
        try await held.answer(["display": [String: Any]()])   // the config read
        try await held.waitForRequests(1, method: "PUT")        // the write, on its way

        await appState.switchDashboard(to: vps.id)
        try await held.answer()                                  // the write lands after the switch
        let saved = await save.value

        XCTAssertTrue(saved)
        XCTAssertEqual(appState.storedDisplayPreferences(dashboardID: mac, profile: profile)?.openThinking, .always)
        XCTAssertEqual(appState.displayPreferences.openThinking, .never, "the dashboard switched to keeps its own")
    }

    /// A save whose config read is answered after a switch writes nothing,
    /// so it keeps no choice for the profile left and isn't reported saved.
    func testADisplaySaveWhoseReadLandsAfterASwitchKeepsNothing() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = appState.activeDashboardID
        let profile = appState.activeProfile
        let save = Task { await appState.setProfileSetting(ThinkingOpenMode.configKey, value: .text("always")) }
        try await held.waitForRequests(1, method: "GET")         // the config read, on its way

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["display": [String: Any]()])   // the read lands after the switch
        let saved = await save.value

        XCTAssertFalse(saved)
        XCTAssertTrue(held.requests(method: "PUT").isEmpty, "nothing written")
        XCTAssertNotEqual(appState.storedDisplayPreferences(dashboardID: mac, profile: profile)?.openThinking, .always)
    }

    /// A settings save queued behind one that outlives a switch is never
    /// sent to the dashboard switched to, which has its own profile of the
    /// same name.
    func testAQueuedProfileSettingsSaveNeverReachesTheDashboardSwitchedTo() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let first = Task { await appState.setProfileSetting("display.skin", value: .text("ares")) }
        try await held.waitForRequests(1)   // the first save's config read
        let secondFinished = Finished()
        let second = Task {
            let saved = await appState.setProfileSetting("display.compact", value: .bool(true))
            secondFinished.value = true
            return saved
        }
        for _ in 0..<5 { await Task.yield() }

        await appState.switchDashboard(to: vps.id)
        let vpsRequests = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        appState.installDashboardTicketBridgeForTesting(vpsRequests.bridge)   // the VPS connects
        try await held.answer(["display": [String: Any]()])   // the Mac's read lands late
        _ = await first.value
        for _ in 0..<500 where !secondFinished.value && vpsRequests.sent.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(
            vpsRequests.sent.isEmpty,
            "the Mac's queued save was sent to the VPS: \(vpsRequests.sent.map(\.path))"
        )
        vpsRequests.releaseAll()
        let saved = await second.value
        XCTAssertFalse(saved)
    }

    /// A plugin change made on one dashboard is never sent once another
    /// opens: the Capabilities store's plugin actions go to the gateway of
    /// the dashboard they were made on, or nowhere.
    func testAPluginChangeMadeBeforeASwitchIsNeverSent() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let manage = appState.pluginManager()
        await appState.switchDashboard(to: vps.id)
        do {
            _ = try await manage("remove", "default", ["name": "weather"])
            XCTFail("the Mac's plugin change went to the VPS")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// The fallback saver is fenced like its sibling savers: a save that
    /// fails on the Mac after a switch says nothing over the VPS.
    func testAFallbackModelsSaveFailingAfterASwitchSaysNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let save = Task {
            await appState.setProfileFallbackModels([ProfileFallbackModel(provider: "openrouter", model: "m")])
        }
        try await held.waitForRequests(1)   // the save's config read

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["error": "boom"], status: 500)   // the Mac fails it, after the switch
        let saved = await save.value

        XCTAssertFalse(saved)
        XCTAssertNil(appState.errorMessage, "the Mac's failed save isn't reported over the VPS")
    }

    /// A Model page save whose write its dashboard answers after a switch
    /// away (issue 4335): kept for that dashboard, so its page opens on it,
    /// but reported not saved, with nothing said over the dashboard switched to.
    func testAModelPageSaveAnsweredAfterASwitchIsKeptButNotReportedSaved() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let save = Task {
            await appState.setProfileFallbackModels([ProfileFallbackModel(provider: "openrouter", model: "m")])
        }
        try await held.answer(["fallback_providers": [Any]()])   // the config read
        try await held.waitForRequests(1, method: "PUT")          // the write, on its way

        await appState.switchDashboard(to: vps.id)
        try await held.answer()                                    // the write lands after the switch
        let saved = await save.value

        XCTAssertFalse(saved, "its page is gone")
        XCTAssertNil(appState.errorMessage, "nothing said over the VPS")
        XCTAssertNil(appState.keptProfileFallbackModels(), "nothing of it on the VPS")
        appState.selectDashboardTarget(mac)
        XCTAssertEqual(appState.keptProfileFallbackModels()?.map(\.model), ["m"], "the Mac's page opens on its save")
    }

    func testProfileSettingsFailingToLoadAfterASwitchSayNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let load = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(1)

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["error": "boom"], status: 500)
        let settings = await load.value

        XCTAssertTrue(settings.isEmpty)
        XCTAssertNil(appState.errorMessage, "the Mac's failed read isn't reported over the VPS")
    }

    func testFallbackModelsFailingToLoadAfterASwitchSayNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let load = Task { await appState.loadProfileFallbackModels() }
        try await held.waitForRequests(1)

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["error": "boom"], status: 500)
        let models = await load.value

        XCTAssertNil(models)
        XCTAssertNil(appState.errorMessage, "the Mac's failed read isn't reported over the VPS")
    }

    func testModelDefaultsFailingToLoadAfterASwitchSayNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let load = Task { await appState.loadProfileModelDefaults() }
        try await held.waitForRequests(3)   // options, info and config, read together

        await appState.switchDashboard(to: vps.id)
        for _ in 0..<3 {
            try await held.answer(["error": "boom"], status: 500)
        }
        let modelDefaults = await load.value

        XCTAssertNil(modelDefaults)
        XCTAssertNil(appState.errorMessage, "the Mac's failed read isn't reported over the VPS")
    }

    /// The Model page's catalog says which reasoning levels each model
    /// takes, so the composer's menu follows it at once too.
    func testTheModelPagesReadNarrowsTheComposersReasoningMenu() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let load = Task { await appState.loadProfileModelDefaults() }
        try await held.waitForRequests(3)   // options, info and config, read together
        for _ in 0..<3 {
            try await held.answer(["providers": [[
                "slug": "gufo", "name": "Gufo", "models": ["qwen"],
                "capabilities": ["qwen": ["reasoning": true, "reasoning_efforts": ["none", "low"]] as [String: Any]],
            ] as [String: Any]]])
        }
        let modelDefaults = await load.value

        XCTAssertNotNil(modelDefaults)
        appState.updateChatRuntimeState {
            $0.provider = "gufo"
            $0.model = "qwen"
        }
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
    }

    /// The ring reads the profile in use's catalog, so a Bot Chat's own is
    /// read once beside it; a chat in the profile in use sends nothing.
    func testABotChatsLevelsAreReadOnceFromItsBotsProfile() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.isConnected = true
        appState.updateChatRuntimeState {
            $0.provider = "gufo"
            $0.model = "qwen"
        }
        func answer(_ efforts: [String]) -> [String: Any] {
            ["providers": [[
                "slug": "gufo", "name": "Gufo", "models": ["qwen"],
                "capabilities": ["qwen": ["reasoning": true, "reasoning_efforts": efforts] as [String: Any]],
            ] as [String: Any]]]
        }
        func keptLevels() -> [ReasoningEffortLevel]? { appState.keptChatModelProviders().first?.reasoningLevels(for: "qwen") }
        appState.offlineChatCacheForTesting.recordAnswer(
            answer(["none", "high"]), route: AppState.KeptRoute.providerQuotas,
            dashboardID: try XCTUnwrap(appState.activeDashboardID), profile: appState.activeProfile
        )
        XCTAssertEqual(keptLevels(), [.off, .high])
        func reads() -> [String?] { held.sent.filter { $0.path == "/api/model/options" }.map(\.query) }
        await appState.readReasoningLevelsWhereChatRuns()
        XCTAssertEqual(reads(), [])

        appState.activeSessionId = "bot-runtime"
        appState.noteBotChatSessionForTesting("bot-runtime", profile: "atlas")
        // Its sheet lists the profile in use's models meanwhile, never the
        // levels that profile declares for them.
        XCTAssertEqual(keptLevels(), ReasoningEffortLevel.allCases)
        let read = Task { await appState.readReasoningLevelsWhereChatRuns() }
        try await held.answer(answer(["none", "low"]), toPathEnding: "/api/model/options")
        await read.value
        XCTAssertEqual(reads(), ["explicit_only=true&profile=atlas"])
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
        XCTAssertEqual(keptLevels(), [.off, .low])

        await appState.readReasoningLevelsWhereChatRuns()
        XCTAssertEqual(reads().count, 1)
    }

    /// A dashboard can be started in another profile, where a read that
    /// names none answers for that one: default's own is asked by name.
    func testADefaultProfileChatsLevelsAreAskedByName() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setActiveProfileForTesting("work")
        appState.isConnected = true
        appState.updateChatRuntimeState {
            $0.provider = "gufo"
            $0.model = "qwen"
        }
        appState.activeSessionId = "bot-runtime"
        appState.noteBotChatSessionForTesting("bot-runtime", profile: "default")
        let read = Task { await appState.readReasoningLevelsWhereChatRuns() }
        // By path: the profile change can start reads of its own.
        try await held.answer(["providers": [[
            "slug": "gufo", "name": "Gufo", "models": ["qwen"],
            "capabilities": ["qwen": ["reasoning": true, "reasoning_efforts": ["none", "low"]] as [String: Any]],
        ] as [String: Any]]], toPathEnding: "/api/model/options")
        await read.value
        XCTAssertEqual(held.sent.filter { $0.path == "/api/model/options" }.map(\.query), ["explicit_only=true&profile=default"])
        XCTAssertEqual(appState.reasoningLevelsOnScreen, [.off, .low])
    }

    /// Issue 2713: leaving the Model page cancels its read, and the
    /// cancelled read put "Could not load model defaults: That was
    /// interrupted" on the chat's composer.
    func testModelDefaultsReadCancelledByLeavingThePageSaysNothing() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let load = Task { await appState.loadProfileModelDefaults() }
        try await held.waitForRequests(3)   // options, info and config, read together

        load.cancel()
        held.releaseAll()   // each request ends as URLSession's cancelled
        let modelDefaults = await load.value

        XCTAssertNil(modelDefaults)
        XCTAssertNil(appState.errorMessage, "a read nobody waits for any more didn't fail")
    }

    /// A switch invalidates the Mac's bridge, so its listing in flight
    /// fails; that failure isn't reported over the VPS's folder.
    func testAWorkspaceListingFailingAfterASwitchSaysNothingOnTheNewDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let open = Task { await explorer.open(root: "/w/mac", profile: appState.activeProfile) }
        try await held.waitForRequests(1)

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["error": "boom"], status: 500)
        await open.value

        XCTAssertNil(explorer.error, "the Mac's failed listing isn't reported over the VPS")
        XCTAssertTrue(explorer.entries.isEmpty, "nor its listing")
    }

    /// An open folder whose listing and recent files were answered, for
    /// the refresh tests below: every request after it is theirs. The app
    /// state comes back too: the explorer holds it weakly.
    private func openedFolder() async throws -> (WorkspaceExplorer, HeldDashboardRequests, AppState) {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.122.0", capabilities: [WorkspaceFilesClient.capability]))
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let open = Task { await explorer.open(root: "/w/app", profile: appState.activeProfile) }
        try await held.waitForRequests(2)
        try await held.answer(["ok": true, "entries": [["name": "src", "path": "/w/app/src", "isDirectory": true]]], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        await open.value
        return (explorer, held, appState)
    }

    /// Hermes' file tools landing back to back read the open folder once,
    /// half a second after the last (issue 2355, tests from issue 2604):
    /// each change cancels the wait before it, as the Folder tab's
    /// `.task(id: changes)` does, and only the last one's refresh goes out.
    func testFileChangesLandingBackToBackRefreshTheFolderOnce() async throws {
        let (explorer, held, appState) = try await openedFolder()
        defer { withExtendedLifetime(appState) {} }
        var waits: [Task<Bool, Never>] = []
        for _ in 0..<3 {
            waits.last?.cancel()
            waits.append(Task { await explorer.refreshOnceChangesSettle() })
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(held.sent.count, 2, "nothing is read while the changes are still landing")

        try await held.waitForRequests(3)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        var ran: [Bool] = []
        for wait in waits { ran.append(await wait.value) }

        XCTAssertEqual(ran, [false, false, true], "only the last change's refresh ran")
        XCTAssertEqual(held.sent.map(\.path).suffix(2), [
            "/api/plugins/conduit_push/workspace/list", "/api/plugins/conduit_push/workspace/recent",
        ])
        XCTAssertEqual(held.sent.count, 4, "one refresh: the folder and its recent files, once")
        XCTAssertTrue(explorer.rows().isEmpty, "the refresh's listing shows")
    }

    /// Several files picked at once go up one after another, and the
    /// folder is read once after the last, not once each (issue 2355,
    /// tests from issue 2604); a file that can't be opened is skipped and
    /// said, and the others still go.
    func testAnUploadOfSeveralFilesRefreshesTheFolderOnceAfterTheLast() async throws {
        let (explorer, held, appState) = try await openedFolder()
        defer { withExtendedLifetime(appState) {} }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("one.txt")
        let second = folder.appendingPathComponent("two.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        let missing = folder.appendingPathComponent("gone.txt")

        let upload = Task { await explorer.upload([first, missing, second], into: "/w/app") }
        try await held.waitForRequests(3)
        XCTAssertEqual(held.sent.count, 3, "one file at a time")
        try await held.answer(["ok": true], toPathEnding: "/workspace/upload")
        try await held.waitForRequests(4)
        XCTAssertEqual(held.sent.last?.path, "/api/plugins/conduit_push/workspace/upload", "the next file, not a refresh")
        try await held.answer(["ok": true], toPathEnding: "/workspace/upload")
        try await held.waitForRequests(5)
        try await held.answer(["ok": true, "entries": [["name": "one.txt", "path": "/w/app/one.txt"]]], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        let failure = await upload.value

        XCTAssertEqual(held.sent.dropFirst(2).map(\.path), [
            "/api/plugins/conduit_push/workspace/upload",
            "/api/plugins/conduit_push/workspace/upload",
            "/api/plugins/conduit_push/workspace/list",
            "/api/plugins/conduit_push/workspace/recent",
        ], "two uploads, then one refresh")
        XCTAssertEqual(failure, AppLocalization.string("This file couldn't be opened.", table: .chat))
        XCTAssertEqual(explorer.rows().map { $0.entry.name }, ["one.txt"])
    }

    /// An upload whose tab moved on mid-batch sends no more files and says
    /// so after an earlier file's own failure, rather than passing the rest
    /// off as uploaded; a folder left and opened again counts, though its
    /// folder and host are the same again (#3170, #3174).
    func testAnUploadStoppedByAFolderChangeSaysTheRestWerentSent() async throws {
        let (explorer, held, appState) = try await openedFolder()
        defer { withExtendedLifetime(appState) {} }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appendingPathComponent("gone.txt")
        let first = folder.appendingPathComponent("one.txt")
        let second = folder.appendingPathComponent("two.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)

        let upload = Task { await explorer.upload([missing, first, second], into: "/w/app") }
        try await held.waitForRequests(3)
        // The same folder left and opened again while the first file sends.
        explorer.close()
        let reopen = Task { await explorer.open(root: "/w/app", profile: appState.activeProfile) }
        try await held.waitForRequests(5)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        await reopen.value
        try await held.answer(["ok": true], toPathEnding: "/workspace/upload")
        // The files sent are read once: the reopened folder is the same one.
        try await held.waitForRequests(6)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/list")
        try await held.waitForRequests(7)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        let failure = await upload.value

        let paths = held.sent.dropFirst(2).map(\.path)
        XCTAssertEqual(paths.count, 5)
        XCTAssertEqual(paths.first, "/api/plugins/conduit_push/workspace/upload")
        // The reopened folder's two reads go out together, in either order.
        XCTAssertEqual(paths.dropFirst().prefix(2).sorted(), [
            "/api/plugins/conduit_push/workspace/list",
            "/api/plugins/conduit_push/workspace/recent",
        ])
        XCTAssertEqual(Array(paths.suffix(2)), [
            "/api/plugins/conduit_push/workspace/list",
            "/api/plugins/conduit_push/workspace/recent",
        ], "the folder read once after the sent file")
        XCTAssertEqual(paths.filter { $0.hasSuffix("/workspace/upload") }.count, 1, "the second file isn't sent")
        XCTAssertEqual(failure, [
            AppLocalization.string("This file couldn't be opened.", table: .chat),
            AppLocalization.string("The remaining files weren't uploaded, since the folder or connection changed.", table: .chat),
        ].joined(separator: "\n"), "the earlier file's failure, then the stop")
    }

    /// An upload whose tab moved to another folder while the first file
    /// went sends nothing after it, and the stop is said before the next
    /// file is read at all: a file past the move that can't be opened
    /// doesn't put its own message in the stop's place (issue 3178).
    func testAnUploadStoppedByAnotherFolderStopsBeforeReadingTheNextFile() async throws {
        let (explorer, held, appState) = try await openedFolder()
        defer { withExtendedLifetime(appState) {} }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("one.txt")
        let missing = folder.appendingPathComponent("gone.txt")
        let second = folder.appendingPathComponent("two.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)

        let upload = Task { await explorer.upload([first, missing, second], into: "/w/app") }
        try await held.waitForRequests(3)
        // The tab moves to another folder while the first file sends.
        explorer.close()
        let other = Task { await explorer.open(root: "/w/other", profile: appState.activeProfile) }
        try await held.waitForRequests(5)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        await other.value
        try await held.answer(["ok": true], toPathEnding: "/workspace/upload")
        // The refresh after the sent file reads the folder now open.
        try await held.waitForRequests(6)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/list")
        try await held.waitForRequests(7)
        try await held.answer(["ok": true, "entries": [Any]()], toPathEnding: "/workspace/recent")
        let failure = await upload.value

        let paths = held.sent.dropFirst(2).map(\.path)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/workspace/upload") }.count, 1, "nothing goes to the other folder")
        XCTAssertEqual(
            failure,
            AppLocalization.string("The remaining files weren't uploaded, since the folder or connection changed.", table: .chat),
            "only the stop: the file after the move was never read, so it has no failure of its own"
        )
    }

    /// A picture sent into a room is read back through the plugin's room
    /// files (issue 2035), only from a plugin that serves it, and a refusal
    /// says the file is gone rather than that the host was out of reach.
    func testRoomPicturesReadThroughThePluginsRoomFiles() async throws {
        let (appState, held, _) = heldSwitchFixture()
        XCTAssertNil(appState.roomFilePicturesResolver, "an older plugin's pictures stay by name")
        appState.setNotifierPluginStateForTesting(.reported(version: "0.142.0", capabilities: [GroupRoomFilesClient.pictureCapability]))
        let resolver = try XCTUnwrap(appState.roomFilePicturesResolver)
        XCTAssertTrue(appState.roomFilePicturesResolver === resolver, "one resolver, so the rows holding it compare equal")
        XCTAssertNil(appState.roomFileReadsResolver, "a 0.142 plugin reads pictures only; other files stay names")
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.143.0", capabilities: [GroupRoomFilesClient.pictureCapability, GroupRoomFilesClient.readCapability]
        ))
        let reads = try XCTUnwrap(appState.roomFileReadsResolver)
        XCTAssertFalse(reads === resolver, "what the room reads changed, so its rows draw again")
        XCTAssertTrue(appState.roomFilePicturesResolver === reads, "pictures and other files read through one room reader")
        XCTAssertTrue(reads.roomFileReads.pluginPictures && reads.roomFileReads.pluginFiles)
        XCTAssertTrue(GroupRoomFilesClient.isStoredFile(Attachment(
            id: "d", name: "report.pdf", uri: "/h/conduit/room-files/20261108-c/report.pdf", mimeType: "application/pdf", kind: .document
        )))
        XCTAssertFalse(GroupRoomFilesClient.isStoredFile(Attachment(
            id: "e", name: "report.pdf", uri: "/h/projects/report.pdf", mimeType: "application/pdf", kind: .document
        )), "a file the room didn't store keeps its name")
        XCTAssertFalse(GroupRoomFilesClient.isStoredFile(Attachment(
            id: "f", name: "photo.jpg", uri: "/w/conduit/room-files/photo.jpg", mimeType: "image/jpeg", kind: .image
        )), "a path outside an upload's folder keeps its name")
        let inline = await resolver.inlineImageDataURL(InlineImageRef(sessionId: "s", profile: "default", rowId: 1, index: 0))
        XCTAssertNil(inline, "room files hold no pictures inside messages")

        let path = "/h/conduit/room-files/20261108-a/my photo.jpg"
        let read = Task { await resolver.read(for: path) }
        try await held.waitForRequests(1)
        try await held.answer(["dataUrl": "data:image/jpeg;base64,/9j/"], toPathEnding: "/room-files/data-url")
        let answered = await read.value
        XCTAssertEqual(answered, .dataURL("data:image/jpeg;base64,/9j/"))
        XCTAssertEqual(held.sent.last?.path, GroupRoomFilesClient.readPath)
        XCTAssertEqual(held.sent.last?.query?.removingPercentEncoding, "path=\(path)")

        let refused = Task { await resolver.read(for: "/elsewhere/x.jpg") }
        try await held.waitForRequests(2)
        try await held.answer(["detail": "Not a room file"], status: 404)
        let gone = await refused.value
        XCTAssertEqual(gone, .gone)

        // The sender's own picture is kept under the key its message's
        // preview and the viewer look it up by, so it shows without a read.
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-photo.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]).write(to: staged)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cache)
            try? FileManager.default.removeItem(at: staged)
        }
        let photo = Attachment(id: "p", name: "my photo.jpg", uri: staged.absoluteString, mimeType: "image/jpeg", kind: .image)
        let notes = Attachment(id: "n", name: "notes.txt", uri: staged.absoluteString, mimeType: "text/plain", kind: .document)
        await appState.keepSentRoomPictures(
            [photo, notes],
            references: ["@file:`\(path)`", "@file:/h/conduit/room-files/20261108-b/notes.txt"],
            resolver: resolver,
            in: cache
        )
        let shown = MessageNormalizer.splitLeadingFileReferences("@file:`\(path)`", messageId: "room").attachments
        let key = try XCTUnwrap(resolver.imageCacheKey(for: try XCTUnwrap(shown.first)))
        let kept = try XCTUnwrap(TranscriptImageCache.cachedFile(for: key, in: cache))
        XCTAssertEqual(kept.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: kept), Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path).count, 1, "only the picture is kept")
    }

    /// A folder opens on its listing and recent files as the plugin gave
    /// them last time, before Hermes answers, and a read that fails keeps
    /// them up (#1533).
    func testAFolderOpensOnItsListingKeptLastTime() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.122.0", capabilities: [WorkspaceFilesClient.capability]))
        let first = WorkspaceExplorer()
        first.attach(appState)
        let open = Task { await first.open(root: "/w/app", profile: appState.activeProfile) }
        // The listing and the recent files are read together (issue 1964),
        // so either can go first: each is answered by its path.
        try await held.waitForRequests(2)
        try await held.answer(["ok": true, "entries": [["name": "src", "path": "/w/app/src", "isDirectory": true]]], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [["name": "notes.md", "path": "/w/app/notes.md"]]], toPathEnding: "/workspace/recent")
        await open.value
        XCTAssertEqual(Set(held.sent.map(\.path)), [
            "/api/plugins/conduit_push/workspace/list", "/api/plugins/conduit_push/workspace/recent",
        ])

        let next = WorkspaceExplorer()
        next.attach(appState)
        let reopen = Task { await next.open(root: "/w/app", profile: appState.activeProfile) }
        try await held.waitForRequests(3)
        XCTAssertEqual(next.rows().map { $0.entry.name }, ["src"], "Shown before Hermes answers")
        XCTAssertEqual(next.recent.map(\.name), ["notes.md"])
        try await held.waitForRequests(4)
        try await held.answer(["error": "boom"], status: 500)
        try await held.answer(["error": "boom"], status: 500)
        await reopen.value

        XCTAssertEqual(next.rows().map { $0.entry.name }, ["src"], "A read that fails keeps them")
        XCTAssertEqual(next.recent.map(\.name), ["notes.md"])

        // Until the plugin says what it serves, the kept listing waits for
        // it, rather than Hermes' own listing, without sizes or dates,
        // taking its place.
        appState.setNotifierPluginStateForTesting(.unknown)
        let waiting = WorkspaceExplorer()
        waiting.attach(appState)
        let opening = Task { await waiting.open(root: "/w/app", profile: appState.activeProfile) }
        for _ in 0..<500 where held.sent.count == 4 { await Task.yield() }
        held.releaseAll()
        await opening.value
        XCTAssertEqual(held.sent.count, 4, "Nothing is asked until the plugin answers")
        XCTAssertEqual(waiting.rows().map { $0.entry.name }, ["src"])

        // Connected with no word from the plugin (its read failed as Conduit
        // connected), the folder asks it again as it opens.
        appState.isConnected = true
        let asking = WorkspaceExplorer()
        asking.attach(appState)
        await asking.open(root: "/w/app", profile: appState.activeProfile)
        for _ in 0..<1_000 where !held.sent.contains(where: { $0.path == NotifierPluginStatus.path }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(held.sent.contains { $0.path == NotifierPluginStatus.path })
        XCTAssertEqual(asking.rows().map { $0.entry.name }, ["src"], "The kept listing stays while it asks")
    }

    /// A profile with the plugin turned off (issue 1438): Hermes answers
    /// the workspace routes "Plugin not found" though the dashboard's own
    /// profile reports them. The folder browses through Hermes' own listing,
    /// offers no changes, says how to turn the plugin on, and asks again on
    /// a refresh.
    func testAFolderOnAProfileWithThePluginOffBrowsesThroughHermes() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.164.0", capabilities: [WorkspaceFilesClient.capability]))
        let refused: [String: Any] = ["detail": "Plugin not found"]
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let open = Task { await explorer.open(root: "/w/atlas", profile: "atlas") }
        try await held.waitForRequests(2)
        try await held.answer(refused, toPathEnding: "/workspace/list", status: 404)
        try await held.answer(refused, toPathEnding: "/workspace/recent", status: 404)
        try await held.answer(["entries": [["name": "src", "path": "/w/atlas/src", "isDirectory": true]]], toPathEnding: "/api/fs/list")
        await open.value

        XCTAssertNil(explorer.error, "the folder still opens")
        XCTAssertEqual(explorer.rows().map { $0.entry.name }, ["src"])
        XCTAssertFalse(explorer.canChange, "no search, Add menu or changes")
        let remedy = try XCTUnwrap(explorer.pluginOff)
        XCTAssertTrue(remedy.contains("atlas") && remedy.contains("plugins.enabled"), remedy)
        XCTAssertEqual(held.sent.last(where: { $0.path == "/api/fs/list" })?.query?.contains("profile=atlas"), true)

        // A folder in the tree reads Hermes' listing straight away.
        let opened = Task { await explorer.toggle(WorkspaceEntry(name: "src", path: "/w/atlas/src", isDirectory: true)) }
        try await held.answer(["entries": [["name": "main.py", "path": "/w/atlas/src/main.py"]]], toPathEnding: "/api/fs/list")
        _ = await opened.value
        XCTAssertEqual(explorer.rows().map { $0.entry.name }, ["src", "main.py"])
        XCTAssertEqual(held.sent.filter { $0.path.hasSuffix("/workspace/list") }.count, 1)

        // Turned on, a refresh finds the plugin answering again.
        let refresh = Task { await explorer.refresh() }
        try await held.answer(["ok": true, "entries": [["name": "src", "path": "/w/atlas/src", "isDirectory": true]]], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [["name": "main.py", "path": "/w/atlas/src/main.py"]]], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [["name": "notes.md", "path": "/w/atlas/notes.md"]]], toPathEnding: "/workspace/recent")
        await refresh.value
        XCTAssertNil(explorer.pluginOff)
        XCTAssertTrue(explorer.canChange)
        XCTAssertEqual(explorer.recent.map(\.name), ["notes.md"])
    }

    /// Hermes' own listing failing too still leaves the folder browse-only
    /// with the remedy shown: the refusal is what says the plugin is off
    /// (issue 2280).
    func testAFolderOnAProfileWithThePluginOffSaysSoWhenHermesListingFailsToo() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.164.0", capabilities: [WorkspaceFilesClient.capability]))
        let refused: [String: Any] = ["detail": "Plugin not found"]
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let open = Task { await explorer.open(root: "/w/atlas", profile: "atlas") }
        try await held.waitForRequests(2)
        try await held.answer(refused, toPathEnding: "/workspace/list", status: 404)
        try await held.answer(refused, toPathEnding: "/workspace/recent", status: 404)
        try await held.answer(["error": "No such directory"], toPathEnding: "/api/fs/list")
        await open.value

        XCTAssertNotNil(explorer.error, "the failure shows")
        XCTAssertFalse(explorer.canChange, "no search, Add menu or changes")
        XCTAssertNotNil(explorer.pluginOff, "the remedy shows")
    }

    /// A path a reply named splits as the rest of the Folder splits: a
    /// POSIX name may hold a backslash, so the file's real folder opens and
    /// the file keeps its listed date for Edit's save check (issue 2303).
    func testRevealingAPOSIXNameWithABackslashOpensItsRealFolder() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.164.0", capabilities: [WorkspaceFilesClient.capability]))
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let profile = appState.workspaceProfile
        let open = Task { await explorer.open(root: "/w", profile: profile) }
        try await held.waitForRequests(2)
        try await held.answer(["ok": true, "entries": [["name": "sub", "path": "/w/sub", "isDirectory": true]]], toPathEnding: "/workspace/list")
        try await held.answer(["ok": true, "entries": [[String: Any]]()], toPathEnding: "/workspace/recent")
        await open.value

        let path = #"/w/sub/odd\name"#
        let reveal = Task { await explorer.reveal(path) }
        try await held.answer(["ok": true, "entries": [["name": #"odd\name"#, "path": path, "mtime": 1_700_000_000]]], toPathEnding: "/workspace/list")
        let entry = await reveal.value

        XCTAssertEqual(entry.name, #"odd\name"#)
        XCTAssertEqual(entry.modified, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(explorer.listed(path)?.modified, entry.modified)
        XCTAssertEqual(explorer.rows().map { $0.entry.path }, ["/w/sub", path])
        XCTAssertEqual(held.sent.filter { $0.path.hasSuffix("/workspace/list") }.count, 2, "no read of a folder cut at the backslash")
    }

    /// Open Folder… (issue 1438): a folder opened is listed after the
    /// chat's and the projects' folders, latest first, for its dashboard
    /// and profile only, named by its last part (a Windows path's too),
    /// and Remove from List takes it out.
    func testAnOpenedFolderIsListedForItsDashboardAndProfile() async {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = appState.activeDashboardID
        let profile = appState.workspaceProfile
        appState.rememberOpenedWorkspaceFolder("/srv/old", profile: profile)
        appState.rememberOpenedWorkspaceFolder(#"C:\dev\Site"#, profile: profile)
        appState.rememberOpenedWorkspaceFolder("/srv/old", profile: profile)
        let opened = appState.workspaceRoots(includingChat: false).filter { $0.kind == .opened }
        XCTAssertEqual(opened.map(\.path), ["/srv/old", #"C:\dev\Site"#], "latest first, once each")
        XCTAssertEqual(opened.map(\.title), ["old", "Site"])
        XCTAssertTrue(appState.openedWorkspaceFolders(profile: "someone-else").isEmpty)

        appState.forgetOpenedWorkspaceFolder("/srv/old", profile: profile)
        XCTAssertEqual(appState.openedWorkspaceFolders(profile: profile), [#"C:\dev\Site"#])

        await appState.switchDashboard(to: vps.id)
        XCTAssertTrue(appState.openedWorkspaceFolders(profile: profile).isEmpty, "another server lists its own")
        appState.rememberOpenedWorkspaceFolder("/home/vps", profile: profile)
        if let mac { await appState.switchDashboard(to: mac) }
        XCTAssertEqual(appState.openedWorkspaceFolders(profile: profile), [#"C:\dev\Site"#])
    }

    func testWorkspaceFileResolutionFallsBackOnlyForMissingStatRoute() async throws {
        let held = HeldDashboardRequests(baseURL: "https://workspace-\(UUID().uuidString.lowercased()).invalid")
        addTeardownBlock { @MainActor in held.releaseAll() }
        let stat = "/api/fs/stat"
        let read = "/api/fs/read-text"
        let path = "/project/notes.txt"

        let fallback = Task {
            try await AppState.resolvedWorkspaceFilePath(path, profile: "default", bridge: held.bridge, explicitProfile: true)
        }
        try await held.answer(["detail": "Not found"], toPathEnding: stat, status: 404)
        try await held.answer(["path": "/project/config.toml"], toPathEnding: read)
        let resolved = try await fallback.value
        XCTAssertEqual(resolved, "/project/config.toml")
        XCTAssertEqual(held.sent.map(\.path), [stat, read])
        XCTAssertTrue(held.sent.allSatisfy { $0.query?.contains("profile=default") == true })

        let rejected = Task {
            try await AppState.resolvedWorkspaceFilePath(path, profile: "default", bridge: held.bridge)
        }
        try await held.answer(["detail": "Forbidden"], toPathEnding: stat, status: 403)
        do {
            _ = try await rejected.value
            XCTFail("An access refusal must not fall back to a text read")
        } catch DashboardTicketBridgeError.http(status: 403, _) {}
        XCTAssertEqual(held.sent.map(\.path), [stat, read, stat])

        let malformed = Task {
            try await AppState.resolvedWorkspaceFilePath(path, profile: "default", bridge: held.bridge)
        }
        try await held.answer(["path": "config.toml"], toPathEnding: stat)
        let relative = try await malformed.value
        XCTAssertNil(relative)
        XCTAssertEqual(held.sent.map(\.path), [stat, read, stat, stat])
    }

    /// Each file opened gets a tab (issue 1438), kept while the sheet
    /// closes and opens again, the same file once; a closed tab goes, and
    /// another folder starts with none.
    func testOpenedFilesKeepTheirTabsUntilAnotherFolderOpens() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let a = WorkspaceEntry(name: "a.swift", path: "/w/a.swift", isDirectory: false)
        let b = WorkspaceEntry(name: "b.md", path: "/w/b.md", isDirectory: false)
        let text: [String: Any] = ["text": "let x = 1", "language": "swift"]
        for file in [a, b, a] {
            let viewing = Task { await explorer.view(file) }
            try await held.answer(text, toPathEnding: "/api/fs/read-text")
            await viewing.value
        }
        XCTAssertEqual(explorer.openFiles.map(\.name), ["a.swift", "b.md"])
        explorer.closeFile()
        XCTAssertEqual(explorer.openFiles.count, 2, "closing the sheet keeps the tabs")
        explorer.closeTab(a.path)
        XCTAssertEqual(explorer.openFiles.map(\.name), ["b.md"])

        // Past the limit the oldest tab goes, never one with unsaved changes.
        explorer.keepsOpen = [b.path]
        for index in 1...WorkspaceExplorer.openFilesLimit {
            let file = WorkspaceEntry(name: "f\(index).txt", path: "/w/f\(index).txt", isDirectory: false)
            let viewing = Task { await explorer.view(file) }
            try await held.answer(text, toPathEnding: "/api/fs/read-text")
            await viewing.value
        }
        XCTAssertEqual(explorer.openFiles.count, WorkspaceExplorer.openFilesLimit)
        XCTAssertEqual(explorer.openFiles.first?.path, b.path, "a tab with changes stays")
        XCTAssertFalse(explorer.openFiles.contains { $0.path == "/w/f1.txt" }, "the oldest unchanged tab went")

        // Another folder starts with none.
        let opening = Task { await explorer.open(root: "/w/other", profile: "default") }
        for _ in 0..<100 where !explorer.openFiles.isEmpty { await Task.yield() }
        XCTAssertTrue(explorer.openFiles.isEmpty)
        XCTAssertTrue(explorer.keepsOpen.isEmpty)
        opening.cancel()
        explorer.close()
        XCTAssertTrue(explorer.openFiles.isEmpty)
    }

    /// After a refresh (issue 1438): a tab whose file the folder's fresh
    /// full listing no longer shows goes, and so does the copied entry; a
    /// tab with changes stays, and the reader moves to another tab, or
    /// closes when none is left.
    func testATabWhoseFileIsGoneGoesOnTheNextRefresh() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.164.0", capabilities: []))
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        func listing(_ names: [String]) -> [String: Any] {
            ["entries": names.map { ["name": $0, "path": "/w/\($0)", "isDirectory": false] }]
        }
        let open = Task { await explorer.open(root: "/w", profile: appState.workspaceProfile) }
        try await held.answer(listing(["a.md", "b.md", "c.md"]), toPathEnding: "/api/fs/list")
        await open.value
        let files = explorer.rows().map(\.entry)
        XCTAssertEqual(files.map(\.name), ["a.md", "b.md", "c.md"])
        let text: [String: Any] = ["text": "notes", "language": "markdown"]
        for file in files {
            let viewing = Task { await explorer.view(file) }
            try await held.answer(text, toPathEnding: "/api/fs/read-text")
            await viewing.value
        }
        explorer.copied = files[0]
        explorer.keepsOpen = [files[1].path]

        // All three gone: b.md has changes and stays, the reader moves to it.
        let refresh = Task { await explorer.refresh() }
        try await held.answer(listing([]), toPathEnding: "/api/fs/list")
        await refresh.value
        XCTAssertEqual(explorer.openFiles.map(\.name), ["b.md"])
        XCTAssertNil(explorer.copied, "the copied entry is gone too")
        for _ in 0..<100 where explorer.viewed?.path != files[1].path { await Task.yield() }
        XCTAssertEqual(explorer.viewed?.path, files[1].path)
        try await held.answer(text, toPathEnding: "/api/fs/read-text")
        XCTAssertEqual(explorer.viewedGone, 0)

        // Its changes discarded, the next refresh takes it and the reader closes.
        explorer.keepsOpen = []
        let again = Task { await explorer.refresh() }
        try await held.answer(listing([]), toPathEnding: "/api/fs/list")
        await again.value
        XCTAssertTrue(explorer.openFiles.isEmpty)
        XCTAssertEqual(explorer.viewedGone, 1)
        explorer.close()
    }

    /// Going back to an open tab shows the text read for it (issue 2355),
    /// without reading the file again; a refresh that can't vouch for the
    /// file's date, or the tab closing, has it read again.
    func testGoingBackToATabShowsItsTextWithoutReadingItAgain() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        let open = Task { await explorer.open(root: "/w", profile: appState.workspaceProfile) }
        try await held.answer(["entries": [
            ["name": "a.swift", "path": "/w/a.swift", "isDirectory": false],
            ["name": "b.md", "path": "/w/b.md", "isDirectory": false],
        ]], toPathEnding: "/api/fs/list")
        await open.value
        let files = explorer.rows().map(\.entry)
        XCTAssertEqual(files.map(\.name), ["a.swift", "b.md"])
        func reads() -> Int { held.sent.filter { $0.path.hasSuffix("/api/fs/read-text") }.count }
        for (file, words) in zip(files, ["let a = 1", "notes"]) {
            let viewing = Task { await explorer.view(file) }
            try await held.answer(["text": words, "language": "swift"], toPathEnding: "/api/fs/read-text")
            await viewing.value
        }
        XCTAssertEqual(reads(), 2)

        // A reply link's read of an open tab is dropped when the kept text
        // shows instead, so no later open takes it under a newer date.
        explorer.prefetchText(files[0].path, profile: appState.workspaceProfile)
        try await held.answer(["text": "let a = 1", "language": "swift"], toPathEnding: "/api/fs/read-text")
        XCTAssertTrue(explorer.keepsPrefetchedText)
        await explorer.view(files[0])
        XCTAssertFalse(explorer.keepsPrefetchedText, "the link's read goes with the kept text shown")
        XCTAssertEqual(reads(), 3, "an open tab's text isn't read again")
        XCTAssertEqual(explorer.preview?.text, "let a = 1")
        XCTAssertFalse(explorer.previewLoading)

        // Hermes' own listing has no dates: a refresh can't say the file is
        // unchanged, so it's read again.
        // A link's read from before the refresh goes with it: it may hold
        // text from before the change the refresh follows.
        explorer.prefetchText(files[1].path, profile: appState.workspaceProfile)
        try await held.answer(["text": "notes", "language": "markdown"], toPathEnding: "/api/fs/read-text")
        let refresh = Task { await explorer.refresh() }
        try await held.answer(["entries": files.map { ["name": $0.name, "path": $0.path, "isDirectory": false] }],
                              toPathEnding: "/api/fs/list")
        // The file on screen is read again in place (PocketManey, Reddit).
        try await held.answer(["text": "let a = 2", "language": "swift"], toPathEnding: "/api/fs/read-text")
        await refresh.value
        XCTAssertEqual(explorer.preview?.text, "let a = 2", "the file on screen shows its new text")
        XCTAssertFalse(explorer.keepsPrefetchedText, "a link's read from before a refresh isn't taken up")
        XCTAssertFalse(explorer.keepsPreview(of: files[1].path))
        let viewing = Task { await explorer.view(files[1]) }
        try await held.answer(["text": "notes again", "language": "markdown"], toPathEnding: "/api/fs/read-text")
        await viewing.value
        XCTAssertEqual(reads(), 6)
        XCTAssertEqual(explorer.preview?.text, "notes again")

        // An upload of several files changes with no refresh each, then
        // refreshes once (issue 2355).
        func listings() -> Int { held.sent.filter { $0.path.hasSuffix("/api/fs/list") }.count }
        let listedBefore = listings()
        for _ in 0..<3 { _ = await explorer.change(refreshing: false) { _, _ in } }
        XCTAssertEqual(listings(), listedBefore, "no refresh per file")

        // A change the host stopped waiting on (504) may still land there,
        // so the folder is read again; a refusal changed nothing
        // (notifier issue 834).
        let givenUp = Task {
            await explorer.change { _, _ in throw DashboardTicketBridgeError.http(status: 504, detail: "") }
        }
        try await held.answer(["entries": files.map { ["name": $0.name, "path": $0.path, "isDirectory": false] }],
                              toPathEnding: "/api/fs/list")
        let unknown = await givenUp.value
        XCTAssertNotNil(unknown, "the failure is still shown")
        XCTAssertEqual(listings(), listedBefore + 1, "the folder is read again after a change nobody saw end")
        XCTAssertEqual(reads(), 6, "a change made here doesn't read the file on screen again")
        _ = await explorer.change { _, _ in throw DashboardTicketBridgeError.http(status: 409, detail: "") }
        XCTAssertEqual(listings(), listedBefore + 1, "a refusal reads nothing again")

        explorer.closeTab(files[1].path)
        XCTAssertFalse(explorer.keepsPreview(of: files[1].path), "a closed tab's text goes")
        explorer.close()
    }

    /// A file open in the reader shows what the host has now (PocketManey,
    /// Reddit 2026-11-30: a research file a scheduled job rewrote kept its
    /// old text, Refresh too): a refresh whose listing dates the file anew
    /// reads it again in place, its old text shown meanwhile; one that
    /// lists it at the same date reads nothing; Refresh in the reader reads
    /// it whatever the listing says, its folder's date first.
    func testAnOpenFileChangedOnTheHostShowsItsNewTextOnRefresh() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(version: "0.202.9", capabilities: [WorkspaceFilesClient.capability]))
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        func listing(_ mtime: Int) -> [String: Any] {
            ["ok": true, "entries": [["name": "notes.md", "path": "/w/notes.md", "isDirectory": false, "mtime": mtime]]]
        }
        let recent: [String: Any] = ["ok": true, "entries": [Any]()]
        let open = Task { await explorer.open(root: "/w", profile: appState.activeProfile) }
        try await held.answer(listing(100), toPathEnding: "/workspace/list")
        try await held.answer(recent, toPathEnding: "/workspace/recent")
        await open.value
        let file = try XCTUnwrap(explorer.rows().first?.entry)
        let viewing = Task { await explorer.view(file) }
        try await held.answer(["text": "first", "language": "markdown"], toPathEnding: "/api/fs/read-text")
        await viewing.value
        func reads() -> Int { held.sent.filter { $0.path.hasSuffix("/api/fs/read-text") }.count }
        XCTAssertEqual(reads(), 1)

        // Listed at the same date: the text shown stands.
        let unchanged = Task { await explorer.refresh() }
        try await held.answer(listing(100), toPathEnding: "/workspace/list")
        try await held.answer(recent, toPathEnding: "/workspace/recent")
        await unchanged.value
        XCTAssertEqual(reads(), 1, "a file its listing vouches for isn't read again")

        // Listed at a new date: read again, the old text shown meanwhile.
        let changed = Task { await explorer.refresh() }
        try await held.answer(listing(200), toPathEnding: "/workspace/list")
        for _ in 0..<1_000 where reads() < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(explorer.preview?.text, "first", "the old text shows until the new one lands")
        XCTAssertFalse(explorer.previewLoading)
        try await held.answer(["text": "second", "language": "markdown"], toPathEnding: "/api/fs/read-text")
        try await held.answer(recent, toPathEnding: "/workspace/recent")
        await changed.value
        XCTAssertEqual(explorer.preview?.text, "second")
        XCTAssertEqual(explorer.viewed?.modified, Date(timeIntervalSince1970: 200), "a save checks the new date")
        XCTAssertEqual(explorer.openFiles.first?.modified, Date(timeIntervalSince1970: 200))

        // Refresh in the reader: its folder's listing, then the text.
        let forced = Task { await explorer.reloadViewed(force: true) }
        try await held.answer(listing(300), toPathEnding: "/workspace/list")
        try await held.answer(["text": "third", "language": "markdown"], toPathEnding: "/api/fs/read-text")
        await forced.value
        let order = held.sent.suffix(2).map(\.path)
        XCTAssertEqual(order, ["/api/plugins/conduit_push/workspace/list", "/api/fs/read-text"], "the date is read before the text")
        XCTAssertEqual(explorer.preview?.text, "third")
        XCTAssertEqual(explorer.viewed?.modified, Date(timeIntervalSince1970: 300))
        XCTAssertTrue(explorer.keepsPreview(of: file.path))
        XCTAssertNil(explorer.reloadError)

        // A read that fails keeps the text shown and says the refresh failed.
        let failing = Task { await explorer.reloadViewed(force: true) }
        try await held.answer(listing(300), toPathEnding: "/workspace/list")
        try await held.answer(["detail": "down"], toPathEnding: "/api/fs/read-text", status: 500)
        await failing.value
        XCTAssertEqual(explorer.preview?.text, "third", "the last text stays")
        XCTAssertNotNil(explorer.reloadError)

        // A refresh that lists it at the same date clears the failure.
        let vouched = Task { await explorer.refresh() }
        try await held.answer(listing(300), toPathEnding: "/workspace/list")
        try await held.answer(recent, toPathEnding: "/workspace/recent")
        await vouched.value
        XCTAssertNil(explorer.reloadError, "a listing that vouches for the text clears the failure")

        // So does a save of the file.
        let failingAgain = Task { await explorer.reloadViewed(force: true) }
        try await held.answer(listing(300), toPathEnding: "/workspace/list")
        try await held.answer(["detail": "down"], toPathEnding: "/api/fs/read-text", status: 500)
        await failingAgain.value
        XCTAssertNotNil(explorer.reloadError)
        var savedEntry = try XCTUnwrap(explorer.viewed)
        savedEntry.modified = Date(timeIntervalSince1970: 400)
        explorer.saved(savedEntry, text: "saved")
        XCTAssertNil(explorer.reloadError, "a save clears the failure")
        XCTAssertEqual(explorer.preview?.text, "saved")

        // A reload held when the file is saved never lands its older text.
        let readsBefore = reads()
        let heldReload = Task { await explorer.reloadViewed(force: true) }
        try await held.answer(listing(400), toPathEnding: "/workspace/list")
        for _ in 0..<1_000 where reads() <= readsBefore { try await Task.sleep(for: .milliseconds(10)) }
        savedEntry.modified = Date(timeIntervalSince1970: 500)
        explorer.saved(savedEntry, text: "saved again")
        try await held.answer(["text": "older", "language": "markdown"], toPathEnding: "/api/fs/read-text")
        await heldReload.value
        XCTAssertEqual(explorer.preview?.text, "saved again", "the save outdates the held reload")
        XCTAssertEqual(explorer.viewed?.modified, Date(timeIntervalSince1970: 500))
        explorer.close()
        XCTAssertNil(explorer.reloadError)
    }

    func testATappedFileNameAsksThePluginAndALaterTapWins() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.132.0",
            capabilities: [WorkspaceFilesClient.capability, WorkspaceFilesClient.resolveCapability]
        ))
        appState.sessions = [macSession("chat-1")]
        appState.activeSessionId = "chat-1"
        appState.runtime.cwd = "/w/app"
        XCTAssertTrue(appState.activeChatArtifactSessionIDs.contains("chat-1"))
        let resolve = "/workspace/resolve"
        func lookups() -> Int { held.sent.filter { $0.path.hasSuffix(resolve) }.count }

        appState.revealWorkspaceFile("AppState.swift", line: 3)
        for _ in 0..<1_000 where lookups() < 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(lookups(), 1, "a bare name is looked up for the chat")
        let query = held.sent.last(where: { $0.path.hasSuffix(resolve) })?.query ?? ""
        XCTAssertTrue(query.contains("session_id=chat-1"), "the lookup names the chat: \(query)")
        XCTAssertNil(appState.workspaceReveal, "nothing opens until the plugin answers")

        // A second tap while the first lookup runs wins over its answer.
        appState.revealWorkspaceFile("out/gone.xlsx")
        for _ in 0..<1_000 where lookups() < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await held.answer(["ok": true, "path": "/w/app/Conduit/AppState.swift", "via": "chat"], toPathEnding: resolve)
        try await held.answer(["ok": true, "path": NSNull()], toPathEnding: resolve)
        for _ in 0..<1_000 where appState.composerNotice == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(appState.workspaceReveal, "the earlier tap's answer is dropped")
        XCTAssertEqual(appState.composerNotice?.hasPrefix("gone.xlsx isn"), true, appState.composerNotice ?? "")

        // A found file opens at its line, and takes the notice away.
        appState.revealWorkspaceFile("AppState.swift", line: 3)
        try await held.answer(["ok": true, "path": "/w/app/Conduit/AppState.swift", "via": "chat"], toPathEnding: resolve)
        for _ in 0..<1_000 where appState.workspaceReveal == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(appState.workspaceReveal?.path, "/w/app/Conduit/AppState.swift")
        XCTAssertEqual(appState.workspaceReveal?.line, 3)
        XCTAssertNil(appState.composerNotice)

        // A lookup still running when the chat changes says nothing there.
        appState.workspaceReveal = nil
        appState.revealWorkspaceFile("gone.md")
        for _ in 0..<1_000 where lookups() < 4 { try await Task.sleep(for: .milliseconds(10)) }
        appState.activeSessionId = "chat-2"
        try await held.answer(["ok": true, "path": NSNull()], toPathEnding: resolve)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(appState.composerNotice, "the answer was for the chat left")
        XCTAssertNil(appState.workspaceReveal)

        // A full path opens at once, without asking.
        appState.revealWorkspaceFile("/w/app/README.md")
        XCTAssertEqual(appState.workspaceReveal?.path, "/w/app/README.md")
        XCTAssertEqual(lookups(), 4)
    }

    /// Issue 5111: a chat in the home folder names its sent files from
    /// there (`.hermes/attachments/…`), so a tap on one did nothing.
    func testASentFileNamedFromTheChatsFolderIsFoundOnTheHost() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.132.0",
            capabilities: [WorkspaceFilesClient.capability, WorkspaceFilesClient.resolveCapability]
        ))
        appState.sessions = [macSession("chat-1")]
        appState.activeSessionId = "chat-1"
        appState.runtime.cwd = "/w/app"
        let sent = ".hermes/attachments/notes.txt"

        let full = await appState.hostPaths(ofSentFile: "/home/me/.hermes/attachments/notes.txt")
        XCTAssertEqual(full, ["/home/me/.hermes/attachments/notes.txt"], "a full path is asked for as it is")

        let found = Task { await appState.hostPaths(ofSentFile: sent) }
        try await held.answer(["ok": true, "path": "/home/me/.hermes/attachments/notes.txt", "via": "chat"],
                              toPathEnding: "/workspace/resolve")
        let foundPaths = await found.value
        XCTAssertEqual(foundPaths, ["/home/me/.hermes/attachments/notes.txt"], "the plugin knows where it is")

        let missed = Task { await appState.hostPaths(ofSentFile: sent) }
        try await held.answer(["ok": true, "path": NSNull()], toPathEnding: "/workspace/resolve")
        let missedPaths = await missed.value
        XCTAssertEqual(missedPaths, ["/w/app/.hermes/attachments/notes.txt", "~/.hermes/attachments/notes.txt"],
                       "else the chat's folder, then the home folder")
    }

    /// A file sent in a chat kept beside (a film's chat in Studio's Room) is
    /// that chat's: looked up with its ids, never the open chat's, and never
    /// in the open chat's folder.
    func testASentFileInAChatKeptBesideIsLookedUpInThatChat() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.132.0",
            capabilities: [WorkspaceFilesClient.capability, WorkspaceFilesClient.resolveCapability]
        ))
        appState.sessions = [macSession("chat-1")]
        appState.activeSessionId = "chat-1"
        appState.runtime.cwd = "/w/app"
        appState.besideChatIDs = ["film-1"]
        let kept = BackgroundChat(sessionIDs: ["film-1"], durableSessionID: "film-1", title: "Film",
                                  dashboardID: try XCTUnwrap(appState.dashboardIDOnScreen), profile: appState.activeProfile,
                                  isBotChat: false, state: ChatState())
        let sent = ".hermes/attachments/brief.pdf"
        let resolver = appState.gatewayMediaResolver

        let full = await resolver.hostPaths(ofSentFile: "/home/me/brief.pdf", keptChat: kept)
        XCTAssertEqual(full, ["/home/me/brief.pdf"], "a full path is asked for as it is")

        let found = Task { await resolver.hostPaths(ofSentFile: sent, keptChat: kept) }
        try await held.answer(["ok": true, "path": "/film/.hermes/attachments/brief.pdf", "via": "chat"],
                              toPathEnding: "/workspace/resolve")
        let foundPaths = await found.value
        XCTAssertEqual(foundPaths, ["/film/.hermes/attachments/brief.pdf"])
        let query = try XCTUnwrap(held.sent.last { $0.path.hasSuffix("/workspace/resolve") }?.query)
        XCTAssertTrue(query.contains("session_id=film-1"), query)
        XCTAssertFalse(query.contains("chat-1"), query)

        let missed = Task { await resolver.hostPaths(ofSentFile: sent, keptChat: kept) }
        try await held.answer(["ok": true, "path": NSNull()], toPathEnding: "/workspace/resolve")
        let missedPaths = await missed.value
        XCTAssertEqual(missedPaths, ["~/.hermes/attachments/brief.pdf"], "never the open chat's folder")
    }

    /// Issue 5366: a sent picture named from its chat's folder, with no copy
    /// in its message, stayed "Image attached". It's found as a sent file is,
    /// and kept on the phone for its own message.
    func testASentPictureNamedFromItsChatsFolderIsReadFromTheHost() async throws {
        let (appState, held, _) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.132.0",
            capabilities: [WorkspaceFilesClient.capability, WorkspaceFilesClient.resolveCapability]
        ))
        appState.sessions = [macSession("chat-1")]
        appState.activeSessionId = "chat-1"
        appState.besideChatIDs = ["film-1"]
        let kept = BackgroundChat(sessionIDs: ["film-1"], durableSessionID: "film-1", title: "Film",
                                  dashboardID: try XCTUnwrap(appState.dashboardIDOnScreen), profile: appState.activeProfile,
                                  isBotChat: false, state: ChatState())
        func picture(_ id: String, _ uri: String) -> Attachment {
            Attachment(id: id, name: "still.png", uri: uri, mimeType: "image/png", kind: .image)
        }
        let sent = picture("41-gateway-image-0", ".hermes/attachments/still.png")
        let resolver = appState.keptChatMediaResolver(kept)
        let png = "data:image/png;base64,iVBORw0KGgo="

        let read = Task { await resolver.sentPictureDataURL(sent, keptChat: kept) }
        try await held.answer(["ok": true, "path": "/film/.hermes/attachments/still.png", "via": "chat"],
                              toPathEnding: "/workspace/resolve")
        try await held.answer(["dataUrl": png], toPathEnding: "/api/fs/read-data-url")
        let dataURL = await read.value
        XCTAssertEqual(dataURL, png)
        let lookup = try XCTUnwrap(held.sent.last { $0.path.hasSuffix("/workspace/resolve") }?.query)
        XCTAssertTrue(lookup.contains("session_id=film-1"), lookup)
        let file = try XCTUnwrap(held.sent.last { $0.path.hasSuffix("/api/fs/read-data-url") }?.query?.removingPercentEncoding)
        XCTAssertTrue(file.contains("/film/.hermes/attachments/still.png"), file)

        // Two chats' pictures of one name are two pictures; a full path is
        // one file, whichever message names it.
        let key = try XCTUnwrap(resolver.imageCacheKey(for: sent))
        XCTAssertNotEqual(key, resolver.imageCacheKey(for: picture("52-gateway-image-0", sent.uri)))
        XCTAssertEqual(resolver.imageCacheKey(for: picture("a", "/w/still.png")),
                       resolver.imageCacheKey(for: picture("b", "/w/still.png")))
        XCTAssertNil(resolver.imageCacheKey(for: picture("c", "")), "nothing says where it is")
    }

    /// Issue 5366: a clip was known by its path alone, so the same path on
    /// two dashboards, or one named from two chats' folders, shared a player.
    func testAClipIsKnownByWhoseFileItIs() throws {
        let (appState, _, vps) = heldSwitchFixture()
        let here = appState.gatewayMediaResolver
        let far = appState.keptGatewayMediaResolver(dashboardID: vps.id, profile: here.profile)
        let atlas = appState.gatewayMediaResolver(for: "atlas")
        XCTAssertNotEqual(here.clipID("/w/take.m4a"), far.clipID("/w/take.m4a"), "another dashboard's")
        XCTAssertNotEqual(here.clipID("/w/take.m4a"), atlas.clipID("/w/take.m4a"), "another profile's")
        XCTAssertNotEqual(here.clipID("take.m4a", in: "41-gateway-file-0"), here.clipID("take.m4a", in: "52-gateway-file-0"),
                          "another message's folder")
        XCTAssertEqual(here.clipID("/w/take.m4a", in: "41-gateway-file-0"), here.clipID("/w/take.m4a"), "one file is one clip")
    }

    /// A kept chat's files are looked up and read as the profile it runs in
    /// (a voice job's own), on its own dashboard, and nowhere once that
    /// dashboard's connection is gone.
    func testAKeptChatsFilesAreReadAsTheProfileItRunsInOnItsOwnDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.132.0",
            capabilities: [WorkspaceFilesClient.capability, WorkspaceFilesClient.resolveCapability]
        ))
        func chat(on dashboard: UUID) -> BackgroundChat {
            BackgroundChat(sessionIDs: ["job-1"], durableSessionID: "job-1", title: "Job", dashboardID: dashboard,
                           profile: appState.activeProfile, runsIn: "atlas", isBotChat: false, state: ChatState())
        }
        appState.besideChatIDs = ["job-1"]
        let here = chat(on: try XCTUnwrap(appState.dashboardIDOnScreen))
        let resolver = appState.keptChatMediaResolver(here)
        XCTAssertEqual(resolver.profile, "atlas")
        XCTAssertEqual(resolver.dashboardID, here.dashboardID)
        XCTAssertTrue(appState.keptChatMediaResolver(here) === resolver, "one instance, so its rows don't redraw")
        let found = Task { await resolver.hostPaths(ofSentFile: "brief/a.pdf", keptChat: here) }
        try await held.answer(["ok": true, "path": "/atlas/brief/a.pdf", "via": "chat"], toPathEnding: "/workspace/resolve")
        let paths = await found.value
        XCTAssertEqual(paths, ["/atlas/brief/a.pdf"])
        let query = try XCTUnwrap(held.sent.last { $0.path.hasSuffix("/workspace/resolve") }?.query)
        XCTAssertTrue(query.contains("profile=atlas"), query)

        let asked = held.sent.count
        let gone = appState.keptChatMediaResolver(chat(on: vps.id))
        XCTAssertEqual(gone.dashboardID, vps.id)
        let read = await gone.dataURL(for: "/vps/a.png")
        XCTAssertNil(read)
        XCTAssertEqual(held.sent.count, asked, "nothing is asked of the dashboard on screen")

        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge, connection: connection, keptAt: Date())
        let far = appState.keptChatMediaResolver(chat(on: vps.id))
        XCTAssertEqual(far.dashboardID, vps.id)
        // The pane and the screen read one profile's files on two dashboards:
        // neither's reader replaces the other's, or their rows would redraw
        // on every publish (issue 5366).
        XCTAssertTrue(appState.keptChatMediaResolver(here) === resolver)
        XCTAssertTrue(appState.keptChatMediaResolver(chat(on: vps.id)) === far)
        let farRead = Task { await far.dataURL(for: "/vps/a.txt") }
        try await farHeld.answer(["dataUrl": "data:text/plain;base64,aGk="], toPathEnding: "/api/fs/read-data-url")
        let dataURL = await farRead.value
        XCTAssertEqual(dataURL, "data:text/plain;base64,aGk=")
        XCTAssertEqual(held.sent.count, asked, "nor here")
    }

    /// #5258's review: another combined dashboard's chat, open in place, has
    /// its files on that dashboard: found and read there, never on the one
    /// on screen.
    /// A far chat's reads run on its own dashboard's connection, and its
    /// screen asks about them from outside that scope.
    func testAFarChatsSlowReadIsSeenFromItsScreen() throws {
        let (appState, _, vps) = heldSwitchFixture()
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "default")
        addTeardownBlock { @MainActor in appState.farChat = nil }
        let (key, end) = appState.act(onRuntime: kept.runtime) { () -> (ChatScrollSessionKey?, @MainActor @Sendable () -> Void) in
            appState.isConnected = true
            appState.activeSessionId = "far-chat-1"
            return (appState.activeChatScrollSessionIdentity.canonicalSessionKey, appState.beginChatUpdateCheck())
        }
        let conversation = try XCTUnwrap(key)
        XCTAssertTrue(appState.chatUpdateIsChecking(conversation: conversation))
        end()
        XCTAssertFalse(appState.chatUpdateIsChecking(conversation: conversation))
    }

    func testAFarChatsFilesAreReadFromItsOwnDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.releaseAll() }
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: farHeld.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        XCTAssertTrue(appState.chatMediaResolver === appState.gatewayMediaResolver, "the screen's own chat")

        appState.runtime.cwd = "/mac/app"
        kept.runtime.runtime.cwd = "/vps/app"
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "work")
        addTeardownBlock { @MainActor in appState.farChat = nil }
        let resolver = appState.chatMediaResolver
        XCTAssertEqual(resolver.dashboardID, vps.id)
        XCTAssertEqual(resolver.profile, "work")
        XCTAssertTrue(appState.chatMediaResolver === resolver, "one instance, so its rows don't redraw")

        let paths = await resolver.hostPaths(ofSentFile: ".hermes/attachments/a.txt")
        XCTAssertEqual(paths, ["/vps/app/.hermes/attachments/a.txt", "~/.hermes/attachments/a.txt"])
        let elsewhere = await appState.gatewayMediaResolver.hostPaths(ofSentFile: ".hermes/attachments/a.txt")
        XCTAssertEqual(elsewhere, [".hermes/attachments/a.txt"], "the screen's reader isn't given the far host's paths")

        let read = Task { await resolver.dataURL(for: "/vps/app/a.txt") }
        try await farHeld.answer(["dataUrl": "data:text/plain;base64,aGk="], toPathEnding: "/api/fs/read-data-url")
        let dataURL = await read.value
        XCTAssertEqual(dataURL, "data:text/plain;base64,aGk=")
        XCTAssertFalse(held.sent.contains { $0.path.hasPrefix("/api/fs/") }, "nothing was asked of the dashboard on screen")
    }

    func testAVoiceCallTranscriptOpenOnTheOldDashboardIsClosedBySwitching() async {
        let (appState, _, vps) = heldSwitchFixture()
        appState.chatCallTranscript = VoiceChatCall(callID: "mac-call", turns: [])

        await appState.switchDashboard(to: vps.id)

        XCTAssertNil(appState.chatCallTranscript, "the Mac's call transcript doesn't stay up over the VPS")
    }

    /// Picking another file while one loads: only the latest pick's answer
    /// (or failure) shows, and it is the one that ends the loading state.
    func testOnlyTheLatestWorkspaceFilePickShows() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let explorer = WorkspaceExplorer()
        explorer.attach(appState)
        func file(_ name: String) -> WorkspaceEntry {
            WorkspaceEntry(name: name, path: "/w/\(name)", isDirectory: false)
        }
        let first = Task { await explorer.view(file("a.txt")) }
        try await held.waitForRequests(1)
        let second = Task { await explorer.view(file("b.txt")) }
        try await held.waitForRequests(2)

        try await held.answer(["text": "a's text"])
        await first.value
        XCTAssertNil(explorer.preview, "a.txt's text never shows under b.txt")
        XCTAssertTrue(explorer.previewLoading, "b.txt is still loading")

        try await held.answer(["text": "b's text"])
        await second.value
        XCTAssertEqual(explorer.viewed?.path, "/w/b.txt")
        XCTAssertEqual(explorer.preview?.text, "b's text")
        XCTAssertFalse(explorer.previewLoading)

        let third = Task { await explorer.view(file("c.txt")) }
        try await held.waitForRequests(3)
        let fourth = Task { await explorer.view(file("d.txt")) }
        try await held.waitForRequests(4)
        try await held.answer(["error": "gone"], status: 500)
        await third.value
        XCTAssertNil(explorer.previewError, "c.txt's failure isn't shown for d.txt")
        try await held.answer(["text": "d's text"])
        await fourth.value
        XCTAssertEqual(explorer.preview?.text, "d's text")
    }
}

// MARK: - Voice-call history stays with its dashboard

extension AppStateMultiDashboardTests {

    /// Switching selects the next dashboard before it closes the live
    /// call, so the closing save must not take the selection's id.
    func testACallLiveDuringASwitchIsKeptForTheDashboardItWasOn() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID).uuidString
        defaults.set(mac, forKey: AppState.chatResumeServerIdentityKey)
        appState.beginVoiceCallRecordingForTesting(engine: .geminiLive, turns: [
            VoiceConversationTranscriptEntry(speaker: .user, text: "Add milk to the list"),
            VoiceConversationTranscriptEntry(speaker: .assistant, text: "Added."),
        ])

        await appState.switchDashboard(to: vps.id)
        XCTAssertEqual(VoiceTranscriptOutbox.load(from: defaults).entries.map(\.dashboard), [mac])

        // The closing save can't reach the Mac now; what it puts back is
        // still the Mac's, never sent to the VPS when it connects.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(VoiceTranscriptOutbox.load(from: defaults).entries.map(\.dashboard), [mac])
    }

    /// A checkpoint with nothing new since the last writes nothing, so a
    /// quiet call doesn't rewrite the outbox every 15 seconds (#1002).
    func testAQuietCallCheckpointLeavesTheOutboxAlone() throws {
        let (appState, _, _) = heldSwitchFixture()
        appState.beginVoiceCallRecordingForTesting(engine: .geminiLive, turns: [
            VoiceConversationTranscriptEntry(speaker: .user, text: "Add milk to the list"),
        ])
        appState.checkpointVoiceCallForTesting()
        XCTAssertEqual(VoiceTranscriptOutbox.load(from: defaults).entries.first?.request.turns.count, 1)

        defaults.removeObject(forKey: VoiceTranscriptOutbox.storageKey)
        appState.checkpointVoiceCallForTesting()
        XCTAssertNil(defaults.data(forKey: VoiceTranscriptOutbox.storageKey), "Nothing new, nothing written")

        appState.checkpointVoiceCallForTesting(adding: [VoiceConversationTranscriptEntry(speaker: .assistant, text: "Added.")])
        XCTAssertEqual(VoiceTranscriptOutbox.load(from: defaults).entries.first?.request.turns.count, 2, "A new turn is written")
    }

    /// A call's jobs are tagged one request at a time; a switch while one
    /// is in flight stops the rest instead of sending them to the next
    /// dashboard's profile of the same name.
    func testQueuedVoiceTagsAreNeverSentToTheDashboardSwitchedTo() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID).uuidString
        var outbox = VoiceTranscriptOutbox()
        outbox.add(.init(
            dashboard: mac, profile: appState.activeProfile,
            request: VoiceTranscriptSaveRequest(
                callID: "c1", engine: .gptLive, sessionID: nil, title: "Call",
                turns: [VoiceTranscriptTurn(index: 0, role: .user, text: "Start two jobs", at: Date())]
            ),
            queuedAt: Date(),
            jobSessionIDs: ["job-1", "job-2"]
        ))
        outbox.store(in: defaults)

        let save = Task { await appState.saveQueuedVoiceCallsNow() }
        try await held.answer(["ok": true, "session_id": "row-1", "written": 1])   // the call saves on the Mac
        await save.value
        try await held.waitForRequests(2)   // the first job's tag

        await appState.switchDashboard(to: vps.id)
        let vpsRequests = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        appState.installDashboardTicketBridgeForTesting(vpsRequests.bridge)   // the VPS connects
        addTeardownBlock { @MainActor in vpsRequests.releaseAll() }
        try await held.answer()   // the Mac's answer lands after the switch
        for _ in 0..<100 where vpsRequests.sent.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(vpsRequests.sent.isEmpty, "the Mac's tags were sent to the VPS: \(vpsRequests.sent.map(\.path))")
    }

    /// A reconnect to the same dashboard (a new bridge) isn't a switch: the
    /// rest of the call's job tags still go, since tags aren't retried.
    func testQueuedVoiceTagsGoOnAfterAReconnectToTheSameDashboard() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        var outbox = VoiceTranscriptOutbox()
        outbox.add(.init(
            dashboard: mac.uuidString, profile: appState.activeProfile,
            request: VoiceTranscriptSaveRequest(
                callID: "c1", engine: .gptLive, sessionID: nil, title: "Call",
                turns: [VoiceTranscriptTurn(index: 0, role: .user, text: "Start two jobs", at: Date())]
            ),
            queuedAt: Date(),
            jobSessionIDs: ["job-1", "job-2"]
        ))
        outbox.store(in: defaults)

        let save = Task { await appState.saveQueuedVoiceCallsNow() }
        try await held.answer(["ok": true, "session_id": "row-1", "written": 1])
        await save.value
        try await held.waitForRequests(2)   // the first job's tag

        let reconnected = HeldDashboardRequests(baseURL: held.bridge.baseURL, dashboardID: mac)
        appState.installDashboardTicketBridgeForTesting(reconnected.bridge)   // the Mac reconnects
        addTeardownBlock { @MainActor in reconnected.releaseAll() }
        try await held.answer()   // the first tag's answer lands after it
        try await reconnected.waitForRequests(1)

        XCTAssertEqual(reconnected.sent.map(\.path), ["/api/plugins/conduit_push/voice/tags"], "the second job's tag still goes to the Mac")
    }

    /// A switch that lands right after the closing save: the jobs' tags and
    /// the chat link can't go to the Mac now, so the call stays queued for
    /// it, and the Mac's next save run files them.
    func testACallSavedJustBeforeASwitchStillFilesItsJobsLater() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        appState.beginVoiceCallRecordingForTesting(engine: .geminiLive, turns: [
            VoiceConversationTranscriptEntry(speaker: .user, text: "Look into the logs"),
            VoiceConversationTranscriptEntry(speaker: .assistant, text: "On it."),
        ], jobs: ["job-1"])

        appState.closeGeminiLiveConversation()
        try await held.waitForRequests(1)   // the closing save
        appState.selectDashboardTarget(vps.id)   // the switch lands before the save's answer is applied
        try await held.answer(["ok": true, "session_id": "row-1", "written": 2])
        func queued() -> [VoiceTranscriptOutbox.Entry] {
            VoiceTranscriptOutbox.load(from: defaults).entries.filter { $0.request.sessionID == "row-1" }
        }
        for _ in 0..<100 where queued().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(queued().map(\.dashboard), [mac.uuidString], "kept for the Mac")
        XCTAssertEqual(queued().first?.jobSessionIDs, ["job-1"])
        XCTAssertEqual(held.sent.count, 1, "nothing more went out after the switch")

        // Back on the Mac: the save is a replay the host skips, then the job is filed.
        appState.selectDashboardTarget(mac)
        let save = Task { await appState.saveQueuedVoiceCallsNow() }
        try await held.waitForRequests(2)
        try await held.answer(["ok": true, "session_id": "row-1", "written": 2])
        await save.value
        try await held.waitForRequests(3)
        XCTAssertEqual(held.sent.map(\.path).last, "/api/plugins/conduit_push/voice/tags")
        XCTAssertTrue(VoiceTranscriptOutbox.load(from: defaults).entries.isEmpty)
    }
}

// MARK: - Kept settings answers (#1533)

extension AppStateMultiDashboardTests {
    /// A settings page's read is kept for the dashboard and profile that
    /// answered, so the page opens on it next time; another profile's or
    /// dashboard's pages don't.
    func testSettingsAnswersAreKeptForTheDashboardAndProfileThatAnswered() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]), "Nothing kept yet")
        let load = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(1)
        try await held.answer(["display": ["skin": "ares"]])
        let settings = await load.value

        XCTAssertEqual(settings["display.skin"], .text("ares"))
        XCTAssertEqual(appState.keptProfileSettings(keys: ["display.skin"])?["display.skin"], .text("ares"))
        appState.setActiveProfileForTesting("work")
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]), "Another profile's pages")
        appState.setActiveProfileForTesting("default")
        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]), "Another dashboard's pages")
    }

    /// A read that lands after a switch is kept for neither dashboard.
    func testASettingsReadLandingAfterASwitchIsNotKept() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let load = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(1)

        await appState.switchDashboard(to: vps.id)
        try await held.answer(["display": ["skin": "ares"]])
        _ = await load.value

        let store = appState.offlineChatCacheForTesting
        XCTAssertNil(store.keptAnswer(AppState.KeptRoute.config, dashboardID: mac, profile: "default"))
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]))
    }

    /// A write that lands after a switch is kept for the dashboard it was
    /// made on, whose pages open on it when it's back, a config save and a
    /// forget alike; the dashboard open by then keeps nothing of it.
    func testAWriteLandingAfterASwitchIsKeptForItsDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let owner = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        let memory = Task { try await appState.pulseClient.memory() }
        try await held.waitForRequests(1)
        try await held.answer(["items": [
            ["id": 1, "text": "Call Ann", "kind": "commitment"], ["id": 2, "text": "Book the flights", "kind": "commitment"],
        ]])
        _ = try await memory.value

        let save = Task { await appState.setProfileSetting("display.skin", value: .text("slate")) }
        try await held.waitForRequests(2)       // the save's config read
        try await held.answer(["display": ["skin": "ares"]])
        try await held.waitForRequests(3)       // ... and its write
        appState.selectDashboardTarget(vps.id)
        try await held.answer()
        _ = await save.value
        await appState.forgetKeptPulseMemoryItem(id: 1, owner: owner)      // a forget landing now
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]), "Nothing of them on the VPS")
        XCTAssertNil(appState.keptPulseMemory())

        appState.selectDashboardTarget(mac)
        XCTAssertEqual(appState.keptProfileSettings(keys: ["display.skin"])?["display.skin"], .text("slate"), "The Mac's pages open on its save")
        XCTAssertEqual(appState.keptPulseMemory()?.map(\.text), ["Book the flights"], "and its list without what it forgot")
    }

    /// Delete Saved Chats takes the settings pages' kept answers, and a
    /// read it overtook keeps nothing: the page shows Hermes' answer, and
    /// nothing comes back on the phone.
    func testDeleteSavedChatsTakesTheKeptSettingsAnswers() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let first = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(1)
        try await held.answer(["display": ["skin": "ares"]])
        _ = await first.value
        XCTAssertNotNil(appState.keptProfileSettings(keys: ["display.skin"]))

        appState.deleteSavedChats()
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]), "Deleted with the saved chats")

        let second = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(2)
        appState.deleteSavedChats()
        try await held.answer(["display": ["skin": "slate"]])
        let settings = await second.value
        XCTAssertEqual(settings["display.skin"], .text("slate"), "The page shows Hermes' answer")
        XCTAssertNil(appState.keptProfileSettings(keys: ["display.skin"]), "but a read the delete overtook keeps nothing")
    }

    /// Delete Saved Chats takes the ring's quota copied from the kept
    /// answer too, so the dot it drew doesn't outlive the delete.
    func testDeleteSavedChatsTakesTheRingsKeptQuota() throws {
        let (appState, _, _) = heldSwitchFixture()
        let owner = PlanLimitsOwner(dashboardID: try XCTUnwrap(appState.activeDashboardID), profile: appState.activeProfile)
        let quotas = ProviderQuota.list(from: ["providers": [["slug": "openai", "name": "OpenAI", "usage": ["windows": [["label": "5h", "used_percent": 90]]]]]])
        let asked = Date()
        let far = PlanLimitsOwner(dashboardID: UUID(), profile: "work")
        appState.planLimits[owner] = PlanLimitsRead(quotas: quotas, askedAt: asked)
        appState.planLimits[far] = PlanLimitsRead(quotas: quotas, askedAt: asked)

        appState.deleteSavedChats()
        XCTAssertNil(appState.planLimits[owner]?.quotas, "Deleted with the saved chats")
        XCTAssertNil(appState.planLimits[far]?.quotas, "every dashboard's and profile's")
        XCTAssertEqual(appState.planLimits[owner]?.askedAt, asked, "when it was asked stays, so reads keep their pace")
    }

    /// A sign-out's wipe takes that dashboard's ring quota with when it was
    /// asked, so the next sign-in reads anew; another dashboard's stays.
    func testASignOutsWipeTakesTheDashboardsRingQuota() throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = PlanLimitsOwner(dashboardID: try XCTUnwrap(appState.activeDashboardID), profile: "default")
        let macWork = PlanLimitsOwner(dashboardID: mac.dashboardID, profile: "work")
        let far = PlanLimitsOwner(dashboardID: vps.id, profile: "default")
        for owner in [mac, macWork, far] {
            appState.planLimits[owner] = PlanLimitsRead(quotas: [], askedAt: Date())
            appState.narrowedReasoning[owner] = []
        }

        appState.wipeOfflineChatCache(dashboardID: mac.dashboardID)
        XCTAssertNil(appState.planLimits[mac], "the wiped dashboard's quota goes")
        XCTAssertNil(appState.planLimits[macWork], "every profile's on it")
        XCTAssertNotNil(appState.planLimits[far], "another dashboard's stays")
        XCTAssertEqual(Array(appState.narrowedReasoning.keys), [far], "with the reasoning levels read there")

        appState.wipeOfflineChatCache(dashboardID: nil)
        XCTAssertTrue(appState.planLimits.isEmpty, "a wipe of every dashboard takes them all")
    }

    /// Delegation's pause holds every profile on a Hermes, so every
    /// profile's page opens on the value any of them last read; another
    /// dashboard's doesn't.
    func testDelegationsKeptPauseIsTheDashboards() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        appState.offlineChatCacheForTesting.recordAnswer(
            ["paused": true],
            route: AppState.KeptRoute.delegationStatus,
            dashboardID: mac,
            profile: AppState.KeptRoute.everyProfile
        )

        XCTAssertEqual(appState.keptDelegationPaused(), true)
        appState.setActiveProfileForTesting("work")
        XCTAssertEqual(appState.keptDelegationPaused(), true, "Another profile's page opens on it")
        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.keptDelegationPaused(), "Another dashboard's page doesn't")
    }

    /// Settings > Passwords & logins opens on the list kept for the
    /// dashboard and profile: never another profile's vault, or another
    /// dashboard's.
    func testThePasswordsPageOpensOnTheProfilesKeptVault() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let snapshot = CredentialVaultSnapshot(
            items: [VaultItem(id: "a1", kind: "login", label: "GitHub", origin: "https://github.com", identifier: "me@example.com", identifierType: "email", hasOTP: true)],
            sources: [VaultSource(name: "bitwarden", displayName: "Bitwarden", enabled: true, needsUnlock: true, unlocked: false, installed: true)]
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        appState.offlineChatCacheForTesting.recordAnswer(
            json, route: AppState.credentialVaultRoute, dashboardID: mac, profile: appState.activeProfile
        )

        XCTAssertEqual(appState.keptCredentialVault(), snapshot)
        let profile = appState.activeProfile
        appState.setActiveProfileForTesting("work")
        XCTAssertNil(appState.keptCredentialVault(), "Another profile has a vault of its own")
        appState.setActiveProfileForTesting(profile)
        XCTAssertEqual(appState.keptCredentialVault(), snapshot)
        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.keptCredentialVault(), "Another dashboard's page doesn't")
    }

    /// A config save is what the settings pages open on next, without
    /// another read.
    func testAConfigSaveIsWhatTheSettingsPagesOpenOnNext() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let save = Task { await appState.setProfileSetting("display.skin", value: .text("slate")) }
        try await held.waitForRequests(1)       // the config read
        try await held.answer(["display": ["skin": "ares"], "agent": ["max_turns": 90]])
        try await held.waitForRequests(2)       // ... and its write
        try await held.answer()
        let saved = await save.value

        XCTAssertTrue(saved)
        let kept = try XCTUnwrap(appState.keptProfileSettings(keys: ["display.skin", "agent.max_turns"]))
        XCTAssertEqual(kept["display.skin"], .text("slate"))
        XCTAssertEqual(kept["agent.max_turns"], .number(90))
    }

    /// A read asked before the phone wrote what it answers with, a forget
    /// or a save, never puts its older answer back over the write; one
    /// asked after it does replace it.
    func testAReadAskedBeforeAWriteNeverPutsItsAnswerBack() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let owner = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        let client = appState.pulseClient
        let items: [String: Any] = ["items": [
            ["id": 1, "text": "Call Ann", "kind": "commitment"], ["id": 2, "text": "Book the flights", "kind": "commitment"],
        ]]
        let first = Task { try await client.memory() }
        try await held.waitForRequests(1)
        try await held.answer(items)
        _ = try await first.value

        let older = Task { try await client.memory() }
        try await held.waitForRequests(2)
        await appState.forgetKeptPulseMemoryItem(id: 1, owner: owner)
        try await held.answer(items)
        _ = try await older.value
        XCTAssertEqual(appState.keptPulseMemory()?.map(\.text), ["Book the flights"], "Asked before the forget")

        // A settings page's read, asked before a save, answers after it.
        let load = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(3)
        let save = Task { await appState.setProfileSetting("display.skin", value: .text("slate")) }
        try await held.waitForRequests(4)       // the save's config read
        try await held.answer(["display": ["skin": "ares"]], at: 1)
        try await held.waitForRequests(5)       // ... and its write
        try await held.answer(at: 1)
        let saved = await save.value
        XCTAssertTrue(saved)
        try await held.answer(["display": ["skin": "ares"]])
        let shown = await load.value
        XCTAssertEqual(shown["display.skin"], .text("ares"), "The page shows its read's answer")
        XCTAssertEqual(appState.keptProfileSettings(keys: ["display.skin"])?["display.skin"], .text("slate"), "but the save stays kept")

        let after = Task { await appState.loadProfileSettings(keys: ["display.skin"]) }
        try await held.waitForRequests(6)
        try await held.answer(["display": ["skin": "mono"]])
        _ = await after.value
        XCTAssertEqual(appState.keptProfileSettings(keys: ["display.skin"])?["display.skin"], .text("mono"), "Asked after the save")
    }

    /// A write that leaves nothing to keep, a forget with no list kept or a
    /// memory provider's save with no config kept, still outranks a read
    /// asked before it: that read's answer isn't kept after it.
    func testAWriteWithNothingKeptStillOutranksAnOlderRead() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let owner = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        let older = Task { try await appState.pulseClient.memory() }
        try await held.waitForRequests(1)
        await appState.forgetKeptPulseMemoryItem(id: 1, owner: owner)
        try await held.answer(["items": [["id": 1, "text": "Call Ann", "kind": "commitment"]]])
        _ = try await older.value
        XCTAssertNil(appState.keptPulseMemory(), "Asked before the forget")

        let load = Task { await appState.loadProfileSettings(keys: ["memory.provider"]) }
        try await held.waitForRequests(2)
        let save = Task { await appState.setProfileSetting("memory.provider", value: .text("honcho")) }
        try await held.waitForRequests(3)       // the plugin providers' write
        try await held.answer(at: 1)
        let saved = await save.value
        XCTAssertTrue(saved)
        try await held.answer(["memory": ["provider": "builtin"]])
        _ = await load.value
        XCTAssertNil(appState.keptProfileSettings(keys: ["memory.provider"]), "Asked before the save")

        // A save that lands after a switch to another profile counts for
        // the profile it was made on all the same.
        let olderLoad = Task { await appState.loadProfileSettings(keys: ["memory.provider"]) }
        try await held.waitForRequests(4)
        let switchedSave = Task { await appState.setProfileSetting("memory.provider", value: .text("holographic")) }
        try await held.waitForRequests(5)
        appState.setActiveProfileForTesting("work")
        try await held.answer(at: 1)
        let switchedSaved = await switchedSave.value
        XCTAssertFalse(switchedSaved, "The page it was made on is gone")
        try await held.answer(["memory": ["provider": "builtin"]])
        _ = await olderLoad.value
        appState.setActiveProfileForTesting("default")
        XCTAssertNil(appState.keptProfileSettings(keys: ["memory.provider"]), "Asked before a save that landed after a switch")

        // And one that lands after a switch to another dashboard counts for
        // the dashboard it was made on, where a read asked before it then
        // answers.
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let leftLoad = Task { await appState.loadProfileSettings(keys: ["memory.provider"]) }
        try await held.waitForRequests(6)
        let leftSave = Task { await appState.setProfileSetting("memory.provider", value: .text("mem0")) }
        try await held.waitForRequests(7)
        appState.selectDashboardTarget(vps.id)
        try await held.answer(at: 1)
        let leftSaved = await leftSave.value
        XCTAssertFalse(leftSaved, "The dashboard it was made on is gone")
        appState.selectDashboardTarget(mac)
        try await held.answer(["memory": ["provider": "builtin"]])
        _ = await leftLoad.value
        XCTAssertNil(appState.keptProfileSettings(keys: ["memory.provider"]), "Asked before a save that landed after a dashboard switch")
    }

    /// A memory provider's save that lands after a switch to another
    /// dashboard keeps the written choice in the config kept for the
    /// dashboard it was made on, which the page opens on when it's back;
    /// the dashboard switched to keeps nothing of it.
    func testAMemoryProviderSaveLandingAfterASwitchIsKeptForItsDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let load = Task { await appState.loadProfileSettings(keys: ["memory.provider"]) }
        try await held.waitForRequests(1)
        try await held.answer(["memory": ["provider": "builtin"]])
        _ = await load.value
        XCTAssertEqual(appState.keptProfileSettings(keys: ["memory.provider"])?["memory.provider"], .text("builtin"))

        let save = Task { await appState.setProfileSetting("memory.provider", value: .text("mem0")) }
        try await held.waitForRequests(2)       // the plugin providers' write
        await appState.switchDashboard(to: vps.id)   // its bridge goes: the answer lands after the switch
        try await held.answer()
        let saved = await save.value
        XCTAssertFalse(saved, "The dashboard it was made on is gone")
        let write = try XCTUnwrap(held.requests(method: "PUT").last)
        XCTAssertEqual(write.path, "/api/dashboard/plugin-providers")
        let body = try XCTUnwrap(write.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body["memory_provider"] as? String, "mem0")
        XCTAssertNil(appState.keptProfileSettings(keys: ["memory.provider"])?["memory.provider"],
                     "The dashboard switched to keeps nothing of it")
        await appState.switchDashboard(to: mac)
        XCTAssertEqual(appState.keptProfileSettings(keys: ["memory.provider"])?["memory.provider"], .text("mem0"),
                       "Its own dashboard opens on the written choice")
    }

    /// A chat's Artifacts list asked before a removal is kept without what
    /// was removed, though it answers after it; an Undo brings the row back;
    /// and a change that ends after a switch follows its own dashboard's
    /// lists, not those of the one on screen (#5479).
    func testAnArtifactsListAskedBeforeARemovalIsKeptWithoutIt() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let source = ArtifactSource(profile: "default", sessionIDs: ["s1"])
        let route = try XCTUnwrap(ArtifactsClient.keptRoute(source, filter: .all, query: "", showMissing: true))
        let rows: [String: Any] = ["ok": true, "items": ["/w/a", "/w/b"].map {
            ["kind": "file", "source": "written", "path": $0, "session_id": "s1", "message_id": 1, "timestamp": 1_760_000_000.0]
        }]
        func opensOn(_ dashboard: UUID) -> [String?]? {
            let store = appState.offlineChatCacheForTesting
            return ArtifactsClient.keptPage(source, filter: .all, query: "", showMissing: true, in: KeptAnswers(
                kept: { store.keptAnswer($0, dashboardID: dashboard, profile: "default") }, keep: { _, _, read in try await read() }
            ))?.items.map(\.path)
        }
        var release: CheckedContinuation<Void, Never>?
        let answers = appState.screenAnswers(profile: "default")
        let late = Task { try await answers.keep(route, false) {
            await withCheckedContinuation { release = $0 }
            return rows
        } }
        while release == nil { await Task.yield() }
        await appState.changeKeptArtifacts(.removed(["/w/a"]), profile: "default", on: mac)
        release?.resume()
        _ = try await late.value
        appState.offlineChatCacheForTesting.waitForPendingWrites()
        XCTAssertEqual(opensOn(mac), ["/w/b"])
        await appState.changeKeptArtifacts(.restored(["/w/a"], was: [:]), profile: "default", on: mac)
        XCTAssertEqual(opensOn(mac), ["/w/a", "/w/b"])

        await appState.switchDashboard(to: vps.id)
        appState.offlineChatCacheForTesting.recordAnswer(rows, route: route, dashboardID: vps.id, profile: "default")
        await appState.changeKeptArtifacts(.deleted(["/w/a"]), profile: "default", on: mac)
        await appState.changeKeptArtifacts(.removed(["/w/b"]), profile: "default", on: mac)
        XCTAssertEqual(opensOn(mac), ["/w/a"])
        XCTAssertEqual(opensOn(vps.id), ["/w/a", "/w/b"], "The one on screen kept its own")
    }

    /// Another profile's very first Artifacts read is on its way while a file
    /// it lists is deleted: nothing of it is kept to look in yet, so its host
    /// is asked, and the answer isn't kept with the file in it (#5521). A
    /// profile with nothing kept and nothing out isn't asked.
    func testAFirstArtifactsReadStillOutIsKeptWithoutAFileDeletedMeanwhile() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let source = ArtifactSource(profile: "atlas", sessionIDs: [])
        let route = try XCTUnwrap(ArtifactsClient.keptRoute(source, filter: .all, query: "", showMissing: false))
        await appState.changeArtifactsKeptElsewhere(deleted: ["default": ["/w/a"]], among: ["default", "atlas"], on: mac)
        XCTAssertTrue(held.sent.isEmpty)

        var release: CheckedContinuation<Void, Never>?
        let answers = appState.screenAnswers(profile: "atlas")
        let first = Task { try await answers.keep(route, false) {
            await withCheckedContinuation { release = $0 }
            return ["ok": true, "items": ["/w/a", "/w/b"].map {
                ["kind": "file", "source": "written", "path": $0, "session_id": "s1", "message_id": 1, "timestamp": 1_760_000_000.0]
            }]
        } }
        while release == nil { await Task.yield() }
        let change = Task {
            await appState.changeArtifactsKeptElsewhere(deleted: ["default": ["/w/a"]], among: ["default", "atlas"], on: mac)
        }
        try await held.waitForRequests(1, method: "POST")
        XCTAssertEqual(held.sent.last?.query, "profile=atlas")
        try await held.answer(["ok": true, "files": [["id": "/w/a", "refused": "gone"]]], toMethod: "POST")
        await change.value
        release?.resume()
        _ = try await first.value
        appState.offlineChatCacheForTesting.waitForPendingWrites()
        let kept = try XCTUnwrap(appState.offlineChatCacheForTesting.keptAnswer(route, dashboardID: mac, profile: "atlas"))
        let rows = try XCTUnwrap(kept["items"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["exists"] as? Bool }, [false, nil])
        XCTAssertTrue(appState.screenReadsOut.isEmpty)
    }

    /// Capabilities' kept answers are those of the dashboard they were
    /// made for: a change that lands after a switch to another one changes
    /// that dashboard's copy, which its tabs open on when it's back, and the
    /// dashboard open by then keeps nothing of it (#1533).
    func testACapabilitiesChangeLandingAfterASwitchChangesItsDashboardsCopy() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let route = CapabilitiesStore.KeptRoute.servers
        let answers = appState.screenAnswers(profile: "default")
        _ = try await answers.keep(route, false) { ["servers": [["name": "github", "enabled": true]]] }

        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.screenAnswers(profile: "default").kept(route), "The VPS keeps none")
        let rows = answers.kept(route)?["servers"] as? [[String: Any]]
        XCTAssertEqual(rows?.first?["enabled"] as? Bool, true, "The Mac's copy, for a change landing now to change")
        _ = try await answers.keep(route, true) { ["servers": [["name": "github", "enabled": false]]] }
        let kept = appState.offlineChatCacheForTesting.keptAnswer(route, dashboardID: mac, profile: "default")
        XCTAssertEqual((kept?["servers"] as? [[String: Any]])?.first?["enabled"] as? Bool, false)
        XCTAssertNil(appState.screenAnswers(profile: "default").kept(route))
    }

    /// A Voice replies model save outranks a read of the slots asked
    /// before it, which keeps nothing when it answers after the save; the
    /// read the save asks for keeps the slot saved.
    func testAVoiceReplyModelSaveOutranksAnOlderRead() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let fast = VoiceReplyModelSetting(provider: "openrouter", model: "fast/model", reasoningEffort: "none")
        let older = Task { try await appState.loadVoiceReplyModel() }
        try await held.waitForRequests(1)
        let save = Task { await appState.setVoiceReplyModel(fast) }
        try await held.waitForRequests(2)       // the save
        try await held.answer(at: 1)
        let result = await save.value
        XCTAssertEqual(result, .saved)
        try await held.waitForRequests(3)       // the read it asks for
        try await held.answer(["tasks": [["task": "voice_chat", "provider": "auto", "model": ""]]])
        _ = try await older.value
        XCTAssertNil(appState.keptVoiceReplyModel(), "Asked before the save")

        try await held.answer(["tasks": [["task": "voice_chat", "provider": "openrouter", "model": "fast/model", "reasoning_effort": "none"]]])
        for _ in 0..<1_000 where appState.keptVoiceReplyModel() == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appState.keptVoiceReplyModel(), fast, "Asked after it")
    }

    /// Pulse is one per host: its state is kept once per dashboard, from a
    /// read or a change that answers with it (a notification's Quiet for
    /// today too), and What Pulse remembers' list beside it, without what
    /// Pulse forgot; an estimate isn't a state. Settings > Pulse opens on them in any profile, and
    /// another dashboard's opens on nothing.
    func testPulsesStateAndMemoryAreKeptOncePerDashboard() async throws {
        let (appState, held, vps) = heldSwitchFixture()
        let owner = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        let client = appState.pulseClient
        XCTAssertNil(appState.keptPulseState(), "Nothing kept yet")

        let read = Task { try await client.state() }
        try await held.waitForRequests(1)
        try await held.answer(["enabled": true, "memory": true, "memory_tokens": 1200])
        _ = try await read.value
        XCTAssertEqual(appState.keptPulseState()?.enabled, true)
        XCTAssertEqual(appState.keptPulseState()?.memoryTokens, 1200, "A count of tokens is no credential")

        let change = Task { try await client.update(["enabled": false]) }
        try await held.waitForRequests(2)
        try await held.answer(["enabled": false])
        _ = try await change.value
        XCTAssertEqual(appState.keptPulseState()?.enabled, false, "A change answers with the state it made")

        let estimate = Task { try? await client.estimate(days: 30) }
        try await held.waitForRequests(3)
        try await held.answer(["estimate": ["days": 30, "chats": 4, "tokens": 900, "days_needed": 1]])
        _ = await estimate.value
        XCTAssertEqual(appState.keptPulseState()?.enabled, false, "An estimate isn't a state")

        let memory = Task { try await client.memory() }
        try await held.waitForRequests(4)
        try await held.answer(["items": [
            ["id": 1, "text": "Call Ann", "kind": "commitment"], ["id": 2, "text": "Book the flights", "kind": "commitment"],
        ]])
        _ = try await memory.value
        XCTAssertEqual(appState.keptPulseMemory()?.map(\.text), ["Call Ann", "Book the flights"])
        await appState.forgetKeptPulseMemoryItem(id: 1, owner: owner)
        XCTAssertEqual(appState.keptPulseMemory()?.map(\.text), ["Book the flights"], "A forgotten item leaves the kept list")

        // Quiet for today from a Pulse notification is kept as the page's own steps are.
        let here = PulseQuietTarget(dashboardID: appState.activeDashboardID?.uuidString, gatewayID: nil)
        let quiet = Task { await appState.quietPulseForToday(here, switching: false, wait: .zero) }
        try await held.waitForRequests(5)
        try await held.answer(["enabled": false, "quiet_until": 1800000000])
        let quieted = await quiet.value
        XCTAssertTrue(quieted)
        XCTAssertEqual(appState.keptPulseState()?.quietUntil, Date(timeIntervalSince1970: 1800000000))

        appState.setActiveProfileForTesting("work")
        XCTAssertEqual(appState.keptPulseState()?.enabled, false, "Another profile's page opens on it")
        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.keptPulseState(), "Another dashboard's page doesn't")
        XCTAssertNil(appState.keptPulseMemory())
    }

    /// Voice settings keep Hermes' config and speech toolsets for the
    /// dashboard and profile that answered, and Local's fast model without
    /// the speech server's key, never `/api/env`, and open on them next
    /// time, as the agent pages open on the same config; another profile's
    /// or dashboard's page opens on nothing.
    func testVoiceSettingsOpenOnTheirKeptAnswers() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let requester = MockVoiceConfigurationRequester()
        requester.routes = [
            "/api/config": ["stt": ["enabled": true], "tts": ["provider": "edge"]],
            "/api/tools/toolsets/stt/config": ["providers": []],
            "/api/tools/toolsets/tts/config": ["providers": [["name": "Microsoft Edge TTS", "tts_provider": "edge", "status": "ready", "is_active": true]]],
            "/api/env": ["ELEVENLABS_API_KEY": ["is_set": true, "redacted_value": "sk_...wxyz"]],
            SpeechServerSpeechStream.statusPath: [
                "available": true, "model_path": "/api/plugins/conduit_push/local-live/v1", "api_key": "sk-local-1",
                "front_model": ["configured": true, "available": true, "base_url": "http://box:8080/v1", "model": "qwen3-4b"],
            ],
        ]
        let page = HermesVoiceConfigurationService(requester: requester, profile: "default", answers: appState.voiceSettingsAnswers(profile: "default"))
        XCTAssertFalse(page.snapshot.capability.isGatewayConnected, "Nothing kept yet")
        await page.reload()
        _ = await page.speechServerVoiceStatus()

        let next = HermesVoiceConfigurationService(requester: requester, profile: "default", answers: appState.voiceSettingsAnswers(profile: "default"))
        XCTAssertTrue(next.snapshot.capability.supportsSpeech, "Opens on what Hermes said")
        XCTAssertFalse(next.snapshot.environmentLoaded)
        XCTAssertNil(appState.offlineChatCacheForTesting.keptAnswer("/api/env", dashboardID: mac, profile: "default"), "Never kept")
        XCTAssertEqual(appState.keptProfileSettings(keys: ["tts.provider"])?["tts.provider"], .text("edge"), "The agent pages' config")
        XCTAssertEqual(next.lastFrontModel?.model, "qwen3-4b")
        let keptVoice = appState.offlineChatCacheForTesting.keptAnswer(SpeechServerSpeechStream.statusPath, dashboardID: mac, profile: "default")
        XCTAssertNotNil(keptVoice)
        XCTAssertNil(keptVoice?["api_key"], "The speech server's key isn't kept")
        let work = HermesVoiceConfigurationService(requester: requester, profile: "work", answers: appState.voiceSettingsAnswers(profile: "work"))
        XCTAssertFalse(work.snapshot.capability.isGatewayConnected, "Another profile's page")
        await appState.switchDashboard(to: vps.id)
        let vpsPage = HermesVoiceConfigurationService(requester: requester, profile: "default", answers: appState.voiceSettingsAnswers(profile: "default"))
        XCTAssertFalse(vpsPage.snapshot.capability.isGatewayConnected, "Another dashboard's page")
    }

    /// Voice settings' voice reply model opens on the slot Hermes gave
    /// last, and the Voice and Pulse model pickers on the models Usage's
    /// read keeps too; a read that fails keeps the slot, and an answer
    /// without it says this Hermes has none (#1533).
    func testTheVoiceModelSectionsOpenOnTheirKeptAnswers() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        XCTAssertNil(appState.keptVoiceReplyModel(), "Nothing kept yet")
        let setting = VoiceReplyModelSetting(provider: "openrouter", model: "fast/model", reasoningEffort: "none")

        let load = Task { try await appState.loadVoiceReplyModel() }
        try await held.waitForRequests(1)
        try await held.answer(["tasks": [["task": "voice_chat", "provider": "openrouter", "model": "fast/model", "reasoning_effort": "none"]]])
        let answered = try await load.value
        XCTAssertEqual(answered, setting)
        XCTAssertEqual(appState.keptVoiceReplyModel(), setting)

        let failing = Task { try await appState.loadVoiceReplyModel() }
        try await held.waitForRequests(2)
        try await held.answer(["error": "boom"], status: 500)
        do {
            _ = try await failing.value
            XCTFail("A read Hermes didn't answer throws")
        } catch {}
        XCTAssertEqual(appState.keptVoiceReplyModel(), setting, "A read that fails keeps it")

        let withoutSlot = Task { try await appState.loadVoiceReplyModel() }
        try await held.waitForRequests(3)
        try await held.answer(["tasks": [["task": "vision"]]])
        let none = try await withoutSlot.value
        XCTAssertNil(none)
        XCTAssertNil(appState.keptVoiceReplyModel(), "This Hermes has no voice reply slot")
        XCTAssertEqual(held.sent.map(\.path), Array(repeating: AppState.KeptRoute.modelAuxiliary, count: 3))

        appState.offlineChatCacheForTesting.recordAnswer(
            ["providers": [["slug": "openrouter", "name": "OpenRouter", "models": [["id": "fast/model"]]]]],
            route: AppState.KeptRoute.providerQuotas, dashboardID: mac, profile: "default"
        )
        XCTAssertEqual(appState.keptModelProviders().map(\.name), ["openrouter"])
        XCTAssertEqual(appState.keptModelProviders().first?.models.map(\.id), ["fast/model"])
        appState.setActiveProfileForTesting("work")
        XCTAssertTrue(appState.keptModelProviders().isEmpty, "Another profile's models")
    }

    /// A live voice mode's status line on Voice settings opens on what its
    /// last check said, GPT-Live's per billing (the one its check asked
    /// about), for the dashboard and profile that checked; a check from a
    /// dashboard left keeps nothing.
    func testTheLiveVoiceStatusLinesOpenOnTheirLastCheck() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        let grok = LiveVoiceStatusLine(text: "Available (grok-4, via SuperGrok)", isAvailable: true)
        XCTAssertNil(appState.keptLiveVoiceStatus(.grokLive), "Nothing kept yet")
        appState.liveVoiceStatusKeeper(.grokLive)(grok)
        XCTAssertEqual(appState.keptLiveVoiceStatus(.grokLive), grok)
        XCTAssertNil(appState.keptLiveVoiceStatus(.geminiLive), "Another mode's")

        // The billing switched to API while a subscription check was out.
        let keepGPT = appState.gptLiveStatusKeeper()
        appState.setGPTLiveBilling(.api)
        keepGPT(LiveVoiceStatusLine(text: "Available (gpt-realtime)", isAvailable: true), .subscription)
        XCTAssertNil(appState.keptLiveVoiceStatus(.gptLive), "The other billing's")
        appState.setGPTLiveBilling(.subscription)
        XCTAssertEqual(appState.keptLiveVoiceStatus(.gptLive)?.text, "Available (gpt-realtime)")

        appState.setActiveProfileForTesting("work")
        XCTAssertNil(appState.keptLiveVoiceStatus(.grokLive), "Another profile's")
        appState.setActiveProfileForTesting("default")
        let left = appState.liveVoiceStatusKeeper(.grokLive)
        await appState.switchDashboard(to: vps.id)
        left(LiveVoiceStatusLine(text: "Grok Live isn't set up", isAvailable: false))
        XCTAssertNil(appState.keptLiveVoiceStatus(.grokLive), "Another dashboard's page")
    }

    /// A models read that fails keeps no split beside the period's new
    /// numbers: Usage opens on the usage route's own rows, as it showed
    /// them, never on an older split and its cost.
    func testAUsageLoadWhoseModelsReadFailsKeepsNoOlderSplit() async throws {
        let (appState, held, _) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let modelsRoute = UsageReport.route(UsageReport.modelsPath, days: 30)
        appState.offlineChatCacheForTesting.recordAnswer(
            ["models": [["model": "old-model", "input_tokens": 5]]], route: modelsRoute, dashboardID: mac, profile: "default"
        )
        appState.isConnected = true

        let load = Task { try await appState.loadUsageReport(days: 30) }
        try await held.waitForRequests(1)
        try await held.answer(["totals": ["total_input": 1200], "by_model": [["model": "new-model", "input_tokens": 1200]], "period_days": 30])
        try await held.waitForRequests(2)
        try await held.answer(["error": "boom"], status: 500)
        let report = try await load.value

        XCTAssertEqual(held.sent.map(\.path), [UsageReport.usagePath, UsageReport.modelsPath])
        XCTAssertEqual(report.models.map(\.model), ["new-model"])
        XCTAssertEqual(appState.keptUsageReport(days: 30)?.models.map(\.model), ["new-model"], "Opens on what it showed")
    }

    /// Usage opens on each period's numbers as the active profile last read
    /// them, and the quota beside them; another period or profile opens on
    /// its own, or on nothing.
    func testUsageOpensOnThePeriodsKeptNumbers() throws {
        let (appState, _, _) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        let store = appState.offlineChatCacheForTesting
        store.recordAnswer(
            [
                "totals": ["total_input": 1200, "total_output": 300, "total_sessions": 2],
                "daily": [["day": "2026-10-30", "input_tokens": 1000, "output_tokens": 200]],
                "period_days": 30,
            ],
            route: UsageReport.route(UsageReport.usagePath, days: 30), dashboardID: mac, profile: "default"
        )
        store.recordAnswer(
            ["providers": [["slug": "openai", "name": "OpenAI", "usage": ["windows": [["label": "5h", "used_percent": 40]]]]]],
            route: AppState.KeptRoute.providerQuotas, dashboardID: mac, profile: "default"
        )

        let report = try XCTUnwrap(appState.keptUsageReport(days: 30))
        XCTAssertEqual(report.totals.input, 1200)
        XCTAssertEqual(report.daily.first?.usage.input, 1000, "A day's token counts are numbers, kept")
        XCTAssertNil(appState.keptUsageReport(days: 7), "Another period")
        XCTAssertEqual(appState.keptProviderQuotas()?.map(\.slug), ["openai"])
        appState.setActiveProfileForTesting("work")
        XCTAssertNil(appState.keptUsageReport(days: 30), "Another profile")
        XCTAssertNil(appState.keptProviderQuotas())
    }

    /// While the ring's read waits for the chat on screen to be read back,
    /// the kept quota stands in, never counted as asked (#4820 review).
    func testTheKeptDotShowsWhileTheRingsReadWaits() async throws {
        let (appState, _, _) = heldSwitchFixture()
        let mac = try XCTUnwrap(appState.activeDashboardID)
        appState.offlineChatCacheForTesting.recordAnswer(
            ["providers": [["slug": "openai", "name": "OpenAI", "usage": ["windows": [["label": "5h", "used_percent": 40]]]]]],
            route: AppState.KeptRoute.providerQuotas, dashboardID: mac, profile: "default"
        )
        appState.isConnected = true
        appState.turnState = .reconnecting
        let owner = PlanLimitsOwner(dashboardID: mac, profile: "default")

        let read = Task { await appState.refreshPlanLimits(maxAge: AppState.planLimitsRingMaxAge, afterChatOnScreen: true) }
        for _ in 0..<40 where appState.planLimits[owner] == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual((appState.planLimits[owner]?.quotas ?? []).map(\.slug), ["openai"], "the kept quota shows while it waits")
        XCTAssertEqual(appState.planLimits[owner]?.askedAt, .distantPast, "not counted as asked")

        // Once the chat is read back, the read goes (its answer is held, so
        // the test doesn't wait for it).
        appState.turnState = .idle
        for _ in 0..<40 where appState.planLimits[owner]?.askedAt == .distantPast {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(appState.planLimits[owner]?.askedAt ?? .distantPast, .distantPast, "asked once the chat was read back")
        XCTAssertEqual((appState.planLimits[owner]?.quotas ?? []).map(\.slug), ["openai"], "the kept quota stays up while asked")
        read.cancel()
    }

    /// A chat opened in place from another combined dashboard shows its own
    /// dashboard's kept quota while the ring's read waits (#4820 review).
    func testAFarChatsKeptDotShowsWhileTheRingsReadWaits() async throws {
        let (appState, _, vps) = heldSwitchFixture()
        appState.offlineChatCacheForTesting.recordAnswer(
            ["providers": [[
                "slug": "anthropic", "name": "Anthropic", "usage": ["windows": [["label": "5h", "used_percent": 90]]],
                "capabilities": ["opus": ["reasoning_efforts": ["none", "high"]]],
            ] as [String: Any]]],
            route: AppState.KeptRoute.providerQuotas, dashboardID: vps.id, profile: "work"
        )
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "work")
        appState.isConnected = true
        appState.turnState = .reconnecting
        let far = PlanLimitsOwner(dashboardID: vps.id, profile: "work")

        let read = Task { await appState.refreshPlanLimits(maxAge: AppState.planLimitsRingMaxAge, afterChatOnScreen: true) }
        for _ in 0..<40 where appState.planLimits[far] == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual((appState.planLimits[far]?.quotas ?? []).map(\.slug), ["anthropic"], "the far chat's kept quota shows while it waits")
        XCTAssertEqual(appState.planLimits[far]?.askedAt, .distantPast, "not counted as asked")
        XCTAssertEqual(
            appState.reasoningLevels(dashboardID: vps.id, profile: "work", provider: "anthropic", model: "opus"),
            [.off, .high], "so do the reasoning levels its models take"
        )
        XCTAssertNil(appState.planLimits[PlanLimitsOwner(dashboardID: appState.activeDashboardID, profile: appState.activeProfile)], "the dashboard on screen's kept quota isn't put up for it")

        appState.turnState = .idle
        read.cancel()
        appState.farChat = nil
    }
}

// MARK: - The Bots list opens on its last answer (#1533)

extension AppStateMultiDashboardTests {
    private func rosterAppState(
        _ registry: SavedDashboardRegistry,
        roster: @escaping @MainActor () throws -> BotRosterSnapshot = { BotRosterSnapshot(bots: [], supportsBotProtocol: true) },
        groups: GroupChatLifecycleOperations = .live,
        cache: OfflineChatCacheStore? = nil
    ) -> AppState {
        AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: ChatResumeLifecycleOperations(botRoster: { _ in try roster() }),
            groupChatOperations: groups,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            offlineChatCache: cache,
            profileAppearanceStore: makeAppearanceStore()
        )
    }

    /// Issue 3010: removing a Hermes Desktop group writes the selected
    /// room's identity (here only in its `id:` key, the room re-keyed by
    /// name since), and a switch before the write returns leaves the other
    /// dashboard's list alone, even a room there with the same id.
    func testRemovingADesktopGroupWritesItsIdentityAndLeavesAnotherDashboardsList() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        var rosterFails = false
        let appState = rosterAppState(registry, roster: {
            if rosterFails { throw URLError(.notConnectedToInternet) }
            return BotRosterSnapshot(bots: [], supportsBotProtocol: true)
        })
        connectRoster(appState, to: mac)
        defer { appState.isConnected = false }
        let council = DesktopGroupChat(key: "id:r9", name: "Council", members: [], messages: [], omitted: 0)
        appState.desktopGroupChats = [council]
        let snapshot = AnyCodable.from([
            "version": 3,
            "rooms": ["name:Council": ["name": "Council", "roomId": "r9", "revision": 4, "log": [], "members": []]],
        ] as [String: Any])
        var written: [[String: Any]] = []
        var release: CheckedContinuation<Void, Never>?
        appState.desktopGroupProjectionForTesting = DesktopGroupProjectionAccess(
            read: { (snapshot, 4) },
            write: { envelope, revision in
                XCTAssertEqual(revision, 4)
                written.append(envelope)
                await withCheckedContinuation { release = $0 }
                return .object(["applied": .object(["ui_meta": .bool(true)])])
            }
        )
        let removal = Task { await appState.removeDesktopGroupChat(council) }
        try await waitUntil { release != nil }
        let envelope = try XCTUnwrap(written.first)
        XCTAssertEqual((envelope["deleted"] as? [String: Any])?["id:r9"] as? Double, 4, "the followed id")
        XCTAssertNil((envelope["rooms"] as? [String: Any])?["name:Council"], "the room left the projection")
        XCTAssertTrue(DesktopGroupChatDecoder.decode(snapshot: AnyCodable.from(envelope)).isEmpty)

        // Switched to the VPS before the write returns; its roster read
        // fails, so only the removal could touch its list.
        appState.savedDashboardRegistry.activeDashboardID = vps.id
        let vpsCouncil = DesktopGroupChat(key: "id:r9", name: "Council", members: [], messages: [], omitted: 0)
        appState.desktopGroupChats = [vpsCouncil]
        rosterFails = true
        release?.resume()
        let failure = await removal.value
        XCTAssertNil(failure)
        XCTAssertEqual(appState.desktopGroupChats, [vpsCouncil], "the other dashboard keeps its groups")
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Connected to the dashboard, its requests held for the test.
    @discardableResult
    private func connectRoster(_ appState: AppState, to dashboard: SavedDashboard) -> HeldDashboardRequests {
        let held = HeldDashboardRequests(baseURL: dashboard.normalizedURL, dashboardID: dashboard.id)
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        addTeardownBlock { @MainActor in held.releaseAll() }
        appState.client = HermesClient(connection: HermesConnection(baseUrl: dashboard.normalizedURL, ticket: "ticket"), profile: "default")
        appState.isConnected = true
        return held
    }

    private func rosterBot(_ name: String, title: String? = nil, hasAvatar: Bool = false) -> BotProfile {
        var bot = BotProfile(
            name: name, botTitle: title, displayName: name, profileDescription: "", model: nil, provider: nil,
            hasAvatar: hasAvatar, isPinned: false, isHiddenByMeta: false, appearanceColor: "#3366ff",
            canonicalSession: BotCanonicalSession(id: "stored-\(name)", resolvedID: nil, lastActive: 1_800_000_000, preview: "Done"),
            lastActive: nil
        )
        bot.botMeta = ["title": .string(title ?? name), "sections": .array([.object(["key": .string("work")])])]
        bot.botMetaRevision = 7
        return bot
    }

    private func hostedRoom(_ id: String, _ name: String) -> GroupRoom {
        GroupRoom(
            roomID: id, name: name,
            members: [GroupMember(memberID: "atlas", profile: "atlas", handle: "atlas", displayName: "Atlas", target: nil, extra: [:])],
            authorityGatewayID: "gw-a", authorityEpoch: 1, revision: 1,
            createdAt: 1_800_000_000, updatedAt: 1_800_000_000, disbandedAt: nil, latestSeq: 4
        )
    }

    /// The Bots list opens on the bots and Desktop's groups Hermes listed
    /// last time on this dashboard, with the bots' pictures the phone keeps
    /// and without their ui_meta, until Hermes answers. Nothing writes a
    /// kept bot, a read that fails keeps them up, and Hermes' answer takes
    /// their place; another dashboard opens on nothing.
    func testTheBotsListOpensOnTheRosterHermesGaveLastTime() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let desk = DesktopGroupChat(key: "id:room-9", name: "Desk", members: [.init(name: "Atlas", handle: "atlas")], messages: [], omitted: 0)
        var answer: () throws -> BotRosterSnapshot = {
            BotRosterSnapshot(
                bots: [self.rosterBot("default"), self.rosterBot("atlas", title: "Atlas", hasAvatar: true)],
                supportsBotProtocol: true, desktopGroups: [desk]
            )
        }
        let first = rosterAppState(registry, roster: { try answer() })
        XCTAssertTrue(first.shownBotRoster.isEmpty, "Nothing kept yet")
        connectRoster(first, to: mac)
        await first.refreshBotRoster()
        XCTAssertEqual(first.shownBotRoster, first.botRoster, "Hermes' answer")
        let kept = try XCTUnwrap(first.offlineChatCacheForTesting.keptAnswer(
            AppState.KeptRoute.botRoster, dashboardID: mac.id, profile: AppState.KeptRoute.everyProfile
        ))
        let keptBots = try XCTUnwrap(kept["bots"] as? [[String: Any]])
        XCTAssertEqual(keptBots.count, 2)
        XCTAssertTrue(keptBots.allSatisfy { $0["botMeta"] == nil && $0["botMetaRevision"] == nil }, "A write takes Hermes' own ui_meta")
        XCTAssertEqual((kept["desktopGroups"] as? [[String: Any]])?.first?["identity"] as? String, "id:room-9", "Not left out as a key")

        // The next launch opens on them.
        let next = rosterAppState(registry, roster: { try answer() }, cache: first.offlineChatCacheForTesting)
        // A chat's teammate note names its bot from what this sends: the
        // kept bots on subscribing, before Hermes answers, and Hermes' own
        // once its answer has landed.
        var named: [[String]] = []
        let keptNamed = expectation(description: "the kept bots")
        let hermesNamed = expectation(description: "Hermes' bots")
        hermesNamed.assertForOverFulfill = false
        let rosterChanges = next.shownBotRosterChanged.sink { _ in
            named.append(next.shownBotRoster.map(\.displayLabel))
            if named.count == 1 { keptNamed.fulfill() }
            if named.last == ["Atlas Prime"] { hermesNamed.fulfill() }
        }
        defer { rosterChanges.cancel() }
        await fulfillment(of: [keptNamed], timeout: 5)
        XCTAssertEqual(named.first?.first, "Atlas", "Not the empty roster Hermes hasn't answered yet")
        XCTAssertEqual(next.shownBotRoster.map(\.name), ["atlas", "default"])
        XCTAssertTrue(next.shownBotRoster.allSatisfy(\.isKeptCopy))
        XCTAssertTrue(next.botRoster.isEmpty, "Hermes hasn't answered")
        XCTAssertEqual(next.shownBotRoster.first { $0.name == "default" }?.displayLabel, next.profileDisplayName("default"))
        XCTAssertEqual(next.shownDesktopGroupChats, [desk])
        let atlas = try XCTUnwrap(next.shownBotRoster.first { $0.name == "atlas" })
        XCTAssertEqual(atlas.canonicalSessionID, "stored-atlas", "Its row opens its Bot Chat")
        XCTAssertNil(next.botAvatarImage(for: atlas))
        try next.saveProfileAvatarOnDevice(photoData(), for: "atlas")
        XCTAssertNotNil(next.botAvatarImage(for: atlas), "The picture the phone keeps for its profile")
        XCTAssertFalse(next.canDeleteBot(atlas), "Nothing writes a kept bot")

        // Its Bot Chat, its tag and its spoken name work before Hermes
        // answers.
        next.noteBotChatSessionForTesting("stored-atlas", profile: "atlas")
        next.activeSessionId = "stored-atlas"
        XCTAssertEqual(next.conversationAgentIdentity.botFace?.name, "atlas", "Its Bot Chat opens with its face")
        XCTAssertNotNil(next.conversationAgentIdentity.botFace?.image)
        XCTAssertNotNil(next.profileGlowTint("atlas"), "and its color")
        next.activeSessionId = nil
        XCTAssertEqual(next.composerMentionCandidates.map(\.title), ["Atlas"], "The @ list and Mention a Bot")
        XCTAssertEqual(next.voiceJobProfileTarget(named: "Atlas"), .other("atlas"), "A spoken job reaches it")
        XCTAssertTrue(next.watchJobProfileNames().contains { $0.profile == "atlas" }, "and a Watch call's")

        connectRoster(next, to: mac)
        let refused = await next.setBotPinned(atlas, pinned: true)
        XCTAssertEqual(refused, AppLocalization.string("Connect to Hermes to manage bots."), "A kept bot has no ui_meta to send back")
        answer = { throw RpcError(code: 5000, message: "state.db is locked") }
        await next.refreshBotRoster()
        XCTAssertEqual(next.botModePhase, .failed(message: AppLocalization.string("Could not refresh bots.")))
        XCTAssertEqual(next.shownBotRoster.map(\.name), ["atlas", "default"], "A read that fails keeps them up")

        answer = { BotRosterSnapshot(bots: [self.rosterBot("atlas", title: "Atlas Prime")], supportsBotProtocol: true) }
        await next.refreshBotRoster()
        XCTAssertEqual(next.shownBotRoster.map(\.displayLabel), ["Atlas Prime"], "Hermes' answer takes their place")
        XCTAssertFalse(next.shownBotRoster.contains(where: \.isKeptCopy))
        XCTAssertTrue(next.shownDesktopGroupChats.isEmpty)
        await fulfillment(of: [hermesNamed], timeout: 5)

        let elsewhere = rosterAppState(
            SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps]),
            cache: first.offlineChatCacheForTesting
        )
        XCTAssertTrue(elsewhere.shownBotRoster.isEmpty, "Another dashboard's list")
    }

    /// Desktop's group pictures ride in the kept roster up to the rooms'
    /// picture budget, so large ones never cost the bots their kept copy.
    func testTheKeptRosterCapsDesktopGroupPictures() {
        let picture = Data(count: GroupRoomPictures.keptBytes - 10)
        let groups = ["a", "b"].map {
            DesktopGroupChat(key: "id:\($0)", name: $0, members: [], messages: [], omitted: 0, roomID: $0, imageData: picture)
        }
        let kept = KeptBotRoster(bots: [rosterBot("atlas")], desktopGroups: groups).cappingPictures()
        XCTAssertEqual(kept.desktopGroups.map(\.name), ["a", "b"], "Every group stays")
        XCTAssertEqual(kept.desktopGroups.map { $0.imageData != nil }, [true, false], "The picture over the budget doesn't")
        XCTAssertEqual(kept.bots.map(\.name), ["atlas"])
    }

    /// Edit Bot opens on the bot's details as Hermes gave them last time,
    /// New Bot on its Start From profile's lists and the MCP page on its
    /// catalog and sign-ins, each kept in that profile's answers. A read
    /// that fails keeps them, and a write Hermes took is what they open on
    /// next, never the answer of a read asked before it.
    func testTheBotEditorOpensOnWhatHermesGaveLastTime() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac])
        let atlas = rosterBot("atlas", title: "Atlas")
        let details = BotProfileDetails(
            description: "Research", soul: "You are Atlas.", provider: "openrouter", model: "kimi-k2",
            capabilities: BotCapabilities(
                skills: [BotCapability(name: "1password", description: "Vault", enabled: true)],
                toolsets: [BotCapability(name: "web", label: "Web", toolCount: 3, enabled: true)],
                mcpServers: [BotCapability(name: "github_token", enabled: false)]
            )
        )
        let setup = BotMcpSetupSnapshot(
            catalog: [BotMcpCatalogEntry(name: "linear", description: "Issues", requires: ["LINEAR_API_KEY"], installed: false)],
            servers: ["github_token": BotMcpServerSummary(name: "github_token", auth: "oauth", oauthTokensPresent: false)]
        )
        let hermes = BotEditorHermes(details: details, setup: setup)
        var operations = ChatResumeLifecycleOperations()
        operations.describeBotProfile = { _, profile in try await hermes.describe(profile) }
        operations.botMcpCatalog = { _, _ in try hermes.mcpCatalog() }
        operations.botMcpServers = { _, _ in try hermes.mcpServers() }
        operations.configureBotSections = { _, _, sections in hermes.configure(sections) }
        func editorAppState(cache: OfflineChatCacheStore? = nil) -> AppState {
            AppState(
                defaults: defaults,
                loadSavedConnection: false,
                dashboardRegistry: registry,
                clearSessionPresentationCache: {},
                chatResumeLifecycleOperations: operations,
                groupChatOperations: .live,
                sessionPresentationCache: SessionPresentationCache(defaults: defaults),
                offlineChatCache: cache,
                profileAppearanceStore: makeAppearanceStore()
            )
        }

        let first = editorAppState()
        connectRoster(first, to: mac)
        XCTAssertNil(first.keptBotDetails(atlas), "Nothing kept yet")
        let loaded = await first.loadBotDetails(atlas)
        XCTAssertEqual(loaded, details)
        _ = await first.loadBotCapabilities(startingFrom: BotCreateRequest.mainProfile)
        _ = await first.loadBotMcpSetup(profile: "atlas")
        XCTAssertEqual(hermes.asked, ["atlas", "default"])
        let keptSetup = try XCTUnwrap(first.offlineChatCacheForTesting.keptAnswer(
            AppState.KeptRoute.botMcpSetup, dashboardID: mac.id, profile: "atlas"
        ))
        let keptServers = try XCTUnwrap(keptSetup["servers"] as? [[String: Any]], "A list, not keyed by a name shaped like a credential's")
        XCTAssertEqual(keptServers.first?["sign_in"] as? String, "oauth", "How it signs in, which `auth` would have lost")

        // The next launch opens on them before Hermes is asked.
        let next = editorAppState(cache: first.offlineChatCacheForTesting)
        XCTAssertEqual(next.keptBotDetails(atlas), details, "A skill's and a server's names that look like credentials' stay")
        XCTAssertEqual(next.keptBotCapabilities(startingFrom: BotCreateRequest.mainProfile), details.capabilities)
        XCTAssertNil(next.keptBotCapabilities(startingFrom: "nova"), "Each profile keeps its own")
        XCTAssertEqual(next.keptBotMcpSetup(profile: "atlas"), setup)
        XCTAssertEqual(next.keptBotMcpSetup(profile: "atlas")?.servers["github_token"]?.needsSignIn, true)
        XCTAssertEqual(hermes.asked.count, 2)

        // A read that fails keeps them.
        connectRoster(next, to: mac)
        hermes.fails = true
        let failedDetails = await next.loadBotDetails(atlas)
        let failedSetup = await next.loadBotMcpSetup(profile: "atlas")
        XCTAssertNil(failedDetails)
        XCTAssertNil(failedSetup)
        XCTAssertEqual(next.keptBotDetails(atlas), details)
        XCTAssertEqual(next.keptBotMcpSetup(profile: "atlas"), setup)

        // So does a servers list that fails alone: the page gets Hermes'
        // catalog with the sign-ins kept last time, and nothing is kept.
        hermes.fails = false
        hermes.serversFail = true
        hermes.catalog = [BotMcpCatalogEntry(name: "notion", description: "Docs", requires: [], installed: false)]
        let partly = await next.loadBotMcpSetup(profile: "atlas")
        XCTAssertEqual(partly?.catalog, hermes.catalog)
        XCTAssertEqual(partly?.servers, setup.servers, "The sign-ins kept last time, not none")
        XCTAssertEqual(next.keptBotMcpSetup(profile: "atlas"), setup, "Nothing kept from a read whose servers failed")
        hermes.serversFail = false
        hermes.catalog = setup.catalog

        // A write Hermes took is kept over a read asked before it: here a
        // SOUL and the MCP section of a save whose other sections failed.
        hermes.fails = false
        hermes.holds = true
        let older = Task { await next.loadBotDetails(atlas) }
        let deadline = Date().addingTimeInterval(10)
        while !hermes.isHolding, Date() < deadline { await Task.yield() }
        XCTAssertTrue(hermes.isHolding, "The read is out")
        let owner = try XCTUnwrap(next.currentDashboardRuntimeOwner())
        let edited = BotCapabilities(
            toolsets: [BotCapability(name: "web", label: "Web", toolCount: 3, enabled: false)],
            mcpServers: [BotCapability(name: "github_token", enabled: true)]
        )
        next.keepWrittenChange(BotProfileDetails.self, AppState.KeptRoute.botDetails, profile: "atlas", on: owner) {
            $0.soul = "You are Atlas Prime."
            $0.capabilities = $0.capabilities.taking(["mcp_servers"], from: edited)
        }
        hermes.release()
        _ = await older.value
        let written = try XCTUnwrap(next.keptBotDetails(atlas))
        XCTAssertEqual(written.soul, "You are Atlas Prime.", "Not the answer of the read asked before it")
        XCTAssertEqual(written.capabilities.mcpServers, edited.mcpServers)
        XCTAssertEqual(written.capabilities.toolsets, details.capabilities.toolsets, "A section Hermes didn't take stays")
        XCTAssertEqual(written.capabilities.skills, details.capabilities.skills)

        // With nothing kept, a write makes nothing up.
        next.keepWrittenChange(BotMcpSetupSnapshot.self, AppState.KeptRoute.botMcpSetup, profile: "nova", on: owner) {
            $0.catalog = []
        }
        XCTAssertNil(next.keptBotMcpSetup(profile: "nova"))

        // A sign-in Hermes took, from Edit Bot or the Connectors page,
        // opens the MCP page signed in.
        XCTAssertEqual(next.keptBotMcpSetup(profile: "atlas")?.servers["github_token"]?.needsSignIn, true)
        next.keepMcpSignedIn(profile: "atlas", name: "github_token", on: owner)
        XCTAssertEqual(next.keptBotMcpSetup(profile: "atlas")?.servers["github_token"]?.needsSignIn, false)

        // A save whose tools section Hermes turned down keeps the MCP
        // section it took, and the tools as they were.
        hermes.applied = ["toolsets": false, "mcp_servers": true]
        var draft = BotEditorDraft(name: "Atlas", description: written.description, soul: written.soul, color: atlas.appearanceColor)
        draft.capabilities = BotCapabilities(
            skills: written.capabilities.skills,
            toolsets: [BotCapability(name: "web", label: "Web", toolCount: 3, enabled: false)],
            mcpServers: [BotCapability(name: "github_token", enabled: false)]
        )
        _ = await next.updateBot(atlas, draft: draft, loadedDetails: written)
        XCTAssertEqual(hermes.configured, [["enabled_mcp_servers", "enabled_toolsets"]], "One write, both sections in it")
        let saved = try XCTUnwrap(next.keptBotDetails(atlas))
        XCTAssertEqual(saved.capabilities.mcpServers, draft.capabilities?.mcpServers)
        XCTAssertEqual(saved.capabilities.toolsets, written.capabilities.toolsets, "The section Hermes turned down stays")
        XCTAssertEqual(saved.soul, written.soul)
    }

    /// Settings > Edit profile > Personality reads and keeps the profile's
    /// SOUL as Edit Bot does, so both open on the same copy; a save writes
    /// the SOUL alone and is what both open on next, and one Hermes turns
    /// down says so and keeps the SOUL it had.
    func testEditProfileSavesTheSoulEditBotShows() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac])
        let details = BotProfileDetails(
            description: "", soul: "You are Hermes.", provider: "openrouter", model: "kimi-k2",
            capabilities: BotCapabilities()
        )
        let hermes = BotEditorHermes(details: details, setup: BotMcpSetupSnapshot(catalog: [], servers: [:]))
        var operations = ChatResumeLifecycleOperations()
        operations.describeBotProfile = { _, profile in try await hermes.describe(profile) }
        operations.configureBotSections = { _, _, sections in hermes.configure(sections) }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            groupChatOperations: .live,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: makeAppearanceStore()
        )
        connectRoster(appState, to: mac)

        XCTAssertNil(appState.keptProfileSoul("default"), "Nothing kept yet")
        let loaded = await appState.loadProfileSoul("default")
        XCTAssertEqual(loaded, "You are Hermes.")
        XCTAssertEqual(hermes.asked, ["default"])
        XCTAssertEqual(appState.keptBotDetails(rosterBot("default"))?.soul, "You are Hermes.", "Edit Bot opens on the same copy")

        hermes.applied = ["soul": true]
        let saved = await appState.saveProfileSoul("You are Hermes, briefly.", profile: "default")
        XCTAssertNil(saved)
        XCTAssertEqual(hermes.configured, [["soul"]], "Only the SOUL is written")
        XCTAssertEqual(appState.keptProfileSoul("default"), "You are Hermes, briefly.")
        XCTAssertEqual(appState.keptBotDetails(rosterBot("default"))?.soul, "You are Hermes, briefly.")

        hermes.applied = ["soul": false]
        let refused = await appState.saveProfileSoul("Something else.", profile: "default")
        XCTAssertEqual(refused, AppLocalization.string("The personality was not saved."))
        XCTAssertEqual(appState.keptProfileSoul("default"), "You are Hermes, briefly.", "A refused save keeps nothing")

        appState.isConnected = false
        let offline = await appState.saveProfileSoul("Offline.", profile: "default")
        XCTAssertEqual(offline, AppLocalization.string("Connect to Hermes to change the personality."))
        XCTAssertEqual(hermes.configured.count, 2, "Offline writes nothing")
    }

    /// A read whose answer is the same as what's kept writes nothing, but
    /// its turn still counts: an older read landing after it with another
    /// answer doesn't put that one back (issue 2152, #2159 review).
    func testAnUnchangedKeptReadStillCountsItsTurn() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac])
        let appState = rosterAppState(registry)
        connectRoster(appState, to: mac)
        let owner = try XCTUnwrap(appState.currentDashboardRuntimeOwner())
        let route = "test.unchangedKeptRead"
        let profile = AppState.KeptRoute.everyProfile
        let kept = KeptNamesForTest(names: ["a"])
        _ = try await appState.keepingRead(as: route, profile: profile, owner: owner) { kept }
        let keptTurn = appState.keptAnswerTurn(route, profile: profile)
        XCTAssertEqual(appState.keptRead(KeptNamesForTest.self, route, profile: profile), kept)

        // An older read is asked and waits; a newer one answers what's kept.
        let gate = KeptReadGate()
        let older = Task { @MainActor in
            try await appState.keepingRead(as: route, profile: profile, owner: owner) { () async throws -> KeptNamesForTest in
                gate.asked = true
                while !gate.mayAnswer { try await Task.sleep(for: .milliseconds(10)) }
                return KeptNamesForTest(names: ["old"])
            }
        }
        for _ in 0..<1_000 where !gate.asked { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(gate.asked)
        var compared = 0
        let newer = try await appState.keepingRead(
            as: route, profile: profile, owner: owner,
            unchanged: { compared += 1; return $0 == kept }
        ) { kept }
        XCTAssertEqual(newer, kept)
        XCTAssertEqual(compared, 1)
        XCTAssertGreaterThan(appState.keptAnswerTurn(route, profile: profile), keptTurn, "its turn counts")
        XCTAssertEqual(appState.keptRead(KeptNamesForTest.self, route, profile: profile), kept)

        gate.mayAnswer = true
        let olderAnswer = try await older.value
        XCTAssertEqual(olderAnswer, KeptNamesForTest(names: ["old"]), "the older read still answers its caller")
        XCTAssertEqual(appState.keptRead(KeptNamesForTest.self, route, profile: profile), kept,
                       "but isn't kept over the newer one")
    }

    /// Hosted rooms and their pictures open as Hermes and the host listed
    /// them last time on this dashboard, until `groups.list` answers; the
    /// kept pictures then carry over, so only one whose revision moved is
    /// fetched again, and the list takes the kept one's place. A kept room
    /// tapped first asks Hermes, and one it no longer lists doesn't open.
    func testTheBotsListOpensOnTheHostedRoomsListedLastTime() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac])
        let picture = photoData()
        var listed = [hostedRoom("room-1", "Planning"), hostedRoom("room-2", "Launch")]
        let groups = GroupChatLifecycleOperations(
            capabilities: { _ in
                GroupCapabilities(
                    protocolVersion: 2, driverReady: true, authorityGatewayID: "gw-a", features: [],
                    methods: ["groups.list", "groups.create", "groups.state", "groups.send", "groups.log", "groups.disband", "groups.stop"],
                    maxLogLimit: 500
                )
            },
            list: { _ in (listed, nil) }
        )
        let plugin = NotifierPluginStatus.State.reported(version: "0.122.2", capabilities: [GroupRoomPictures.capability])
        let first = rosterAppState(registry, groups: groups)
        first.setNotifierPluginStateForTesting(plugin)
        XCTAssertTrue(first.shownGroupRooms.isEmpty, "Nothing kept yet")
        let held = connectRoster(first, to: mac)
        let refresh = Task { await first.refreshGroupChatSupport() }
        try await held.waitForRequests(1)       // the pictures' revisions
        try await held.answer(["ok": true, "revisions": ["room-1": "r1"]])
        try await held.waitForRequests(2)       // room-1's picture
        try await held.answer(["ok": true, "rev": "r1", "data_base64": picture.base64EncodedString()])
        await refresh.value
        XCTAssertEqual(first.shownGroupRooms.map(\.roomID), ["room-1", "room-2"])

        // The next launch opens on them, picture and all.
        let next = rosterAppState(registry, groups: groups, cache: first.offlineChatCacheForTesting)
        next.setNotifierPluginStateForTesting(plugin)
        XCTAssertEqual(next.shownGroupRooms.map(\.name), ["Planning", "Launch"])
        XCTAssertNotNil(next.groupRoomPicture(roomID: "room-1"))
        XCTAssertNil(next.groupRoomPicture(roomID: "room-2"))

        listed = [hostedRoom("room-1", "Planning")]
        let nextHeld = connectRoster(next, to: mac)
        let launch = try XCTUnwrap(next.shownGroupRooms.first { $0.roomID == "room-2" })
        let tap = Task { await next.openGroupRoom(launch) }
        try await nextHeld.waitForRequests(1)
        try await nextHeld.answer(["ok": true, "revisions": ["room-1": "r1"]])
        await tap.value
        XCTAssertEqual(next.errorMessage, AppLocalization.string("That chat is no longer available."), "Hermes no longer lists it")
        XCTAssertNil(next.activeRoomSurface)
        XCTAssertEqual(nextHeld.sent.map(\.path), [GroupRoomPictures.listPath], "An unchanged picture isn't fetched again")
        XCTAssertEqual(next.groupRoomPictureData["room-1"], picture)
        XCTAssertEqual(next.shownGroupRooms.map(\.roomID), ["room-1"], "The list takes the kept one's place")

        // A Hermes that no longer hosts rooms: trying again wouldn't open it.
        let roomless = GroupChatLifecycleOperations(
            capabilities: { _ in
                GroupCapabilities(
                    protocolVersion: 2, driverReady: true, authorityGatewayID: "gw-a", features: [],
                    methods: [], maxLogLimit: 500
                )
            },
            list: { _ in (listed, nil) }
        )
        let later = rosterAppState(registry, groups: roomless, cache: next.offlineChatCacheForTesting)
        later.setNotifierPluginStateForTesting(plugin)
        connectRoster(later, to: mac)
        let planning = try XCTUnwrap(later.shownGroupRooms.first { $0.roomID == "room-1" })
        await later.openGroupRoom(planning)
        XCTAssertEqual(later.errorMessage, AppLocalization.string("That chat is no longer available."), "Not \"Try again\"")
        XCTAssertNil(later.activeRoomSurface)

        // A list that fails: the room may still be there, so try again.
        let failing = GroupChatLifecycleOperations(
            capabilities: { _ in
                GroupCapabilities(
                    protocolVersion: 2, driverReady: true, authorityGatewayID: "gw-a", features: [],
                    methods: ["groups.list", "groups.create", "groups.state", "groups.send", "groups.log", "groups.disband", "groups.stop"],
                    maxLogLimit: 500
                )
            },
            list: { _ in throw URLError(.timedOut) }
        )
        let unlisted = rosterAppState(registry, groups: failing, cache: next.offlineChatCacheForTesting)
        connectRoster(unlisted, to: mac)
        let kept = try XCTUnwrap(unlisted.shownGroupRooms.first { $0.roomID == "room-1" })
        await unlisted.openGroupRoom(kept)
        XCTAssertEqual(unlisted.errorMessage, AppLocalization.string("Couldn't open that chat. Try again."))
        XCTAssertNil(unlisted.activeRoomSurface)
        XCTAssertEqual(unlisted.shownGroupRooms.map(\.roomID), ["room-1"], "The kept rooms stay up")
    }
}

// MARK: - Capabilities opens on its last answer (#1533)

extension AppStateMultiDashboardTests {
    /// Capabilities' installed skills and toolsets open as Hermes gave them
    /// last time on this dashboard and profile, until it answers. A read
    /// asked before a switch was flipped neither shows nor stays kept over
    /// it; a switch flipped on Hermes' rows is kept in them with no read
    /// again, and one flipped on kept rows reads them again, since the read
    /// on its way no longer commits. Another dashboard opens on nothing.
    func testCapabilitiesOpenOnTheSkillsAndToolsetsHermesGaveLastTime() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let skills: [[String: Any]] = [
            ["name": "pdf", "category": "docs", "enabled": true],
            ["name": "sql", "category": "data", "enabled": false],
        ]
        let sqlOn: [[String: Any]] = [
            ["name": "pdf", "category": "docs", "enabled": true],
            ["name": "sql", "category": "data", "enabled": true],
        ]
        let toolsets: [[String: Any]] = [["name": "web", "label": "Web", "enabled": true]]
        let first = rosterAppState(registry)
        first.showKeptCapabilities()
        XCTAssertNil(first.capabilitiesOwner, "Nothing kept yet")
        let held = connectRoster(first, to: mac)
        let load = Task { await first.loadCapabilities() }
        try await answerCapabilityLists(held, after: 0, skills: skills, toolsets: toolsets)
        _ = await load.value
        XCTAssertEqual(first.skills.map(\.name), ["sql", "pdf"])
        XCTAssertFalse(first.capabilitiesAreKept)
        let cache = first.offlineChatCacheForTesting
        XCTAssertNotNil(cache.keptAnswer(AppState.KeptRoute.toolsets, dashboardID: mac.id, profile: "default"))

        let older = Task { await first.loadCapabilities() }
        try await held.waitForRequests(4)
        let flip = Task { await first.toggleSkill(name: "sql", enabled: true) }
        try await held.waitForRequests(5)
        try await held.answer(["ok": true], at: 2)
        await flip.value
        try await answerCapabilityLists(held, after: 2, skills: skills, toolsets: toolsets)
        _ = await older.value
        XCTAssertEqual(held.sent.count, 5, "Hermes' rows aren't read again for a switch")
        XCTAssertEqual(first.skills.first { $0.name == "sql" }?.enabled, true, "Asked before the switch")
        let keptSkills = cache.keptAnswer(AppState.KeptRoute.skills, dashboardID: mac.id, profile: "default")?["_array"] as? [[String: Any]]
        XCTAssertEqual(keptSkills?.first { $0["name"] as? String == "sql" }?["enabled"] as? Bool, true, "and not kept over it")

        // The next launch opens on them, the switch included.
        let next = rosterAppState(registry, cache: cache)
        let nextHeld = connectRoster(next, to: mac)
        next.showKeptCapabilities()
        XCTAssertTrue(next.capabilitiesAreKept)
        XCTAssertTrue(next.capabilitiesAreCurrent)
        XCTAssertEqual(next.skills.map(\.name), ["sql", "pdf"])
        XCTAssertEqual(next.skills.first?.enabled, true)
        XCTAssertEqual(next.toolsets.map(\.label), ["Web"])
        XCTAssertTrue(nextHeld.sent.isEmpty)
        // Edit Bot's Skills page opens on the same kept list for its
        // categories, per profile.
        let keptDetails = next.keptBotSkillDetails(profile: "default")
        XCTAssertEqual(keptDetails?.map(\.name), ["sql", "pdf"])
        XCTAssertEqual(keptDetails?.first?.category, "data")
        XCTAssertNil(next.keptBotSkillDetails(profile: "nova"), "Each profile keeps its own")

        let reload = Task { await next.loadCapabilities() }
        try await nextHeld.waitForRequests(2)
        let flipKept = Task { await next.toggleToolset(name: "web", enabled: false) }
        try await nextHeld.waitForRequests(3)
        XCTAssertEqual(nextHeld.sent.last?.method, "PUT")
        try await nextHeld.answer(["ok": true], at: 2)
        try await nextHeld.waitForRequests(5)   // the lists, read again
        try await answerCapabilityLists(nextHeld, after: 0, skills: skills, toolsets: toolsets)
        _ = await reload.value
        XCTAssertTrue(next.capabilitiesAreKept, "Asked before the switch")
        try await answerCapabilityLists(nextHeld, after: 3, skills: sqlOn, toolsets: [["name": "web", "label": "Web", "enabled": false]])
        await flipKept.value
        XCTAssertFalse(next.capabilitiesAreKept, "Hermes' answer")
        XCTAssertEqual(next.toolsets.first?.enabled, false)

        // No toolsets is a Hermes still loading its plugins: shown as Hermes
        // gave it, but not kept over the toolsets kept before.
        let loading = Task { await next.loadCapabilities() }
        try await answerCapabilityLists(nextHeld, after: 5, skills: sqlOn, toolsets: [])
        _ = await loading.value
        XCTAssertTrue(next.toolsets.isEmpty)
        let keptToolsets = cache.keptAnswer(AppState.KeptRoute.toolsets, dashboardID: mac.id, profile: "default")?["_array"] as? [[String: Any]]
        XCTAssertEqual(keptToolsets?.compactMap { $0["name"] as? String }, ["web"])

        let elsewhere = rosterAppState(SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps]), cache: cache)
        elsewhere.showKeptCapabilities()
        XCTAssertTrue(elsewhere.skills.isEmpty, "Another dashboard's lists")
        XCTAssertFalse(elsewhere.capabilitiesAreKept)
    }

    /// Answers Capabilities' two list reads, which go out together, each by
    /// its path: the `after`th request sent and the next, the oldest waiting.
    /// A skill's lock (desktop issue 1068) is Hermes' `hermes curator
    /// lock`: read from the list's `locked` flag, nil from a Hermes without
    /// locks, written with `PUT /api/skills/lock` apart from the on/off
    /// switch, kept once Hermes takes it, and put back when it refuses.
    func testSkillLockIsHermesCuratorLock() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac])
        let skills: [[String: Any]] = [
            ["name": "pdf", "category": "docs", "enabled": true, "locked": false],
            ["name": "sql", "category": "data", "enabled": true],
        ]
        let toolsets: [[String: Any]] = [["name": "web", "label": "Web", "enabled": true]]
        let state = rosterAppState(registry)
        let held = connectRoster(state, to: mac)
        let load = Task { await state.loadCapabilities() }
        try await answerCapabilityLists(held, after: 0, skills: skills, toolsets: toolsets)
        _ = await load.value
        XCTAssertEqual(state.skills.first { $0.name == "pdf" }?.locked, false)
        XCTAssertNil(state.skills.first { $0.name == "sql" }?.locked, "No lock from a Hermes without one")

        let lock = Task { await state.setSkillLocked(name: "pdf", locked: true) }
        try await held.waitForRequests(3)
        XCTAssertEqual(held.sent[2].method, "PUT")
        XCTAssertEqual(held.sent[2].path, "/api/skills/lock")
        let body = try XCTUnwrap(held.sent[2].body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body["name"] as? String, "pdf")
        XCTAssertEqual(body["locked"] as? Bool, true)
        XCTAssertNil(body["enabled"], "The lock leaves the on/off switch alone")
        XCTAssertEqual(state.skills.first { $0.name == "pdf" }?.locked, true, "Shown at once")
        try await held.answer(["ok": true, "name": "pdf", "locked": true])
        await lock.value
        XCTAssertEqual(state.skills.first { $0.name == "pdf" }?.enabled, true)
        let kept = state.offlineChatCacheForTesting.keptAnswer(AppState.KeptRoute.skills, dashboardID: mac.id, profile: "default")?["_array"] as? [[String: Any]]
        XCTAssertEqual(kept?.first { $0["name"] as? String == "pdf" }?["locked"] as? Bool, true, "Kept once Hermes took it")

        let unlock = Task { await state.setSkillLocked(name: "pdf", locked: false) }
        try await held.waitForRequests(4)
        try await held.answer(["detail": "skills/.usage.json is damaged"], status: 500)
        await unlock.value
        XCTAssertEqual(state.skills.first { $0.name == "pdf" }?.locked, true, "A refusal puts back what Hermes confirmed")
        XCTAssertNotNil(state.errorMessage)
    }

    private func answerCapabilityLists(
        _ held: HeldDashboardRequests,
        after earlier: Int,
        skills: [[String: Any]],
        toolsets: [[String: Any]]
    ) async throws {
        try await held.waitForRequests(earlier + 2)
        for request in held.sent[earlier..<earlier + 2] {
            try await held.answer(request.path == AppState.KeptRoute.skills ? skills : toolsets)
        }
    }

    // MARK: - Concurrency & cross-dashboard safety

    func testArchiveAndDeleteOtherProfileSessionDoNotClearNewDashboardsMutationID() async throws {
        // (a) Switching dashboards immediately clears sessionMutationID (no lockout)
        // AND a new mutation started on the new dashboard is not cleared by the stale defer.
        let (appState, held, vps) = heldSwitchFixture()
        appState.profiles = ["default", "work"]
        var row = macSession("other-prof-1")
        row.profile = "work"

        let archive = Task { await appState.archiveOtherProfileSession(row) }
        try await held.answer()
        try await held.waitForRequests(2)
        XCTAssertEqual(appState.sessionMutationID, "other-prof-1")

        await appState.switchDashboard(to: vps.id)
        XCTAssertNil(appState.sessionMutationID, "switching dashboards must clear outgoing sessionMutationID so new dashboard isn't locked out")

        // Even a new mutation on the new dashboard with the SAME session id survives the stale defer.
        appState.sessionMutationID = "other-prof-1"
        try await held.answer()
        let archived = await archive.value
        XCTAssertFalse(archived)
        XCTAssertEqual(appState.sessionMutationID, "other-prof-1", "stale archive defer must not clear new dashboard's sessionMutationID")

        // (b) Bridge replaced without switchDashboard still clears sessionMutationID when stale request settles.
        let (appStateSwap, heldSwap, vpsSwap) = heldSwitchFixture()
        let replacementHeld = HeldDashboardRequests(baseURL: vpsSwap.normalizedURL, dashboardID: appStateSwap.activeDashboardID)
        addTeardownBlock { @MainActor in replacementHeld.releaseAll() }
        appStateSwap.profiles = ["default", "work"]
        let archiveSwap = Task { await appStateSwap.archiveOtherProfileSession(row) }
        try await heldSwap.answer()
        try await heldSwap.waitForRequests(2)
        appStateSwap.installDashboardTicketBridgeForTesting(replacementHeld.bridge)
        try await heldSwap.answer()
        let swappedArchive = await archiveSwap.value
        XCTAssertFalse(swappedArchive)
        XCTAssertNil(appStateSwap.sessionMutationID, "replacing bridge mid-mutation must not leave sessionMutationID permanently stuck")

        // (c) Same guarantees for deleteOtherProfileSession.
        let (appState2, held2, vps2) = heldSwitchFixture()
        appState2.profiles = ["default", "work"]
        let delete = Task { await appState2.deleteOtherProfileSession(row) }
        try await held2.answer()
        try await held2.waitForRequests(2)

        await appState2.switchDashboard(to: vps2.id)
        XCTAssertNil(appState2.sessionMutationID, "switching dashboards must clear outgoing delete sessionMutationID")
        appState2.sessionMutationID = "vps2-in-flight"
        try await held2.answer()
        let deleted = await delete.value
        XCTAssertFalse(deleted)
        XCTAssertEqual(appState2.sessionMutationID, "vps2-in-flight", "old dashboard's delete defer must not clear new dashboard's sessionMutationID")
    }

    func testRefreshGatewayDiagnosticsDropsStaleResponseAndPreservesNewLoadingState() async throws {
        let (appState, heldA, vps) = heldSwitchFixture()
        let heldB = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in heldB.releaseAll() }

        let refreshA = Task { await appState.refreshGatewayDiagnostics() }
        try await heldA.waitForRequests(3)
        XCTAssertTrue(appState.gatewayDiagnosticsLoading)

        // Switch dashboard & start a fresh diagnostics refresh on B.
        appState.savedDashboardRegistry.activeDashboardID = vps.id
        appState.installDashboardTicketBridgeForTesting(heldB.bridge)
        let refreshB = Task { await appState.refreshGatewayDiagnostics() }
        try await heldB.waitForRequests(3)
        XCTAssertTrue(appState.gatewayDiagnosticsLoading)

        // Stale A responses arrive: must neither overwrite diagnostics nor clear B's loading flag.
        // The three reads go out concurrently, in no set order, so each
        // answer goes to its own path.
        try await heldA.answer(["gateway_running": false, "version": "stale-A"], toPathEnding: "/api/status")
        try await heldA.answer(["platforms": []], toPathEnding: "/api/messaging/platforms")
        try await heldA.answer(["lines": ["stale-log"]], toPathEnding: "/api/logs")
        await refreshA.value
        XCTAssertTrue(appState.gatewayDiagnosticsLoading, "stale refresh A must not clear refresh B's loading indicator")
        XCTAssertNil(appState.gatewayDiagnostics, "stale refresh A writes nothing")

        // Now B completes and populates diagnostics.
        try await heldB.answer(["gateway_running": true, "version": "fresh-B"], toPathEnding: "/api/status")
        try await heldB.answer(["platforms": []], toPathEnding: "/api/messaging/platforms")
        try await heldB.answer(["lines": ["fresh-log"]], toPathEnding: "/api/logs")
        await refreshB.value
        XCTAssertFalse(appState.gatewayDiagnosticsLoading)
        XCTAssertEqual(appState.gatewayDiagnostics?.version, "fresh-B")
    }

    func testRefreshGatewayDiagnosticsClearsLoadingAfterSwitchWithoutNewRefresh() async throws {
        let (appState, heldA, vps) = heldSwitchFixture()

        let refreshA = Task { await appState.refreshGatewayDiagnostics() }
        try await heldA.waitForRequests(3)
        XCTAssertTrue(appState.gatewayDiagnosticsLoading)

        // Switch dashboard / disconnect WITHOUT starting another refresh on the same runtime.
        appState.savedDashboardRegistry.activeDashboardID = vps.id
        appState.dashboardTicketBridge = nil
        try await heldA.answer(["gateway_running": false, "version": "stale-A"], toPathEnding: "/api/status")
        try await heldA.answer(["platforms": []], toPathEnding: "/api/messaging/platforms")
        try await heldA.answer(["lines": []], toPathEnding: "/api/logs")
        await refreshA.value

        XCTAssertFalse(appState.gatewayDiagnosticsLoading, "gatewayDiagnosticsLoading must not stay stuck true after switch/disconnect")
        XCTAssertNil(appState.gatewayDiagnostics, "stale diagnostics must still be discarded")
    }

    func testWatchFarRuntimeReachingExitsPromptlyOnCancellation() async throws {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        var registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        registry.dashboards = registry.dashboards.map { var d = $0; d.combined = true; return d }
        let appState = makeAppState(registry: registry)

        let transport = MultiDashboardImmediateOpenTransport()
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "t")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport },
            keepaliveInterval: nil,
            monitorsPath: false
        )
        try await client.connect()
        defer { client.disconnect() }
        let held = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in held.releaseAll() }
        let kept = KeptDashboardRuntime(client: client, bridge: held.bridge, connection: connection, keptAt: Date())
        // Leave notifierPlugin.state == .unknown so the second wait loop runs.
        kept.runtime.notifierPlugin = NotifierPluginStatus(state: .unknown)
        appState.keptDashboardRuntimes[vps.id] = kept

        let reachTask = Task {
            await appState.watchFarRuntimeReaching(vps.id, timeout: .seconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        reachTask.cancel()
        let runtime = await reachTask.value
        let elapsed = ContinuousClock.now - start

        XCTAssertNil(runtime)
        XCTAssertLessThan(elapsed, .seconds(2), "cancelled watchFarRuntimeReaching must unwind promptly")
    }

    /// Issue 4339: `/restart` in another combined dashboard's chat, open in
    /// place on its kept runtime, says to switch to that dashboard. The
    /// Gateway sheet is the dashboard on screen's, so it stays shut, and
    /// Hermes isn't asked.
    func testRestartInAFarChatSaysToSwitchAndOpensNoGatewaySheet() async {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        var registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        registry.dashboards = registry.dashboards.map { var d = $0; d.combined = true; return d }
        // Hermes isn't asked: no slash.exec goes out on any socket.
        var slashExecs: [String] = []
        var operations = ChatResumeLifecycleOperations()
        operations.executeSlash = { _, _, command in
            slashExecs.append(command)
            return .object([:])
        }
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: registry,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults),
            profileAppearanceStore: makeAppearanceStore()
        )

        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "t")
        let client = HermesClient(connection: connection, profile: "default", keepaliveInterval: nil, monitorsPath: false)
        let held = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in held.releaseAll() }
        let kept = KeptDashboardRuntime(client: client, bridge: held.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "default")
        appState.act(onRuntime: kept.runtime) {
            appState.isConnected = true
            appState.activeSessionId = "far-chat-1"
        }
        guard case .far = appState.chatRuntimeRoute else { return XCTFail("The far chat acts on its kept runtime") }

        let handled = await appState.submitComposer(text: "/restart")

        XCTAssertTrue(handled)
        XCTAssertFalse(appState.showGatewaySheet, "no Gateway sheet: the dashboard on screen's isn't this chat's")
        let notice = AppLocalization.string("This chat is on another dashboard. Switch to it to restart its gateway.")
        // The far chat is the chat on screen (one transcript), so the notice
        // is its last line.
        XCTAssertEqual(appState.messages.last?.content, notice, "said in the far chat, in place of a restart")
        XCTAssertEqual(slashExecs, [], "no restart is asked of either host")
    }

    func testHandleKeptDashboardEventDispatchesSynchronouslyOnMainActor() {
        let mac = dashboard("Mac", "https://mac-\(UUID().uuidString.lowercased()).invalid")
        let vps = dashboard("VPS", "https://vps-\(UUID().uuidString.lowercased()).invalid")
        var registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        registry.dashboards = registry.dashboards.map { var d = $0; d.combined = true; return d }
        let appState = makeAppState(registry: registry)

        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "t")
        let client = HermesClient(connection: connection, profile: "default", keepaliveInterval: nil, monitorsPath: false)
        let held = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in held.releaseAll() }
        let kept = KeptDashboardRuntime(client: client, bridge: held.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept
        appState.farChat = FarChatOwner(dashboardID: vps.id, profile: "default")
        appState.act(onRuntime: kept.runtime) {
            appState.activeSessionId = "far-chat-1"
        }

        // Dispatch streaming deltas; with direct MainActor dispatch (no Task hop),
        // the far chat's streamingBuffer observes them immediately and in order without yielding.
        appState.handleKeptDashboardEvent(.messageStart(sessionId: "far-chat-1"), from: vps.id, client: client)
        appState.handleKeptDashboardEvent(.messageDelta(sessionId: "far-chat-1", text: "Hello"), from: vps.id, client: client)
        appState.handleKeptDashboardEvent(.messageDelta(sessionId: "far-chat-1", text: ", world"), from: vps.id, client: client)
        let buffered = appState.act(onRuntime: kept.runtime) { appState.shownChat.streamingBuffer }
        XCTAssertEqual(buffered, "Hello, world", "kept dashboard events must apply synchronously on MainActor in order")
    }
}

private final class MultiDashboardImmediateOpenTransport: HermesWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var receiveContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?

    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket {
        MultiDashboardImmediateOpenSocket(
            onResume: { sock in onOpen(sock) },
            onReceive: { [weak self] cont in
                self?.lock.lock()
                self?.receiveContinuation = cont
                self?.lock.unlock()
            }
        )
    }

    func invalidate() {
        lock.lock()
        let cont = receiveContinuation
        receiveContinuation = nil
        lock.unlock()
        cont?.resume(throwing: URLError(.cancelled))
    }

    func handshakeStatus(for socket: any HermesWebSocket) -> Int? { nil }
    func refusedRedirectTarget(for socket: any HermesWebSocket) -> URL? { nil }
}

private final class MultiDashboardImmediateOpenSocket: HermesWebSocket {
    var closeCode: URLSessionWebSocketTask.CloseCode = .invalid
    private let onResume: (MultiDashboardImmediateOpenSocket) -> Void
    private let onReceive: (CheckedContinuation<URLSessionWebSocketTask.Message, Error>) -> Void

    init(
        onResume: @escaping (MultiDashboardImmediateOpenSocket) -> Void,
        onReceive: @escaping (CheckedContinuation<URLSessionWebSocketTask.Message, Error>) -> Void
    ) {
        self.onResume = onResume
        self.onReceive = onReceive
    }

    func resume() { onResume(self) }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { self.closeCode = closeCode }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { onReceive($0) }
    }
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        completionHandler(nil)
    }
}

/// Hermes' answers to the bot editor's reads; with `holds` set, a describe
/// waits until `release`.
@MainActor
private final class BotEditorHermes {
    let details: BotProfileDetails
    var catalog: [BotMcpCatalogEntry]
    let servers: [BotMcpServerSummary]
    var fails = false
    /// `mcp.servers.list` fails while `mcp.catalog` answers.
    var serversFail = false
    var holds = false
    /// What `profiles.configure` says it applied, by section.
    var applied: [String: Bool] = [:]
    private(set) var asked: [String] = []
    /// The section keys of each `profiles.configure`, sorted.
    private(set) var configured: [[String]] = []
    private var held: CheckedContinuation<Void, Never>?

    init(details: BotProfileDetails, setup: BotMcpSetupSnapshot) {
        self.details = details
        catalog = setup.catalog
        servers = setup.servers.values.sorted { $0.name < $1.name }
    }

    var isHolding: Bool { held != nil }

    func describe(_ profile: String) async throws -> BotProfileDetails {
        asked.append(profile)
        if holds {
            await withCheckedContinuation { continuation in
                held = continuation
            }
        }
        if fails { throw URLError(.notConnectedToInternet) }
        return details
    }

    func mcpCatalog() throws -> [BotMcpCatalogEntry] {
        if fails { throw URLError(.notConnectedToInternet) }
        return catalog
    }

    func mcpServers() throws -> [BotMcpServerSummary] {
        if fails || serversFail { throw URLError(.notConnectedToInternet) }
        return servers
    }

    func configure(_ sections: [String: Any]) -> AnyCodable {
        configured.append(sections.keys.sorted())
        return .object(["applied": .object(applied.mapValues { .bool($0) })])
    }

    func release() {
        holds = false
        held?.resume()
        held = nil
    }
}

/// What `testAnUnchangedKeptReadStillCountsItsTurn` keeps.
private struct KeptNamesForTest: Codable, Equatable {
    var names: [String]
}

/// Holds that test's older read until it may answer.
@MainActor
private final class KeptReadGate {
    var asked = false
    var mayAnswer = false
}
