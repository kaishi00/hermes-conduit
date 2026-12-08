//
//  PinnedChatOrderTests.swift
//  Conduit
//
//  The Pinned section's own order (issue 1354). An extension of the nesting
//  suite, so the planner gains no class.
//

import XCTest
@testable import Conduit

extension SessionNestingModelTests {
    private struct PinRow: Equatable {
        var id: String
        var profile = "default"
        var lineageRoot: String?

        var pinID: String { lineageRoot ?? id }
        var ids: Set<String> { [id, pinID] }
    }

    private func pinArranged(_ rows: [PinRow], _ orders: [String: [String]], mixed: [String] = []) -> [String] {
        PinnedChatOrder.arrange(rows, profile: \.profile, ids: \.ids, order: { orders[$0] ?? [] }, mixed: mixed).map(\.id)
    }

    private func pinKeys(_ rows: [PinRow]) -> [String] {
        rows.map { PinnedChatOrder.key(profile: $0.profile, id: $0.pinID) }
    }

    private func pinOrders(
        _ rows: [PinRow],
        moving source: IndexSet,
        to destination: Int,
        saved: [String: [String]] = [:]
    ) -> [String: [String]] {
        PinnedChatOrder.orders(
            moving: rows,
            fromOffsets: source,
            toOffset: destination,
            profile: \.profile,
            pinID: \.pinID,
            ids: \.ids,
            order: { saved[$0] ?? [] }
        )
    }

    func testPinnedOrderUnsetKeepsRecentActivity() {
        let rows = [PinRow(id: "a"), PinRow(id: "b"), PinRow(id: "c")]
        XCTAssertEqual(pinArranged(rows, [:]), ["a", "b", "c"])
    }

    func testPinnedOrderPutsNewPinsOnTop() {
        let rows = [PinRow(id: "new"), PinRow(id: "a"), PinRow(id: "b"), PinRow(id: "c")]
        XCTAssertEqual(pinArranged(rows, ["default": ["c", "a", "b"]]), ["new", "c", "a", "b"])
    }

    func testPinnedOrderFollowsTheLineageRootAcrossCompaction() {
        let rows = [PinRow(id: "a"), PinRow(id: "rotated", lineageRoot: "root")]
        XCTAssertEqual(pinArranged(rows, ["default": ["root", "a"]]), ["rotated", "a"])
    }

    func testPinnedOrderKeepsWhereEachProfileSitsInAll() {
        let rows = [
            PinRow(id: "w1", profile: "work"),
            PinRow(id: "h1", profile: "home"),
            PinRow(id: "w2", profile: "work"),
            PinRow(id: "h2", profile: "home"),
        ]
        let shown = pinArranged(rows, ["work": ["w2", "w1"], "home": ["h2", "h1"]])
        XCTAssertEqual(shown, ["w2", "h2", "w1", "h1"], "each profile's rows hold the places they held")
    }

    func testPinnedOrderFirstDragSavesTheWholeSection() {
        let rows = [PinRow(id: "a"), PinRow(id: "b"), PinRow(id: "c")]
        XCTAssertEqual(pinOrders(rows, moving: [2], to: 0), ["default": ["c", "a", "b"]])
    }

    func testPinnedOrderDragKeepsPinsNotShown() {
        let rows = [PinRow(id: "a"), PinRow(id: "b")]
        let saved = ["default": ["hidden", "a", "b"]]
        XCTAssertEqual(pinOrders(rows, moving: [0], to: 2, saved: saved), ["default": ["hidden", "b", "a"]], "a pin not shown keeps its place")
    }

    func testPinnedOrderDragInAllChangesOnlyTheMovedProfile() {
        let rows = [
            PinRow(id: "w1", profile: "work"),
            PinRow(id: "h1", profile: "home"),
            PinRow(id: "w2", profile: "work"),
        ]
        XCTAssertEqual(pinOrders(rows, moving: [2], to: 0), ["work": ["w2", "w1"]])
    }

    func testPinnedOrderDragInAllStaysWhereItWasDropped() {
        // Issue 1486: home's only pin dragged above work's snapped back.
        let rows = [
            PinRow(id: "w1", profile: "work"),
            PinRow(id: "w2", profile: "work"),
            PinRow(id: "h1", profile: "home"),
        ]
        let orders = pinOrders(rows, moving: [2], to: 0)
        let mixed = PinnedChatOrder.mixedOrder(
            moving: rows, fromOffsets: [2], toOffset: 0,
            profile: \.profile, pinID: \.pinID, ids: \.ids, mixed: ["home\u{1F}gone"]
        )
        XCTAssertEqual(mixed, pinKeys([rows[2], rows[0], rows[1]]) + ["home\u{1F}gone"])
        XCTAssertEqual(pinArranged(rows, orders, mixed: mixed), ["h1", "w1", "w2"])

        // A chat of a profile left out of All for now keeps its place.
        let away = "away\u{1F}a"
        let again = PinnedChatOrder.mixedOrder(
            moving: rows, fromOffsets: [0], toOffset: 3,
            profile: \.profile, pinID: \.pinID, ids: \.ids, mixed: [away] + mixed
        )
        XCTAssertEqual(again, [away] + pinKeys([rows[1], rows[2], rows[0]]) + ["home\u{1F}gone"])
        // ...also between the shown chats.
        let between = [pinKeys([rows[0]])[0], away] + pinKeys([rows[1], rows[2]])
        let around = PinnedChatOrder.mixedOrder(
            moving: rows, fromOffsets: [2], toOffset: 0,
            profile: \.profile, pinID: \.pinID, ids: \.ids, mixed: between
        )
        XCTAssertEqual(around, pinKeys([rows[2]]) + [away] + pinKeys([rows[0], rows[1]]))
        // A chat pinned since goes where it was dropped, and the away chats
        // around it keep their places.
        let pinned = [PinRow(id: "h9", profile: "home"), rows[0]]
        let withNew = PinnedChatOrder.mixedOrder(
            moving: pinned, fromOffsets: [0], toOffset: 2,
            profile: \.profile, pinID: \.pinID, ids: \.ids, mixed: [away] + pinKeys([rows[0]]) + ["away\u{1F}b"]
        )
        XCTAssertEqual(withNew, [away] + pinKeys([rows[0], pinned[0]]) + ["away\u{1F}b"])
    }

    func testPinnedOrderMixedKeepsEachProfilesOwnOrder() {
        let rows = [
            PinRow(id: "w1", profile: "work"),
            PinRow(id: "h1", profile: "home"),
            PinRow(id: "w2", profile: "work"),
        ]
        let mixed = pinKeys([rows[1], rows[0], rows[2]])
        XCTAssertEqual(pinArranged(rows, [:], mixed: mixed), ["h1", "w1", "w2"])
        // Reordered since in work alone: home keeps the top, work's chats swap.
        XCTAssertEqual(pinArranged(rows, ["work": ["w2", "w1"]], mixed: mixed), ["h1", "w2", "w1"])
        // A chat pinned since goes on top.
        let pinned = [PinRow(id: "h2", profile: "home")] + rows
        XCTAssertEqual(pinArranged(pinned, [:], mixed: mixed), ["h2", "h1", "w1", "w2"])
        // Also when home has no order of its own and h1 is more recent.
        let later = rows + [PinRow(id: "h2", profile: "home")]
        XCTAssertEqual(pinArranged(later, [:], mixed: mixed), ["h2", "h1", "w1", "w2"])
        // Home's own list, with no order of its own, follows recent activity.
        let homeOnly = [PinRow(id: "h1", profile: "home"), PinRow(id: "h2", profile: "home")]
        XCTAssertEqual(pinArranged(homeOnly, [:], mixed: mixed), ["h1", "h2"])
    }

    @MainActor
    func testPinnedOrderMixedIsSavedOnlyForADragAcrossProfiles() {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.profiles = ["default", "work"]
        func chat(_ id: String, _ profile: String) -> SessionSummary {
            SessionSummary(
                id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "now",
                profile: profile, source: .chat, isActive: false, isArchived: false, lineageRootId: nil
            )
        }
        let d1 = chat("d1", "default"), d2 = chat("d2", "default"), w1 = chat("w1", "work")
        appState.movePinnedChats([d1, d2], fromOffsets: [1], toOffset: 0)
        XCTAssertEqual(appState.pinnedChatOrder.ids(profile: "default"), ["d2", "d1"])
        XCTAssertTrue(appState.pinnedChatOrder.mixed.isEmpty, "one profile's drag leaves All's mix alone")

        appState.movePinnedChats([d2, d1, w1], fromOffsets: [2], toOffset: 0)
        let key = PinnedChatOrder.key(profile:id:)
        XCTAssertEqual(appState.pinnedChatOrder.mixed, [key("work", "w1"), key("default", "d2"), key("default", "d1")])
        XCTAssertEqual(appState.pinnedChatOrder.ids(profile: "default"), ["d2", "d1"], "the other profile's order stays")
        XCTAssertEqual(appState.pinnedChatOrder.ids(profile: "work"), ["w1"], "each profile shown keeps its order")

        appState.toggleSessionPinned(d1)
        appState.toggleSessionPinned(d1)
        XCTAssertEqual(appState.pinnedChatOrder.mixed, [key("work", "w1"), key("default", "d2")], "an unpinned chat leaves the mix")

        // The rows a drag reports include a pinned chat that can't move (a
        // saved row, d2), so it keeps its place rather than going last.
        let d3 = chat("d3", "default"), d4 = chat("d4", "default")
        appState.movePinnedChats([d2, d3, d4], fromOffsets: [1], toOffset: 3)
        XCTAssertEqual(appState.pinnedChatOrder.ids(profile: "default"), ["d2", "d4", "d3"])
    }

    func testPinnedOrderMovesSkipNestRowsAndStayAboveRecentChats() {
        // pinned a, its "3 jobs" line, an open job, pinned b, then a recent chat.
        let movable = [true, false, false, true, false]
        let up = PinnedChatOrder.movableOffsets(fromOffsets: [3], toOffset: 1, movable: movable)
        XCTAssertEqual(up?.source, IndexSet([1]))
        XCTAssertEqual(up?.destination, 1, "dropped under a's row, a's nest follows it")
        let down = PinnedChatOrder.movableOffsets(fromOffsets: [0], toOffset: 5, movable: movable)
        XCTAssertEqual(down?.destination, 2, "below the recent chat lands at the end of Pinned")
        XCTAssertNil(PinnedChatOrder.movableOffsets(fromOffsets: [1], toOffset: 0, movable: movable))
    }

    func testPinnedOrderDropsUnpinnedChatsAndSaves() throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var order = PinnedChatOrder()
        order.set(["a", "b", "a", "c"], profile: "default")
        XCTAssertEqual(order.ids(profile: "default"), ["a", "b", "c"])
        order.drop(["b"], profile: "default")
        order.set(["x"], profile: "work")
        order.setMixed([
            PinnedChatOrder.key(profile: "work", id: "x"),
            PinnedChatOrder.key(profile: "default", id: "a"),
            PinnedChatOrder.key(profile: "default", id: "b"),
        ])
        order.save(to: defaults)
        XCTAssertEqual(PinnedChatOrder(defaults: defaults), order)
        order.drop(["b"], profile: "default")
        XCTAssertEqual(order.mixed.count, 2, "an unpinned chat leaves All's order too")
        order.forget(profile: "work")
        order.drop(["a", "c"], profile: "default")
        XCTAssertTrue(order.isEmpty)
        order.save(to: defaults)
        XCTAssertNil(defaults.object(forKey: PinnedChatOrder.storageKey))
        XCTAssertNil(defaults.object(forKey: PinnedChatOrder.mixedStorageKey))
    }

    @MainActor
    func testCombinedDashboardsPinnedOrderInterleavesAndPersistsAcrossSwitches() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        appState.profiles = ["default"]
        appState.allProfilesChatsSettings[dashboard: mac.id].isOn = true

        func chat(_ id: String, profile: String = "default", dashboard: UUID? = nil, pinned: Bool? = true) -> SessionSummary {
            var row = SessionSummary(
                id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "now",
                profile: profile, source: .chat, isActive: false, isArchived: false, lineageRootId: nil
            )
            row.isPinned = pinned
            row.combinedDashboardID = dashboard
            return row
        }

        let m1 = chat("m1", profile: "default", dashboard: nil, pinned: true)
        let m2 = chat("m2", profile: "default", dashboard: nil, pinned: true)
        let v1 = chat("v1", profile: "mira", dashboard: vps.id, pinned: true)
        let v2 = chat("v2", profile: "mira", dashboard: vps.id, pinned: true)
        let vUnpinned = chat("v3", profile: "mira", dashboard: vps.id, pinned: false)

        // Far combined dashboard rows reflect their own host's pinned flag.
        XCTAssertTrue(appState.isSessionPinned(v1))
        XCTAssertFalse(appState.isSessionPinned(vUnpinned))

        // Dragging v2 to the top updates combinedPinnedChatOrder and VPS's own per-profile order.
        appState.movePinnedChats([m1, m2, v1, v2], fromOffsets: [3], toOffset: 0)
        XCTAssertEqual(appState.arrangePinned([m1, m2, v1, v2], session: { $0 }).map(\.id), ["v2", "m1", "m2", "v1"])
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v2", "v1"])
        XCTAssertEqual(appState.pinnedChatOrder.ids(profile: "default"), ["m1", "m2"])

        // Switching active dashboard to VPS keeps the exact same combined Pinned order.
        let fromVPSRegistry = SavedDashboardRegistry(activeDashboardID: vps.id, dashboards: [mac, vps])
        let afterSwitch = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: fromVPSRegistry)
        afterSwitch.profiles = ["default", "mira"]
        afterSwitch.allProfilesChatsSettings[dashboard: vps.id].isOn = true
        let switchedRows = [
            chat("m1", profile: "default", dashboard: mac.id, pinned: true),
            chat("m2", profile: "default", dashboard: mac.id, pinned: true),
            chat("v1", profile: "mira", dashboard: nil, pinned: true),
            chat("v2", profile: "mira", dashboard: nil, pinned: true),
        ]
        XCTAssertEqual(afterSwitch.arrangePinned(switchedRows, session: { $0 }).map(\.id), ["v2", "m1", "m2", "v1"])

        // Without a live kept bridge, far pin toggle refuses without mutating the row and notifies the user.
        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        appState.combinedDashboardChats[vps.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge),
            profiles: ["mira"],
            sessions: [v1, v2, vUnpinned],
            at: Date()
        )
        appState.toggleSessionPinned(v2)
        XCTAssertEqual(appState.combinedDashboardChats[vps.id]?.sessions.first(where: { $0.id == "v2" })?.isPinned, true)
        XCTAssertEqual(appState.pinSyncNotice?.message, AppLocalization.string("Reconnect to Hermes to change this conversation."))
        appState.pinSyncNotice = nil

        // With a live kept bridge, unpinning updates optimistically, shields against stale rows while in flight,
        // and drops the chat from both its dashboard's order and the combined order once the host answers 200.
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge,
            connection: connection,
            keptAt: Date()
        )
        kept.runtime.sessions = [v1, v2, vUnpinned]
        appState.keptDashboardRuntimes[vps.id] = kept
        appState.toggleSessionPinned(v2)
        XCTAssertEqual(appState.combinedDashboardChats[vps.id]?.sessions.first(where: { $0.id == "v2" })?.isPinned, false)
        XCTAssertEqual(kept.runtime.sessions.first(where: { $0.id == "v2" })?.isPinned, false)
        // A stale row carrying isPinned == true still reads unpinned while the write is pending.
        XCTAssertFalse(appState.isSessionPinned(v2))
        // A list read that stored the host's old pinned flag can't keep the
        // unpinned chat's rank once the host accepts the unpin.
        appState.keepFarRowPinned(v2, profile: "mira", in: vps.id, pinned: true)
        try await farHeld.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await farHeld.answer(["ok": true], toPathEnding: "/api/sessions/v2", status: 200)
        await appState.hostPinWriteChain?.value
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v1"])
        XCTAssertFalse(appState.combinedPinnedChatOrder.contains { $0.hasSuffix("\u{1F}v2") })

        // Dropping the combined group below two clears the local combined Pinned order.
        var solo = appState.savedDashboardRegistry
        solo.dashboards[1].combined = false
        appState.savedDashboardRegistry = solo
        appState.pruneCombinedPinnedChatOrder()
        XCTAssertTrue(appState.combinedPinnedChatOrder.isEmpty)
        XCTAssertNil(defaults.object(forKey: PinnedChatOrder.combinedMixedStorageKey))
    }

    @MainActor
    func testFarPinnedChatFailureRevertsAndOrderSyncRoundTrips() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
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

        var v1 = SessionSummary(
            id: "v1", alternateIds: [], title: "v1", model: "Hermes", updatedLabel: "now",
            profile: "mira", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        v1.isPinned = true
        v1.combinedDashboardID = vps.id
        var v2 = v1
        v2 = SessionSummary(
            id: "v2", alternateIds: [], title: "v2", model: "Hermes", updatedLabel: "now",
            profile: "mira", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        v2.isPinned = true
        v2.combinedDashboardID = vps.id
        kept.runtime.sessions = [v1, v2]
        appState.combinedDashboardChats[vps.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge),
            profiles: ["mira"],
            sessions: [v1, v2],
            at: Date()
        )
        appState.setFarPinnedChatOrder(["v2", "v1"], dashboardID: vps.id, profile: "mira", syncToHost: false)

        // 1. A 500 failure reverts the optimistic unpin, preserves the saved order, and shows a far-specific notice.
        appState.toggleSessionPinned(v2)
        XCTAssertEqual(appState.combinedDashboardChats[vps.id]?.sessions.first(where: { $0.id == "v2" })?.isPinned, false)
        try await farHeld.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await farHeld.answer(["detail": "server error"], toPathEnding: "/api/sessions/v2", status: 500)
        await appState.hostPinWriteChain?.value
        XCTAssertEqual(appState.combinedDashboardChats[vps.id]?.sessions.first(where: { $0.id == "v2" })?.isPinned, true)
        XCTAssertEqual(kept.runtime.sessions.first(where: { $0.id == "v2" })?.isPinned, true)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v2", "v1"])
        let notice = try XCTUnwrap(appState.pinSyncNotice?.message)
        XCTAssertTrue(notice.contains("VPS"), "failure notice names the owning dashboard: \(notice)")
        XCTAssertFalse(notice.contains("iPhone only"), "reverted far write must not claim phone-only pin: \(notice)")
        appState.pinSyncNotice = nil

        // 2. A 404 drops the gone chat's pin state and order quietly without a failure notice.
        appState.toggleSessionPinned(v2)
        try await farHeld.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await farHeld.answer(["detail": "not found"], toPathEnding: "/api/sessions/v2", status: 404)
        await appState.hostPinWriteChain?.value
        XCTAssertEqual(appState.combinedDashboardChats[vps.id]?.sessions.first(where: { $0.id == "v2" })?.isPinned, false)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v1"])
        XCTAssertNil(appState.pinSyncNotice)

        // The 404 drop queued a PUT of the remaining order. Acknowledge it (and
        // let its retry marker clear) before the reads below, which would
        // otherwise resend it instead of reading the host's copy.
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        for _ in 0..<1_000 where !appState.farPinnedOrderUploads.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(appState.farPinnedOrderUploads.isEmpty)

        // 3. readFarPinnedChatOrders retries after a transient failure and applies explicit NSNull clearing cached order.
        var readAttempt = 0
        appState.keptDashboardJSONReader = { _, _ in
            readAttempt += 1
            if readAttempt == 1 {
                throw URLError(.timedOut)
            }
            if readAttempt == 2 {
                return ["values": ["chats.pinned_order": ["value": ["v1", "v2"]]]]
            }
            return ["values": ["chats.pinned_order": ["value": NSNull()]]]
        }
        await appState.readFarPinnedChatOrders(dashboardID: vps.id, bridge: farHeld.bridge, profiles: ["mira"])
        XCTAssertEqual(readAttempt, 1)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v1"])

        await appState.readFarPinnedChatOrders(dashboardID: vps.id, bridge: farHeld.bridge, profiles: ["mira"])
        XCTAssertEqual(readAttempt, 2)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v1", "v2"])

        // Dropping the bridge clears the per-bridge read marker, allowing a fresh read that clears on NSNull.
        appState.farPinnedOrderReadBridges.removeAll()
        await appState.readFarPinnedChatOrders(dashboardID: vps.id, bridge: farHeld.bridge, profiles: ["mira"])
        XCTAssertEqual(readAttempt, 3)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), [])

        // 4. setFarPinnedChatOrder syncs PUT chats.pinned_order to the owning host.
        appState.setFarPinnedChatOrder(["v2", "v1"], dashboardID: vps.id, profile: "mira")
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        for _ in 0..<1_000 where !appState.farPinnedOrderUploads.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let put = try XCTUnwrap(farHeld.sent.last(where: { $0.method == "PUT" && $0.path.hasSuffix(SyncedPreferencesEngine.path) }))
        let body = try XCTUnwrap(put.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let changes = try XCTUnwrap(body["changes"] as? [String: Any])
        XCTAssertEqual(changes["chats.pinned_order"] as? [String], ["v2", "v1"])
    }

    /// Desktop#1427 review: a failed `chats.pinned_order` upload is kept and
    /// retried before the next read, so the host's older copy never overwrites
    /// the newer local order, and an acknowledged reorder counts as read.
    @MainActor
    func testFarPinnedOrderUploadRetriesAfterFailureBeforeReading() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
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

        appState.setFarPinnedChatOrder(["v2", "v1"], dashboardID: vps.id, profile: "mira")
        XCTAssertEqual(appState.farPinnedOrderUploads.count, 1)

        // The first upload fails; the local order stays and the host's copy is
        // still owed the newer one.
        try await farHeld.answer(["detail": "server error"], toPathEnding: SyncedPreferencesEngine.path, status: 500)
        XCTAssertEqual(appState.farPinnedOrderUploads.count, 1)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v2", "v1"])

        // The next read sends the pending order first rather than reading the
        // host's older copy.
        var reads = 0
        appState.keptDashboardJSONReader = { _, _ in
            reads += 1
            return ["values": ["chats.pinned_order": ["value": ["v1", "v2"]]]]
        }
        let read = Task {
            await appState.readFarPinnedChatOrders(dashboardID: vps.id, bridge: farHeld.bridge, profiles: ["mira"])
        }
        try await farHeld.waitForRequests(2)
        XCTAssertEqual(reads, 0, "the pending upload goes before the host's older copy is read")
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        await read.value
        for _ in 0..<1_000 where !appState.farPinnedOrderUploads.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(appState.farPinnedOrderUploads.isEmpty)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v2", "v1"])

        // An acknowledged reorder counts as read for this kept bridge.
        await appState.readFarPinnedChatOrders(dashboardID: vps.id, bridge: farHeld.bridge, profiles: ["mira"])
        XCTAssertEqual(reads, 0)

        // A later failed upload still retries even though this bridge already
        // read the profile, and a refresh includes that profile with no pinned
        // chat left to name it.
        appState.setFarPinnedChatOrder(["v1"], dashboardID: vps.id, profile: "mira")
        try await farHeld.answer(["detail": "server error"], toPathEnding: SyncedPreferencesEngine.path, status: 500)
        XCTAssertEqual(
            appState.farPinnedOrderUploadProfiles(dashboardID: vps.id, among: ["default", "mira"]),
            ["mira"]
        )
        let retry = Task {
            await appState.readFarPinnedChatOrders(dashboardID: vps.id, bridge: farHeld.bridge, profiles: ["mira"])
        }
        try await farHeld.waitForRequests(4)
        XCTAssertEqual(reads, 0)
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        await retry.value
        for _ in 0..<1_000 where !appState.farPinnedOrderUploads.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(appState.farPinnedOrderUploads.isEmpty)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["v1"])
    }

    /// Desktop#1427 review: an unpin accepted by the host, followed by a
    /// re-pin the host then refuses, leaves the chat unpinned and gives up its
    /// saved rank, so a later pin puts it on top.
    @MainActor
    func testAFailedRepinAfterAnAcceptedUnpinDropsTheSavedRank() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)

        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        let kept = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge,
            connection: connection,
            keptAt: Date()
        )
        appState.keptDashboardRuntimes[vps.id] = kept

        func chat(_ id: String) -> SessionSummary {
            var row = SessionSummary(
                id: id, alternateIds: [], title: id, model: "Hermes", updatedLabel: "now",
                profile: "mira", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
            )
            row.isPinned = true
            row.combinedDashboardID = vps.id
            return row
        }
        let a = chat("a"), b = chat("b")
        kept.runtime.sessions = [a, b]
        appState.combinedDashboardChats[vps.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(farHeld.bridge),
            profiles: ["mira"],
            sessions: [a, b],
            at: Date()
        )
        appState.setFarPinnedChatOrder(["a", "b"], dashboardID: vps.id, profile: "mira", syncToHost: false)

        appState.toggleSessionPinned(a)
        appState.toggleSessionPinned(a)

        // The unpin lands first.
        try await farHeld.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await farHeld.answer(["ok": true], toPathEnding: "/api/sessions/a", status: 200)
        // The re-pin then fails.
        try await farHeld.answer([:], toPathEnding: "/mutation-snapshot", status: 200)
        try await farHeld.answer(["detail": "server error"], toPathEnding: "/api/sessions/a", status: 500)
        await appState.hostPinWriteChain?.value

        XCTAssertEqual(appState.combinedDashboardChats[vps.id]?.sessions.first(where: { $0.id == "a" })?.isPinned, false)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["b"])
    }

    /// Desktop#1427 review: the generation restarts after a forget, so an
    /// upload from the old lifecycle must not clear the new lifecycle's marker.
    @MainActor
    func testAnOldLifecyclesOrderAcknowledgmentDoesNotClearANewOne() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        appState.syncedPreferences.setEnabled(true)

        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge,
            connection: connection,
            keptAt: Date()
        )

        // Upload A belongs to the dashboard's first lifecycle.
        appState.setFarPinnedChatOrder(["b", "a"], dashboardID: vps.id, profile: "mira")
        try await farHeld.waitForRequests(1)

        // Forgotten and back on a new connection, its next order reuses
        // generation 1 in the new lifecycle.
        appState.forgetCombinedDashboardLists(vps.id)
        let replacementHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in replacementHeld.shutdown() }
        let replacementConnection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held-2")
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: replacementConnection, profile: "default"),
            bridge: replacementHeld.bridge,
            connection: replacementConnection,
            keptAt: Date()
        )
        appState.setFarPinnedChatOrder(["a", "b"], dashboardID: vps.id, profile: "mira")
        try await replacementHeld.waitForRequests(1)

        // The old lifecycle's answer arrives while the new order is pending.
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(appState.farPinnedOrderUploads.isEmpty, "the old lifecycle's answer can't clear the new order")

        try await replacementHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        for _ in 0..<1_000 where !appState.farPinnedOrderUploads.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(appState.farPinnedOrderUploads.isEmpty)
        XCTAssertEqual(appState.pinnedChatOrder(forDashboard: vps.id).ids(profile: "mira"), ["a", "b"])
    }

    /// Desktop#1427 review: rapid reorders upload one at a time, oldest first,
    /// so the owning host can't keep an older order after a newer one.
    @MainActor
    func testFarPinnedOrderUploadsReachTheHostInOrder() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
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
        appState.keptDashboardRuntimes[vps.id] = kept

        // The second order is the same contents as the third: the first
        // acknowledgment must not clear the marker for the later ones.
        appState.setFarPinnedChatOrder(["a", "b"], dashboardID: vps.id, profile: "mira")
        appState.setFarPinnedChatOrder(["b", "a"], dashboardID: vps.id, profile: "mira")
        appState.setFarPinnedChatOrder(["a", "b"], dashboardID: vps.id, profile: "mira")

        try await farHeld.waitForRequests(1)
        for _ in 0..<20 where farHeld.sent.count == 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(farHeld.sent.count, 1, "the second upload waits for the first")

        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        XCTAssertFalse(appState.farPinnedOrderUploads.isEmpty, "an older upload's answer doesn't clear the latest")
        try await farHeld.waitForRequests(2)
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        XCTAssertFalse(appState.farPinnedOrderUploads.isEmpty)
        try await farHeld.waitForRequests(3)
        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        for _ in 0..<1_000 where !appState.farPinnedOrderUploads.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        let orders = try farHeld.sent
            .filter { $0.method == "PUT" && $0.path.hasSuffix(SyncedPreferencesEngine.path) }
            .map { put -> [String] in
                let body = try XCTUnwrap(put.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
                let changes = try XCTUnwrap(body["changes"] as? [String: Any])
                return try XCTUnwrap(changes["chats.pinned_order"] as? [String])
            }
        XCTAssertEqual(orders, [["a", "b"], ["b", "a"], ["a", "b"]])
    }

    /// Desktop#1427 review: an upload queued behind another for a dashboard
    /// that's then forgotten never sends through its replacement connection.
    @MainActor
    func testQueuedFarPinnedOrderUploadsStopAfterItsDashboardIsForgotten() async throws {
        let suite = "PinnedChatOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.example", combined: true)
        let vps = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.example", combined: true)
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        appState.syncedPreferences.setEnabled(true)

        let farHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in farHeld.shutdown() }
        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held")
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: connection, profile: "default"),
            bridge: farHeld.bridge,
            connection: connection,
            keptAt: Date()
        )

        appState.setFarPinnedChatOrder(["b", "a"], dashboardID: vps.id, profile: "mira")
        appState.setFarPinnedChatOrder(["a", "b"], dashboardID: vps.id, profile: "mira")
        try await farHeld.waitForRequests(1)

        // It's forgotten and comes back on a new connection while its first
        // upload is still out.
        appState.forgetCombinedDashboardLists(vps.id)
        let replacementHeld = HeldDashboardRequests(baseURL: vps.normalizedURL)
        addTeardownBlock { @MainActor in replacementHeld.shutdown() }
        let replacementConnection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "held-2")
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: HermesClient(connection: replacementConnection, profile: "default"),
            bridge: replacementHeld.bridge,
            connection: replacementConnection,
            keptAt: Date()
        )

        try await farHeld.answer(["ok": true], toPathEnding: SyncedPreferencesEngine.path, status: 200)
        for _ in 0..<20 where farHeld.sent.count == 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(farHeld.sent.count, 1)
        XCTAssertTrue(replacementHeld.sent.isEmpty, "the forgotten lifecycle's queued upload sends nothing")
        XCTAssertTrue(appState.farPinnedOrderUploads.isEmpty, "its pending order went with it")
    }
}
