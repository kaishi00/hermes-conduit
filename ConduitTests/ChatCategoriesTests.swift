//
//  ChatCategoriesTests.swift
//  ConduitTests
//
//  Chat categories (ChatCategories, issue 3658): chats filed across
//  profiles by name, headings in the synced order, the rest by day, and
//  nothing changed while no chat is filed.
//

import XCTest
@testable import Conduit

final class ChatCategoriesTests: XCTestCase {
    /// With no chat filed there are no headings: the list is as before.
    func testNothingFiledDrawsNoHeadings() {
        let split = ChatCategories().sections(["a", "b"]) { _ in nil }
        XCTAssertTrue(split.headings.isEmpty)
        XCTAssertEqual(split.unfiled, ["a", "b"])
    }

    /// A chat is filed under its pin id, found by any of its ids, in its
    /// own profile, and filing again drops the ids it was kept under.
    func testAChatIsFoundByAnyOfItsIdsInItsProfile() {
        var categories = ChatCategories().filing(["root", "s2"], pinID: "root", profile: "default", under: " Work ")
        XCTAssertEqual(categories.name(of: ["s3", "root"], profile: "default"), "Work")
        XCTAssertNil(categories.name(of: ["root"], profile: "coder"))
        categories = categories.filing(["root", "s2"], pinID: "root", profile: "default", under: nil)
        XCTAssertNil(categories.name(of: ["root"], profile: "default"))
        XCTAssertTrue(categories.isEmpty)
    }

    /// Headings group by name in any case, across profiles, in the saved
    /// order, each with its chats in list order; the rest stay by day.
    func testHeadingsFollowTheOrderAndKeepListOrder() {
        let categories = ChatCategories(
            order: BotOrder(names: ["Home"]),
            chats: ["default": ["a": "Work", "c": "home"], "coder": ["b": "Work"]]
        )
        let filed = ["a": "Work", "b": "work", "c": "home"]
        let split = categories.sections(["a", "x", "b", "c"]) { filed[$0] }
        XCTAssertEqual(split.headings.map(\.name), ["home", "Work"])
        XCTAssertEqual(split.headings.map(\.items), [["c"], ["a", "b"]])
        XCTAssertEqual(split.unfiled, ["x"])
        XCTAssertEqual(categories.names, ["home", "Work"])
    }

    /// A rename refiles every chat in every profile and keeps its place; a
    /// delete takes them out and drops it from the order.
    func testRenameAndDeleteRefileEveryProfile() {
        let categories = ChatCategories(
            order: BotOrder(names: ["Work", "Home"]),
            chats: ["default": ["a": "Work"], "coder": ["b": "work", "c": "Home"]]
        )
        let renamed = categories.refiling("Work", to: "Job")
        XCTAssertEqual(renamed.order.names, ["Job", "Home"])
        XCTAssertEqual(renamed.name(of: ["b"], profile: "coder"), "Job")
        let deleted = renamed.refiling("Job", to: nil)
        XCTAssertEqual(deleted.order.names, ["Home"])
        XCTAssertNil(deleted.name(of: ["a"], profile: "default"))
        XCTAssertEqual(deleted.chats, ["coder": ["c": "Home"]])
    }

    /// Move Earlier and Move Later swap neighbours among the shown headings.
    func testMovingAHeading() {
        let categories = ChatCategories(chats: ["default": ["a": "Work", "b": "Home"]])
        XCTAssertEqual(categories.moving("Home", by: -1, shown: ["Work", "Home"]).order.names, ["Home", "Work"])
    }

    /// The synced value goes out and comes back the same, blank names and
    /// ids dropped, so the desktop and other phones read one shape.
    func testTheSyncedValueRoundTrips() {
        let categories = ChatCategories(
            order: BotOrder(names: ["Work"]),
            chats: ["default": ["a": "Work"]]
        )
        XCTAssertEqual(ChatCategories(value: categories.value), categories)
        XCTAssertNil(ChatCategories().value)
        let read = ChatCategories(value: ["order": ["  ", "Work"], "chats": ["default": ["a": " ", "": "Work", "b": "Home"]]])
        XCTAssertEqual(read.order.names, ["Work"])
        XCTAssertEqual(read.chats, ["default": ["b": "Home"]])
    }

    /// A deleted profile's filings go; the others stay.
    func testForgettingAProfile() {
        let categories = ChatCategories(chats: ["default": ["a": "Work"], "coder": ["b": "Work"]])
        XCTAssertEqual(categories.forgetting(profile: "coder").chats, ["default": ["a": "Work"]])
        XCTAssertEqual(categories.forgetting(profile: " Coder ").chats, ["default": ["a": "Work"]])
    }

    /// Manage Categories… covers categories with no visible heading (such as
    /// pinned-only chats): names still list them, and renaming/deleting updates
    /// filings and folded state cleanly (issue 3939).
    @MainActor
    func testManageCategoriesPromptAndPinnedOnlyRenameDelete() {
        XCTAssertEqual(ChatCategoryPrompt.manage.id, "manage")
        XCTAssertEqual(ChatCategoryPrompt.manage, .manage)

        let defaults = UserDefaults(suiteName: "ChatCategoriesTests.\(UUID().uuidString)")!
        let appState = AppState(defaults: defaults)
        let savedFolded = UserDefaults.standard.string(forKey: ChatCategories.foldedKey)
        defer {
            if let savedFolded {
                UserDefaults.standard.set(savedFolded, forKey: ChatCategories.foldedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ChatCategories.foldedKey)
            }
        }
        UserDefaults.standard.set(BotCategories.key("PinnedCat"), forKey: ChatCategories.foldedKey)

        appState.setChatCategories(ChatCategories(
            order: BotOrder(names: ["PinnedCat"]),
            chats: ["default": ["p1": "PinnedCat"]]
        ))
        XCTAssertEqual(appState.chatCategories.names, ["PinnedCat"])

        appState.renameChatCategory("PinnedCat", to: "RenamedCat")
        XCTAssertEqual(appState.chatCategories.names, ["RenamedCat"])
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: ChatCategories.foldedKey),
            BotCategories.key("RenamedCat")
        )

        appState.deleteChatCategory("RenamedCat")
        XCTAssertTrue(appState.chatCategories.names.isEmpty)
        XCTAssertTrue(appState.chatCategories.isEmpty)
    }

    /// Filing a pinned chat in a category takes it out of Pinned and says
    /// so; taking a chat out of a category, or filing an unpinned one,
    /// leaves the pin alone (Eric, 2026-12-05, desktop#1358).
    @MainActor
    func testFilingAPinnedChatUnpinsItAndSaysSo() {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let chat = SessionSummary(
            id: "a", alternateIds: [], title: "Atlas", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        appState.toggleSessionPinned(chat)
        XCTAssertTrue(appState.isSessionPinned(chat))

        appState.fileChat(chat, under: "Work")
        XCTAssertEqual(appState.chatCategory(chat), "Work")
        XCTAssertFalse(appState.isSessionPinned(chat), "filed, it leaves Pinned")
        // The catalog's own wording, whatever language the runner uses.
        let title = "Atlas", category = "Work"
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("“\(title)” moved from Pinned to \(category).", table: .chat)
        )

        // Out of its category: the pin isn't touched.
        appState.toggleSessionPinned(chat)
        appState.pinSyncNotice = nil
        appState.fileChat(chat, under: nil)
        XCTAssertNil(appState.chatCategory(chat))
        XCTAssertTrue(appState.isSessionPinned(chat))
        XCTAssertNil(appState.pinSyncNotice)

        // An unpinned chat files with no notice.
        appState.toggleSessionPinned(chat)
        appState.fileChat(chat, under: "Home")
        XCTAssertFalse(appState.isSessionPinned(chat))
        XCTAssertNil(appState.pinSyncNotice)

        // Another profile's row in All, pinned by Hermes' flag: the row
        // handed in still says pinned, but the notice follows the unpin.
        appState.profiles = ["default", "work"]
        var theirs = SessionSummary(
            id: "b", alternateIds: [], title: "Brook", model: "Hermes", updatedLabel: "now",
            profile: "work", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        theirs.isPinned = true
        XCTAssertTrue(appState.isOtherProfileRow(theirs))
        XCTAssertTrue(appState.isSessionPinned(theirs))
        appState.fileChat(theirs, under: "Work")
        let theirTitle = "Brook"
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("“\(theirTitle)” moved from Pinned to \(category).", table: .chat)
        )
    }

    /// Issue 4364: filing another combined dashboard's pinned chat unpins it
    /// on its host and says so. With its kept connection gone the unpin is
    /// refused: the filing stands, the chat stays pinned, and no move is
    /// claimed.
    @MainActor
    func testFilingAFarPinnedChatUnpinsItOnItsHostAndSaysSo() {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (appState, _, vps) = combinedFixture(suite)
        var far = chat("p", on: vps.id)
        far.isPinned = true
        XCTAssertTrue(appState.isSessionPinned(far))

        appState.fileChat(far, under: "Work")
        XCTAssertEqual(appState.chatCategory(far), "Work", "filed on its own dashboard")
        XCTAssertTrue(appState.isSessionPinned(far), "its host's pin can't change without its connection")
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("Reconnect to Hermes to change this conversation."))

        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge,
            connection: connection,
            keptAt: Date()
        )
        appState.pinSyncNotice = nil
        appState.fileChat(far, under: "Home")
        XCTAssertEqual(appState.chatCategory(far), "Home")
        XCTAssertFalse(appState.isSessionPinned(far), "unpinned at once, its write on its way to its host")
        let title = "p", category = "Home"
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("“\(title)” moved from Pinned to \(category).", table: .chat)
        )
    }

    /// Two combined dashboards, the Mac on screen, with All on.
    @MainActor
    private func combinedFixture(_ suite: String) -> (AppState, mac: SavedDashboard, vps: SavedDashboard) {
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        appState.allProfilesChatsSettings[dashboard: mac.id].isOn = true
        return (appState, mac, vps)
    }

    private func chat(_ id: String, on dashboard: UUID? = nil, source: SessionSource = .chat) -> SessionSummary {
        var row = SessionSummary(
            id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "now",
            profile: "default", source: source, isActive: false, isArchived: false, lineageRootId: nil
        )
        row.combinedDashboardID = dashboard
        return row
    }

    /// Issue 3899: in All, another combined dashboard's chat is filed on its
    /// own dashboard, and the headings gather each name's chats from every
    /// dashboard; a rename, a move or a delete reaches each one.
    @MainActor
    func testAFarChatIsFiledOnItsOwnDashboardUnderTheSameHeadings() {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        let savedFolded = UserDefaults.standard.string(forKey: ChatCategories.foldedKey)
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            if let savedFolded {
                UserDefaults.standard.set(savedFolded, forKey: ChatCategories.foldedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ChatCategories.foldedKey)
            }
        }
        let (appState, mac, vps) = combinedFixture(suite)
        XCTAssertEqual(appState.chatCategoryDashboards, [mac.id, vps.id])
        // One id on both Hermes: two chats.
        let mine = chat("a")
        let far = chat("a", on: vps.id)
        XCTAssertTrue(appState.canFileChat(far))
        XCTAssertFalse(appState.canFileChat(chat("run", on: vps.id, source: .cron)), "a cron run isn't filed")
        XCTAssertFalse(appState.canFileChat(chat("b", on: UUID())), "nor a dashboard's outside the group")

        appState.fileChat(mine, under: "Work")
        appState.fileChat(far, under: "Home")
        XCTAssertEqual(appState.chatCategory(mine), "Work")
        XCTAssertEqual(appState.chatCategory(far), "Home", "filed on its own dashboard")
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["a": "Work"]], "the screen's filings are its own")
        let vpsScope = AppState.dashboardPreferenceBucket(vps.id)
        XCTAssertEqual(ChatCategories(defaults: appState.defaults, scope: vpsScope).chats, ["default": ["a": "Home"]],
                       "saved for the VPS, as it shows when it's on screen")
        XCTAssertEqual(appState.listedChatCategories.names, ["Work", "Home"], "the screen's first, then the VPS's")

        // A name both have is one heading, in the screen's spelling.
        appState.fileChat(chat("b", on: vps.id), under: "work")
        XCTAssertEqual(appState.listedChatCategories.names, ["Work", "Home"])
        XCTAssertEqual(appState.listedChatCategory(chat("b", on: vps.id), in: appState.listedChatCategories), "Work",
                       "its row sits under the screen's heading")

        appState.renameChatCategory("Home", to: "Family")
        XCTAssertEqual(appState.chatCategory(far), "Family")
        appState.moveChatCategory("Family", by: -1, shown: ["Work", "Family"])
        XCTAssertEqual(appState.listedChatCategories.names.map { $0.lowercased() }, ["family", "work"])
        XCTAssertEqual(appState.chatCategories(forDashboard: vps.id).names.map { $0.lowercased() }, ["family", "work"],
                       "the VPS takes the order too")
        appState.deleteChatCategory("Work")
        XCTAssertNil(appState.chatCategory(mine))
        XCTAssertNil(appState.chatCategory(chat("b", on: vps.id)), "deleted on every dashboard")
        XCTAssertEqual(appState.chatCategory(far), "Family")

        // Out of All the list is the screen's alone, and so are its headings.
        appState.allProfilesChatsSettings[dashboard: mac.id].isOn = false
        XCTAssertEqual(appState.chatCategoryDashboards, [mac.id])
        XCTAssertEqual(appState.listedChatCategories, appState.chatCategories)
    }

    /// Issue 3899: a far filing goes to its host's `chats.categories`
    /// through its kept connection; its host's copy is read once per
    /// connection, and a change its host hasn't taken goes before a read,
    /// each send over the host's copy as it is then.
    @MainActor
    func testAFarFilingIsSentToItsHostAndItsHostsCopyIsRead() async throws {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (appState, _, vps) = combinedFixture(suite)
        appState.syncedPreferences.setEnabled(true)
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge,
            connection: connection,
            keptAt: Date()
        )
        kept.runtime.notifierPlugin.state = .reported(version: "9.0.0", capabilities: [SyncedPreferencesEngine.capability])
        appState.keptDashboardRuntimes[vps.id] = kept

        // Its host already holds a filing this phone hasn't read: a filing
        // made before the first read goes over that copy, not in its place.
        var reads = 0
        var hostCopy: [String: Any] = ["order": ["Desk"], "chats": ["default": ["b": "Desk"]]]
        var hostCleared = false
        appState.keptDashboardJSONReader = { _, _ in
            reads += 1
            return ["values": hostCleared ? [:] : [ChatCategories.syncKey: ["value": hostCopy]]]
        }
        appState.fileChat(chat("a", on: vps.id), under: "Home")
        XCTAssertTrue(appState.farChatCategoriesUnsent(vps.id))
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        _ = await appState.farChatCategoriesUploadTail[vps.id]?.value
        XCTAssertEqual(reads, 1, "read before the first send")
        XCTAssertFalse(appState.farChatCategoriesUnsent(vps.id), "its host took it")
        XCTAssertEqual(appState.chatCategoriesBase(vps.id).chats, ["default": ["a": "Home", "b": "Desk"]], "what its host took is agreed")
        let put = try XCTUnwrap(farHeld.requests(method: "PUT").last)
        let body = try XCTUnwrap(put.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let changes = try XCTUnwrap(body["changes"] as? [String: Any])
        XCTAssertEqual(ChatCategories(value: changes[ChatCategories.syncKey]).chats, ["default": ["a": "Home", "b": "Desk"]])
        XCTAssertEqual(appState.chatCategory(chat("b", on: vps.id)), "Desk")
        await appState.readFarChatCategories(dashboardID: vps.id, bridge: farHeld.bridge)
        XCTAssertEqual(reads, 1, "once per connection")

        // The next connection's read takes its host's copy (the desktop
        // filed another chat and took one out).
        hostCopy = ["order": ["Desk"], "chats": ["default": ["c": "Desk"]]]
        appState.forgetFarChatCategoriesRead(vps.id)
        await appState.readFarChatCategories(dashboardID: vps.id, bridge: farHeld.bridge)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(appState.chatCategory(chat("c", on: vps.id)), "Desk")
        XCTAssertNil(appState.chatCategory(chat("a", on: vps.id)))

        // A host that cleared the key (the plugin drops it) holds nothing,
        // once they've agreed on a copy.
        hostCleared = true
        appState.forgetFarChatCategoriesRead(vps.id)
        await appState.readFarChatCategories(dashboardID: vps.id, bridge: farHeld.bridge)
        XCTAssertEqual(reads, 3)
        XCTAssertNil(appState.chatCategory(chat("c", on: vps.id)))
        XCTAssertFalse(appState.farChatCategoriesUnsent(vps.id), "nothing changed here to send")
        hostCleared = false

        // A send its host refused stays unsent, and goes again with the next
        // read, over the host's copy read anew.
        appState.fileChat(chat("e", on: vps.id), under: "Home")
        try await farHeld.answer(["error": "down"], toPathEnding: SyncedPreferencesEngine.path, status: 500)
        _ = await appState.farChatCategoriesUploadTail[vps.id]?.value
        XCTAssertEqual(reads, 4, "each send reads the host's copy first")
        XCTAssertTrue(appState.farChatCategoriesUnsent(vps.id), "kept for the next try")
        XCTAssertEqual(appState.chatCategoriesBase(vps.id).chats, ["default": ["c": "Desk"]],
                       "the host's copy it read is agreed, so only e is this phone's change")
        let read = Task { await appState.readFarChatCategories(dashboardID: vps.id, bridge: farHeld.bridge) }
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        await read.value
        XCTAssertEqual(reads, 5, "read again before the retry")
        XCTAssertFalse(appState.farChatCategoriesUnsent(vps.id))
        XCTAssertEqual(appState.chatCategory(chat("e", on: vps.id)), "Home")

        // A change left unsent across a relaunch (only the mark is kept) goes
        // over the host's copy on the next connection: what changed here
        // since they last agreed wins, the rest is the host's.
        let bucket = AppState.dashboardPreferenceBucket(vps.id)
        ChatCategories(order: BotOrder(names: ["Desk", "Home"]), chats: ["default": ["c": "Desk", "e": "Home", "f": "Home"]])
            .save(to: appState.defaults, scope: bucket)
        appState.farChatCategoryCache[vps.id] = nil
        appState.markFarChatCategoriesUnsent(vps.id, true)
        hostCopy = ["order": ["Desk", "Home"], "chats": ["default": ["c": "Desk", "d": "Desk"]]]
        appState.forgetFarChatCategoriesRead(vps.id)
        let relaunched = Task { await appState.readFarChatCategories(dashboardID: vps.id, bridge: farHeld.bridge) }
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        await relaunched.value
        XCTAssertEqual(reads, 6, "the host's copy read before the send")
        let laid = try XCTUnwrap(farHeld.requests(method: "PUT").last)
        let laidBody = try XCTUnwrap(laid.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let laidChanges = try XCTUnwrap(laidBody["changes"] as? [String: Any])
        XCTAssertEqual(ChatCategories(value: laidChanges[ChatCategories.syncKey]).chats,
                       ["default": ["c": "Desk", "d": "Desk", "f": "Home"]],
                       "d filed elsewhere stays, f filed here goes, e taken out elsewhere stays out")
        XCTAssertFalse(appState.farChatCategoriesUnsent(vps.id))

        // Once it's on screen, the mark stays for its own sync to send.
        appState.markFarChatCategoriesUnsent(vps.id, true)
        appState.loadDashboardLists(dashboardID: vps.id)
        XCTAssertTrue(appState.farChatCategoriesUnsent(vps.id), "kept until its own sync sends it")
    }

    /// Issue 3899: the dashboard on screen's categories changed while it
    /// was another's go over its host's copy in its own sync; with
    /// `.useDevice` this phone's copy goes as it is.
    @MainActor
    func testScreenCategoriesLeftUnsentGoOverItsHostsCopy() async throws {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (appState, mac, _) = combinedFixture(suite)
        appState.setChatCategories(ChatCategories(order: BotOrder(names: ["Work"]), chats: ["default": ["a": "Work", "f": "Work"]]))
        appState.setChatCategoriesBase(ChatCategories(order: BotOrder(names: ["Work"]), chats: ["default": ["a": "Work"]]), for: mac.id)
        let none = try await appState.layUnsentChatCategoriesOverHost([:], start: .useHost) { nil }
        XCTAssertFalse(none, "nothing unsent")

        appState.markFarChatCategoriesUnsent(mac.id, true)
        let host: [String: Any] = [ChatCategories.syncKey: ["order": ["Work"], "chats": ["default": ["a": "Work", "d": "Work"]]]]
        let laid = try await appState.layUnsentChatCategoriesOverHost(host, start: .useHost) {
            XCTFail("read already")
            return nil
        }
        XCTAssertTrue(laid)
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["a": "Work", "d": "Work", "f": "Work"]],
                       "f filed here, d filed there")
        XCTAssertEqual(appState.chatCategoriesBase(mac.id).chats, ["default": ["a": "Work", "d": "Work"]],
                       "the host's copy is agreed")

        // A host whose copy can't be read fails the sync, so its unmerged
        // copy never goes; it stays marked for the next one.
        do {
            _ = try await appState.layUnsentChatCategoriesOverHost(nil, start: .useHost) { throw URLError(.notConnectedToInternet) }
            XCTFail("the sync fails")
        } catch {}
        XCTAssertTrue(appState.farChatCategoriesUnsent(mac.id))
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["a": "Work", "d": "Work", "f": "Work"]])

        // A host that cleared the key: what wasn't changed here goes.
        let cleared = try await appState.layUnsentChatCategoriesOverHost([:], start: .useHost) { nil }
        XCTAssertTrue(cleared)
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["f": "Work"]])

        // A change its ledger shows (none marked) goes over the host's copy too.
        appState.markFarChatCategoriesUnsent(mac.id, false)
        appState.setChatCategoriesBase(ChatCategories(order: BotOrder(names: []), chats: [:]), for: mac.id)
        let ledgerChanged = try await appState.layUnsentChatCategoriesOverHost(host, start: .useHost, changedHere: true) { nil }
        XCTAssertTrue(ledgerChanged)
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["a": "Work", "d": "Work", "f": "Work"]],
                       "the host's a and d stay with f filed here")
        appState.markFarChatCategoriesUnsent(mac.id, true)

        let before = appState.chatCategories
        let device = try await appState.layUnsentChatCategoriesOverHost(nil, start: .useDevice) {
            XCTFail("this phone's copy goes as it is")
            return nil
        }
        XCTAssertTrue(device)
        XCTAssertEqual(appState.chatCategories, before)

        // A change made while its sync was out stays marked.
        appState.noteScreenChatCategoriesSynced(host: host, sentUnsent: true)
        XCTAssertTrue(appState.farChatCategoriesUnsent(mac.id), "this phone holds f, the host's answer doesn't")
        appState.setChatCategories(ChatCategories(value: host[ChatCategories.syncKey]))
        appState.noteScreenChatCategoriesSynced(host: host, sentUnsent: true)
        XCTAssertFalse(appState.farChatCategoriesUnsent(mac.id))
        XCTAssertEqual(appState.chatCategoriesBase(mac.id).chats, ["default": ["a": "Work", "d": "Work"]],
                       "the host's answer is what it agrees with")
    }

    /// Issue 4367: the host keeps a copy per profile, so each profile's copy
    /// is agreed apart, and a profile's first sync on a dashboard already
    /// synced under another merges the two copies instead of taking the
    /// host's in this phone's place; switching back lays what the other
    /// profile brought over the first one's copy, so both converge.
    @MainActor
    func testEachProfilesHostCopyIsAgreedApartAndAFirstPairingMerges() async throws {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (appState, mac, _) = combinedFixture(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

        // A dashboard's very first sync takes the host's copy, as before.
        XCTAssertFalse(appState.hasAnyChatCategoriesBase(mac.id))
        XCTAssertFalse(appState.screenChatCategoriesGoOverHost(ledger: nil, start: .useHost, current: nil))

        // Synced under default: this phone's copy is default's host copy.
        let filedHere = ChatCategories(order: BotOrder(names: ["Home"]), chats: ["default": ["a": "Home"]])
        appState.setChatCategories(filedHere)
        appState.noteScreenChatCategoriesSynced(host: [ChatCategories.syncKey: filedHere.value ?? [:]], sentUnsent: false, profile: "default")
        XCTAssertTrue(appState.hasChatCategoriesBase(mac.id, profile: "default"))
        XCTAssertTrue(appState.hasChatCategoriesBase(mac.id, profile: "Default"), "a profile in any case")
        XCTAssertFalse(appState.hasChatCategoriesBase(mac.id, profile: "work"))

        // Work's first sync, whose host copy another device wrote: merged.
        XCTAssertTrue(appState.screenChatCategoriesGoOverHost(ledger: nil, start: .useHost, current: nil))
        XCTAssertFalse(appState.screenChatCategoriesGoOverHost(ledger: nil, start: .useDevice, current: nil),
                       "this device's copy goes as it is")
        let workHost: [String: Any] = [ChatCategories.syncKey: ["order": ["Desk"], "chats": ["default": ["b": "Desk"]]]]
        let laid = try await appState.layUnsentChatCategoriesOverHost(workHost, start: .useHost, changedHere: true, profile: "work") {
            XCTFail("read already")
            return nil
        }
        XCTAssertTrue(laid, "sent to work's host")
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["a": "Home", "b": "Desk"]], "neither copy's filings vanish")
        XCTAssertTrue(appState.farChatCategoriesUnsent(mac.id),
                      "owed until the host takes it: a failed PUT's retry sends the merge, not the host's copy")
        appState.noteScreenChatCategoriesSynced(host: [ChatCategories.syncKey: appState.chatCategories.value ?? [:]], sentUnsent: true, profile: "work")
        XCTAssertFalse(appState.farChatCategoriesUnsent(mac.id), "taken")
        XCTAssertEqual(appState.chatCategoriesBase(mac.id, profile: "work").chats, ["default": ["a": "Home", "b": "Desk"]])
        XCTAssertEqual(appState.chatCategoriesBase(mac.id, profile: "default").chats, ["default": ["a": "Home"]],
                       "default's agreed copy stays default's")
        let workAgreed = SyncedPreferencesEngine.canonical(appState.chatCategories.value)
        XCTAssertFalse(appState.screenChatCategoriesGoOverHost(
            ledger: SyncedPreferencesLedgerEntry(lastLocal: [ChatCategories.syncKey: try XCTUnwrap(workAgreed)]),
            start: .useHost, current: workAgreed
        ), "synced now: its ledger says what changed")

        // Back on default, whose ledger last had only a: b goes over its host
        // copy, where c was filed elsewhere meanwhile.
        let agreedHere = try XCTUnwrap(SyncedPreferencesEngine.canonical(filedHere.value))
        let ledger = SyncedPreferencesLedgerEntry(lastLocal: [ChatCategories.syncKey: agreedHere])
        let current = SyncedPreferencesEngine.canonical(appState.chatCategories.value)
        XCTAssertTrue(appState.screenChatCategoriesGoOverHost(ledger: ledger, start: .useHost, current: current))
        let defaultHost: [String: Any] = [ChatCategories.syncKey: ["order": ["Home"], "chats": ["default": ["a": "Home", "c": "Home"]]]]
        let back = try await appState.layUnsentChatCategoriesOverHost(defaultHost, start: .useHost, changedHere: true, profile: "default") { nil }
        XCTAssertTrue(back)
        XCTAssertEqual(appState.chatCategories.chats, ["default": ["a": "Home", "b": "Desk", "c": "Home"]],
                       "b reaches default's host, c stays")

        // Forgetting the dashboard's lists forgets every profile's copy, and a
        // copy agreed before issue 4367 still tells the dashboard was synced:
        // it's the agreed copy of the profile the dashboard is on, so a
        // filing taken out here since stays out, and no other profile's.
        appState.forgetChatCategoriesBases(for: mac.id)
        XCTAssertFalse(appState.hasAnyChatCategoriesBase(mac.id))
        let legacyKey = ChatCategories.legacyBaseStorageKey(scope: AppState.dashboardPreferenceBucket(mac.id))
        defaults.set(["order": ["Home"], "chats": ["default": ["a": "Home"]]], forKey: legacyKey)
        XCTAssertTrue(appState.hasAnyChatCategoriesBase(mac.id))
        let onScreen = appState.chatCategoriesSyncProfile(mac.id)
        XCTAssertTrue(appState.hasChatCategoriesBase(mac.id, profile: onScreen))
        XCTAssertEqual(appState.chatCategoriesBase(mac.id, profile: onScreen).chats, ["default": ["a": "Home"]])
        XCTAssertFalse(appState.hasChatCategoriesBase(mac.id, profile: onScreen + "-other"), "no other profile's")
        appState.setChatCategoriesBase(ChatCategories(), for: mac.id, profile: "elsewhere")
        XCTAssertNil(defaults.object(forKey: legacyKey), "the first profile's copy kept since replaces it")
        XCTAssertFalse(appState.hasChatCategoriesBase(mac.id, profile: onScreen))
        appState.forgetChatCategoriesBases(for: mac.id)

        // A profile synced on screen before each profile kept a copy: its
        // ledger says what this phone had right after, so a filing taken out
        // here since then is a change the host's copy doesn't bring back.
        let synced = ChatCategories(order: BotOrder(names: ["Desk"]), chats: ["default": ["b": "Desk"]])
        appState.syncedPreferences.setLedger(
            SyncedPreferencesLedgerEntry(lastLocal: [ChatCategories.syncKey: try XCTUnwrap(SyncedPreferencesEngine.canonical(synced.value))]),
            for: "\(mac.id.uuidString)|work"
        )
        XCTAssertTrue(appState.hasChatCategoriesBase(mac.id, profile: "work"))
        XCTAssertEqual(appState.chatCategoriesBase(mac.id, profile: "work"), synced)
        let removedHere = ChatCategories(order: BotOrder(names: ["Desk"]), chats: [:])
        XCTAssertEqual(
            ChatCategories.merging(local: removedHere, base: appState.chatCategoriesBase(mac.id, profile: "work"), host: synced).chats, [:],
            "b stays out"
        )
        appState.syncedPreferences.setLedger(SyncedPreferencesLedgerEntry(), for: "\(mac.id.uuidString)|work")
        XCTAssertTrue(appState.hasChatCategoriesBase(mac.id, profile: "work"), "a ledger without the key had nothing filed")
        XCTAssertTrue(appState.chatCategoriesBase(mac.id, profile: "work").isEmpty)
    }

    /// Issue 4367 (#4371 review): a first pairing whose PUT failed is laid
    /// again over the profile's stale host copy, even after another
    /// profile's sync cleared the dashboard's unsent mark, until a sync of
    /// the profile lands; the filing is neither lost here nor kept from its
    /// host.
    @MainActor
    func testAFailedFirstPairingMergesAgainAfterAnotherProfilesSync() async throws {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (appState, mac, _) = combinedFixture(suite)

        let filedHere = ChatCategories(order: BotOrder(names: ["Home"]), chats: ["default": ["a": "Home"]])
        appState.setChatCategories(filedHere)
        appState.noteScreenChatCategoriesSynced(host: [ChatCategories.syncKey: filedHere.value ?? [:]], sentUnsent: false, profile: "default")

        // Work's first pairing merges, and its PUT fails.
        let workHost: [String: Any] = [ChatCategories.syncKey: ["order": ["Desk"], "chats": ["default": ["b": "Desk"]]]]
        let laid = try await appState.layUnsentChatCategoriesOverHost(workHost, start: .useHost, changedHere: true, profile: "work") { nil }
        XCTAssertTrue(laid)
        let merged = appState.chatCategories
        XCTAssertEqual(merged.chats, ["default": ["a": "Home", "b": "Desk"]])

        // Default's sync lands, taking the merge, and clears the mark.
        appState.noteScreenChatCategoriesSynced(host: [ChatCategories.syncKey: merged.value ?? [:]], sentUnsent: true, profile: "default")
        XCTAssertFalse(appState.farChatCategoriesUnsent(mac.id))

        // Back on work, still with no ledger: merged again over its stale copy.
        XCTAssertTrue(appState.screenChatCategoriesGoOverHost(ledger: nil, start: .useHost, current: nil),
                      "no sync of work landed yet")
        let again = try await appState.layUnsentChatCategoriesOverHost(workHost, start: .useHost, changedHere: true, profile: "work") { nil }
        XCTAssertTrue(again, "resent to work's host")
        XCTAssertEqual(appState.chatCategories, merged, "a stays filed, not taken back to work's host copy")
        XCTAssertTrue(appState.farChatCategoriesUnsent(mac.id))
    }

    /// Issue 3899: this device's changes since the copy it last agreed with
    /// a host go over the host's copy; the rest is the host's.
    func testCategoriesMergeTakesWhatChangedHereOverTheHostsCopy() {
        let base = ChatCategories(order: BotOrder(names: ["Work"]), chats: ["default": ["a": "Work", "b": "Work"]])
        let local = ChatCategories(order: BotOrder(names: ["Home", "Work"]), chats: ["default": ["a": "Home", "c": "Work"]])
        let host = ChatCategories(order: BotOrder(names: ["Work", "Desk"]), chats: ["Default": ["a": "Work", "b": "Work", "d": "Desk"]])
        let merged = ChatCategories.merging(local: local, base: base, host: host)
        // a moved and b taken out here, c filed here, d filed there.
        XCTAssertEqual(merged.chats, ["Default": ["a": "Home", "c": "Work", "d": "Desk"]])
        XCTAssertEqual(merged.order.names, ["Home", "Work"], "the order changed here")
        XCTAssertEqual(ChatCategories.merging(local: base, base: base, host: host), host, "nothing changed here")
        // One profile spelled two ways here and in the agreed copy is merged once.
        let twice = ChatCategories.merging(
            local: ChatCategories(order: BotOrder(names: []), chats: ["Default": ["a": "Work", "e": "Home"]]),
            base: ChatCategories(order: BotOrder(names: []), chats: ["default": ["a": "Work"]]),
            host: ChatCategories(order: BotOrder(names: []), chats: ["default": ["a": "Work"]])
        )
        XCTAssertEqual(twice.chats, ["default": ["a": "Work", "e": "Home"]])
    }

    private struct Row: Identifiable { let id: String }

    /// A heading marks the unread and waiting chats it hides: all of them
    /// folded, else only those past Show more (Eric, 2026-12-05).
    func testHiddenMarksCountWhatTheHeadingHides() {
        let all = (0..<7).map { Row(id: "r\($0)") }
        let shown = Array(all.prefix(5))
        let unread: (Row) -> Bool = { ["r1", "r6"].contains($0.id) }
        let waiting: (Row) -> Bool = { ["r2", "r5"].contains($0.id) }
        let open = ChatCategories.hiddenMarks(all: all, shown: shown, collapsed: false, key: \.id, isUnread: unread, isWaiting: waiting)
        XCTAssertEqual(open.unreadCount, 1)
        XCTAssertEqual(open.waitingCount, 1)
        let folded = ChatCategories.hiddenMarks(all: all, shown: shown, collapsed: true, key: \.id, isUnread: unread, isWaiting: waiting)
        XCTAssertEqual(folded.unreadCount, 2)
        XCTAssertEqual(folded.waitingCount, 2)
        let everyRow = ChatCategories.hiddenMarks(all: all, shown: all, collapsed: false, key: \.id, isUnread: unread, isWaiting: waiting)
        XCTAssertEqual(everyRow.unreadCount, 0)
        XCTAssertEqual(everyRow.waitingCount, 0)
        // Two profiles' chats with one id: told apart by the key, the hidden twin still counts.
        let twins = [Row(id: "a"), Row(id: "a")]
        let scoped = Array(zip(["p1", "p2"], twins))
        let twinMarks = ChatCategories.hiddenMarks(
            all: scoped, shown: [scoped[0]], collapsed: false,
            key: { $0.0 + $0.1.id }, isUnread: { $0.0 == "p2" }, isWaiting: { _ in false }
        )
        XCTAssertEqual(twinMarks.unreadCount, 1)
    }
}
