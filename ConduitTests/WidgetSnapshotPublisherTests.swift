import XCTest
@testable import Conduit

@MainActor
final class WidgetSnapshotPublisherTests: XCTestCase {
    private var root: URL!
    private var store: WidgetSnapshotStore!
    private var writeCount = 0
    private var reloadCount = 0
    private var publisher: WidgetSnapshotPublisher!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("WidgetSnapshotPublisherTests.\(UUID().uuidString)", isDirectory: true)
        writeCount = 0
        store = WidgetSnapshotStore(directory: root, writeObserver: { [weak self] in self?.writeCount += 1 })
        reloadCount = 0
        publisher = WidgetSnapshotPublisher(store: store) { [weak self] in self?.reloadCount += 1 }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testIdenticalProjectionDoesNotWriteOrReload() throws {
        let value = workspace(dashboard: dashboardA, profile: "work", title: "Report")
        try publisher.publish(value, current: value.id, language: "system")
        let original = try XCTUnwrap(Data(contentsOf: root.appendingPathComponent(WidgetSnapshotStore.filename)))
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(writeCount, 1)

        try publisher.publish(value, current: value.id, language: "system")

        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(writeCount, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(WidgetSnapshotStore.filename)), original)
    }

    func testOfflineKeepsOtherDashboardRecords() throws {
        let first = workspace(dashboard: dashboardA, profile: "work", title: "A")
        let second = workspace(dashboard: dashboardB, profile: "work", title: "B")
        try publisher.publish(first, current: first.id, language: "en")
        try publisher.publish(second, current: nil, language: "en")

        let saved = try XCTUnwrap(store.read())
        XCTAssertEqual(Set(saved.workspaces.map(\.id)), [first.id, second.id])
        XCTAssertEqual(writeCount, 2)
        XCTAssertEqual(reloadCount, 2)
    }

    func testSignOutPurgesOnlyItsDashboard() throws {
        let first = workspace(dashboard: dashboardA, profile: "work", title: "A")
        let second = workspace(dashboard: dashboardB, profile: "work", title: "B")
        try publisher.publish(first, current: first.id, language: "en")
        try publisher.publish(second, current: second.id, language: "en")

        try publisher.remove(dashboardID: dashboardA)

        XCTAssertEqual(store.read()?.workspaces.map(\.id), [second.id])
        XCTAssertEqual(writeCount, 3)
        XCTAssertEqual(reloadCount, 3)
    }

    func testARenamedDashboardIsRelabelledInEveryWorkspaceOfIt() throws {
        let first = workspace(dashboard: dashboardA, profile: "work", title: "A")
        let firstHome = workspace(dashboard: dashboardA, profile: "home", title: "A home")
        let second = workspace(dashboard: dashboardB, profile: "work", title: "B")
        try publisher.publish(first, current: first.id, language: "en")
        try publisher.publish(firstHome, current: firstHome.id, language: "en")
        try publisher.publish(second, current: second.id, language: "en")

        try publisher.relabel(dashboardID: dashboardA, label: "Studio")
        let saved = try XCTUnwrap(store.read())
        XCTAssertEqual(saved.workspaces.first { $0.id == first.id }?.dashboardLabel, "Studio")
        XCTAssertEqual(saved.workspaces.first { $0.id == firstHome.id }?.dashboardLabel, "Studio")
        XCTAssertEqual(saved.workspaces.first { $0.id == second.id }?.dashboardLabel, second.dashboardLabel)
        XCTAssertEqual(saved.workspaces.first { $0.id == first.id }?.choices, first.choices)
        XCTAssertEqual(reloadCount, 4)
        try publisher.relabel(dashboardID: dashboardA, label: "Studio")
        XCTAssertEqual(reloadCount, 4, "the same name writes nothing")
    }

    func testAuthoritativeProfileRemovalPrunesButRefreshFailureDoesNot() throws {
        let first = workspace(dashboard: dashboardA, profile: "work", title: "A")
        let second = workspace(dashboard: dashboardA, profile: "personal", title: "B")
        let otherDashboard = workspace(dashboard: dashboardB, profile: "work", title: "C")
        try publisher.publish(first, current: first.id, language: "en")
        try publisher.publish(second, current: first.id, language: "en")
        try publisher.publish(otherDashboard, current: first.id, language: "en")

        // A refresh that does not produce an authoritative inventory only
        // republishes the known projection; absent profiles remain cached.
        try publisher.publish(first, current: first.id, language: "en")
        XCTAssertTrue(store.read()?.workspaces.contains { $0.id == second.id } == true)

        try publisher.retainProfiles(["work"], dashboardID: dashboardA)

        XCTAssertEqual(Set(store.read()?.workspaces.map(\.id) ?? []), [first.id, otherDashboard.id])
        XCTAssertEqual(reloadCount, 4)
    }

    func testBotDisplayLabelChangeWritesEvenWhenRouteIdentityIsEqual() throws {
        let id = WidgetWorkspaceID(dashboardID: dashboardA, profile: "Atlas")
        let before = WidgetConversationReference(kind: .bot, scopeProfile: "Atlas", botName: "Atlas", botLabel: "Research", sessionID: "canonical", isUnverified: false)
        let after = WidgetConversationReference(kind: .bot, scopeProfile: "Atlas", botName: "Atlas", botLabel: "Planner", sessionID: "canonical", isUnverified: false)
        XCTAssertEqual(before, after, "botLabel is display metadata rather than route identity")
        let old = WidgetWorkspaceSnapshot(id: id, dashboardLabel: "D", profileLabel: "Atlas", lastConversation: before, choices: [], recency: 1)
        let updated = WidgetWorkspaceSnapshot(id: id, dashboardLabel: "D", profileLabel: "Atlas", lastConversation: after, choices: [], recency: 1)

        try publisher.publish(old, current: id, language: "en")
        try publisher.publish(updated, current: id, language: "en")

        XCTAssertEqual(store.read()?.workspaces.first?.lastConversation?.botLabel, "Planner")
        XCTAssertEqual(reloadCount, 2)
    }

    func testTheLastBotChatOfAHiddenBotIsNotOffered() {
        func profile(_ name: String, hidden: Bool) -> BotProfile {
            BotProfile(
                name: name, botTitle: nil, displayName: "", profileDescription: "", model: nil, provider: nil,
                hasAvatar: false, isPinned: false, isHiddenByMeta: hidden, appearanceColor: nil,
                canonicalSession: nil, lastActive: nil
            )
        }
        XCTAssertEqual(AppState.hiddenBotNames([profile("atlas", hidden: false), profile("nova", hidden: true)]), ["nova"])
        XCTAssertTrue(AppState.offersLastChat(botName: "atlas", hiddenBots: ["nova"]))
        XCTAssertTrue(AppState.offersLastChat(botName: "atlas", hiddenBots: []))
        XCTAssertFalse(AppState.offersLastChat(botName: "atlas", hiddenBots: ["atlas"]))
        // Folded as profiles are: a link saved as "Atlas" for a bot hidden as "atlas".
        XCTAssertFalse(AppState.offersLastChat(botName: "Atlas", hiddenBots: AppState.hiddenBotNames([profile("atlas", hidden: true)])))
        // A chat that isn't a Bot Chat is always offered.
        XCTAssertTrue(AppState.offersLastChat(botName: nil, hiddenBots: ["atlas"]))
    }

    func testAnotherCombinedDashboardDropsTheLastBotChatOfABotHiddenThere() throws {
        let nova = WidgetConversationReference(kind: .bot, scopeProfile: "default", botName: "nova", botLabel: "Nova",
                                               sessionID: "nova-chat", isUnverified: false)
        let plain = WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                sessionID: "plain", isUnverified: false)
        let before = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: dashboardB, profile: "default"), dashboardLabel: "Studio", profileLabel: "Eric",
            lastConversation: nova,
            choices: [WidgetConversationChoice(reference: nova, title: "Nova", isPinned: false, recency: 5),
                      WidgetConversationChoice(reference: plain, title: "Plain", isPinned: false, recency: 2),
                      // Its Bot Chat stored as a plain chat, before the roster came.
                      WidgetConversationChoice(
                          reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                                 sessionID: "nova-chat", isUnverified: true),
                          title: "Bot Chat", isPinned: false, recency: 4),
                      // Or by the id it runs under.
                      WidgetConversationChoice(
                          reference: WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                                 sessionID: "nova-live", isUnverified: true),
                          title: "Bot Chat", isPinned: false, recency: 3)],
            recency: 5
        )
        func profile(_ name: String) -> BotProfile {
            BotProfile(
                name: name, botTitle: nil, displayName: "", profileDescription: "", model: nil, provider: nil,
                hasAvatar: false, isPinned: false, isHiddenByMeta: true, appearanceColor: nil,
                canonicalSession: BotCanonicalSession(id: "nova-chat", resolvedID: "nova-live", lastActive: 9, preview: nil),
                lastActive: nil
            )
        }
        func build(hidden: Set<String>, unread: Bool) -> WidgetWorkspaceSnapshot? {
            AppState.combinedWidgetWorkspaces(
                dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["default"], sessions: [],
                bots: [], hiddenBots: hidden.map(profile), botsProfile: "default",
                unreadProfiles: unread ? ["default"] : [], previous: [before.id: before]
            ).first
        }
        XCTAssertEqual(build(hidden: [], unread: false)?.lastConversation, nova, "a bot still shown keeps its last chat")
        XCTAssertNil(build(hidden: ["nova"], unread: false)?.lastConversation)
        XCTAssertEqual(build(hidden: [], unread: true), before, "what was stored stands")
        let unread = build(hidden: ["nova"], unread: true)
        XCTAssertNil(unread?.lastConversation)
        XCTAssertEqual(unread?.choices.map(\.reference.sessionID), ["plain"], "nor is its Bot Chat a choice")
        XCTAssertEqual(unread?.recency, 2)

        // Its Bot Chat row, which the roster without it can't place, isn't
        // taken for an ordinary chat of its profile either.
        let row = SessionSummary(id: "nova-chat", alternateIds: [], title: "Nova", model: "model", updatedLabel: "",
                                 lastActivityAt: 5, profile: "nova", source: .chat, isActive: false, isArchived: false)
        let novaProfile = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["nova"], sessions: [row],
            bots: [], hiddenBots: [profile("nova")], botsProfile: "default", previous: [:]
        ).first
        XCTAssertEqual(novaProfile?.choices.isEmpty, true)

        // A last chat stored as a plain chat, padded, is known by its id too;
        // a bot with no canonical chat listed, by the title in its profile.
        let plainLast = WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                    sessionID: " nova-chat ", isUnverified: true)
        let titled = WidgetConversationReference(kind: .dashboard, scopeProfile: "Mira", botName: nil, botLabel: nil,
                                                 sessionID: "mira-chat", isUnverified: true)
        let stored = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: dashboardB, profile: "default"), dashboardLabel: "Studio", profileLabel: "Eric",
            lastConversation: plainLast,
            choices: [WidgetConversationChoice(reference: titled, title: "Bot Chat", isPinned: false, recency: 4),
                      WidgetConversationChoice(reference: plain, title: "Plain", isPinned: false, recency: 2)],
            recency: 4
        )
        let mira = BotProfile(
            name: "mira", botTitle: nil, displayName: "", profileDescription: "", model: nil, provider: nil,
            hasAvatar: false, isPinned: false, isHiddenByMeta: true, appearanceColor: nil,
            canonicalSession: nil, lastActive: nil
        )
        let kept = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["default"], sessions: [],
            bots: [], hiddenBots: [profile("nova"), mira], botsProfile: "default",
            unreadProfiles: ["default"], previous: [stored.id: stored]
        ).first
        XCTAssertNil(kept?.lastConversation)
        XCTAssertEqual(kept?.choices.map(\.reference.sessionID), ["plain"])

        // A last chat that is that titled Bot Chat leaves with it.
        let titledLast = WidgetWorkspaceSnapshot(
            id: stored.id, dashboardLabel: "Studio", profileLabel: "Eric", lastConversation: titled,
            choices: stored.choices, recency: 4
        )
        let left = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["default"], sessions: [],
            bots: [], hiddenBots: [mira], botsProfile: "default",
            unreadProfiles: ["default"], previous: [titledLast.id: titledLast]
        ).first
        XCTAssertNil(left?.lastConversation)
        XCTAssertEqual(left?.choices.map(\.reference.sessionID), ["plain"])

        // An untitled chat whose first message reads the same is a chat like
        // any other, and stays, also while its profile can't be read (#5524).
        var untitled = SessionSummary(id: "mira-chat", alternateIds: [], title: "Bot Chat", model: "model", updatedLabel: "",
                                      lastActivityAt: 5, profile: "Mira", source: .chat, isActive: false, isArchived: false)
        untitled.isUntitled = true
        let read = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["Mira"], sessions: [untitled],
            bots: [], hiddenBots: [mira], botsProfile: "default", previous: [:]
        ).first
        XCTAssertEqual(read?.choices.map(\.reference.sessionID), ["mira-chat"])
        let readBefore = try XCTUnwrap(read)
        let saved = try JSONDecoder().decode(WidgetWorkspaceSnapshot.self, from: JSONEncoder().encode(WidgetWorkspaceSnapshot(
            id: readBefore.id, dashboardLabel: "Studio", profileLabel: "Mira",
            lastConversation: readBefore.choices.first?.reference, choices: readBefore.choices, recency: 5
        )))
        let whileUnread = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["Mira"], sessions: [],
            bots: [], hiddenBots: [mira], botsProfile: "default",
            unreadProfiles: ["Mira"], previous: [saved.id: saved]
        ).first
        XCTAssertEqual(whileUnread?.choices.map(\.reference.sessionID), ["mira-chat"])
        XCTAssertNotNil(whileUnread?.lastConversation)
    }

    /// Guest access stage 2 (#5002 review): a Private guest's chat is neither
    /// another dashboard's last chat nor a choice kept from before, even while
    /// that profile's chats can't be read.
    func testAnotherDashboardsPrivateGuestChatLeavesItsWidgetWorkspace() {
        let dashboard = UUID()
        func reference(_ id: String) -> WidgetConversationReference {
            WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                        sessionID: id, isUnverified: true)
        }
        let stored = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: dashboard, profile: "default"), dashboardLabel: "Studio", profileLabel: "Eric",
            lastConversation: reference("mei-private"),
            choices: [WidgetConversationChoice(reference: reference("mei-private"), title: "Mei's", isPinned: false, recency: 4),
                      WidgetConversationChoice(reference: reference("plain"), title: "Plain", isPinned: false, recency: 2)],
            recency: 4
        )
        let kept = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboard, dashboardLabel: "Studio", profiles: ["default"], sessions: [],
            bots: [], botsProfile: "default", privateSessions: ["mei-private"],
            unreadProfiles: ["default"], previous: [stored.id: stored]
        ).first
        XCTAssertNil(kept?.lastConversation)
        XCTAssertEqual(kept?.choices.map(\.reference.sessionID), ["plain"])
    }

    func testBotReferenceRoundTripPreservesOwnerAndEvidence() throws {
        let original = SessionReference(kind: .bot, scopeProfile: "Atlas", botName: "Atlas", botLabel: "Research", sessionID: "canonical", isUnverified: true)

        let projected = AppState.widgetReference(from: original)
        let restored = AppState.sessionReference(from: projected)

        XCTAssertEqual(restored.kind, .bot)
        XCTAssertEqual(restored.scopeProfile, "Atlas")
        XCTAssertEqual(restored.botName, "Atlas")
        XCTAssertEqual(restored.botLabel, "Research")
        XCTAssertEqual(restored.sessionID, "canonical")
        XCTAssertTrue(restored.isUnverified)
    }

    func testBotEvidenceSurvivesMergeAndAuthoritativePrune() throws {
        let unverified = WidgetConversationReference(kind: .bot, scopeProfile: "Atlas", botName: "Atlas", botLabel: "Research", sessionID: "canonical", isUnverified: true)
        let verified = WidgetConversationReference(kind: .bot, scopeProfile: "Scout", botName: "Scout", botLabel: "Scout", sessionID: "other", isUnverified: false)
        let firstID = WidgetWorkspaceID(dashboardID: dashboardA, profile: "Atlas")
        let otherID = WidgetWorkspaceID(dashboardID: dashboardA, profile: "Scout")
        let retained = WidgetWorkspaceSnapshot(id: firstID, dashboardLabel: "A", profileLabel: "Atlas", lastConversation: unverified, choices: [WidgetConversationChoice(reference: unverified, title: "Research", isPinned: false, recency: 1)], recency: 1)
        let transient = WidgetWorkspaceSnapshot(id: otherID, dashboardLabel: "A", profileLabel: "Scout", lastConversation: verified, choices: [WidgetConversationChoice(reference: verified, title: "Scout", isPinned: false, recency: 2)], recency: 2)

        try publisher.publish(retained, current: firstID, language: "system")
        try publisher.publish(transient, current: firstID, language: "system")
        try publisher.retainProfiles(["Atlas"], dashboardID: dashboardA)

        let saved = try XCTUnwrap(store.read())
        XCTAssertEqual(saved.workspaces.map(\.id), [firstID])
        XCTAssertTrue(saved.workspaces[0].lastConversation?.isUnverified == true)
        XCTAssertTrue(saved.workspaces[0].choices[0].reference.isUnverified)
    }

    func testLanguageSelectionReloadsWithoutInventingSystemLocale() throws {
        let value = workspace(dashboard: dashboardA, profile: "work", title: "Report")
        try publisher.publish(value, current: value.id, language: "system")
        XCTAssertEqual(store.read()?.appLanguage, "system")
        try publisher.publish(value, current: value.id, language: "fr-CA")

        XCTAssertEqual(store.read()?.appLanguage, "fr-CA")
        XCTAssertEqual(reloadCount, 2)
        XCTAssertEqual(AppLanguage.system.rawValue, "system")
    }

    func testAnotherCombinedDashboardsWorkspacesKeepTheCurrentOne() throws {
        let onScreen = workspace(dashboard: dashboardA, profile: "work", title: "A")
        try publisher.publish(onScreen, current: onScreen.id, language: "en")
        let other = workspace(dashboard: dashboardB, profile: "home", title: "B")
        try publisher.publish(others: [other], over: store.read(), language: "en")

        let saved = try XCTUnwrap(store.read())
        XCTAssertEqual(saved.currentWorkspaceID, onScreen.id)
        XCTAssertEqual(Set(saved.workspaces.map(\.id)), [onScreen.id, other.id])
        try publisher.publish(others: [other], over: store.read(), language: "en")
        XCTAssertEqual(writeCount, 2, "the same workspaces again write nothing")
    }

    /// No-switch plan stage 2: another combined dashboard's chats reach
    /// Siri, Spotlight and the widgets from its kept reads, a workspace per
    /// profile, its Bot Chats in the profile a switch there resumes on.
    func testAnotherCombinedDashboardsReadsBecomeAWorkspacePerProfile() {
        func chat(_ id: String, _ profile: String, source: SessionSource = .chat, pinned: Bool? = nil) -> SessionSummary {
            var row = SessionSummary(id: id, alternateIds: [], title: "Title \(id)", model: "model", updatedLabel: "",
                                     lastActivityAt: 5, profile: profile, source: source, isActive: false, isArchived: false)
            row.isPinned = pinned
            return row
        }
        let bot = BotProfile(name: "coder", botTitle: nil, displayName: "Coder", profileDescription: "", model: nil,
                             provider: nil, hasAvatar: false, isPinned: true, isHiddenByMeta: false, appearanceColor: nil,
                             canonicalSession: BotCanonicalSession(id: "bot-chat", resolvedID: nil, lastActive: 9, preview: nil),
                             lastActive: nil)
        // A workstream's tip after a branch, found by its lineage root.
        var branched = chat("tip", "coder")
        branched.lineageRootId = "work"
        let sessions = [chat("a", "default", pinned: true), chat("b", "coder"), chat("bot-chat", "coder"),
                        chat("cron", "default", source: .cron), chat("old", "default"), chat("work", "coder"), branched]
        let earlier = WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil,
                                                  sessionID: "old", isUnverified: false)
        let before = WidgetWorkspaceSnapshot(
            id: WidgetWorkspaceID(dashboardID: dashboardB, profile: "default"), dashboardLabel: "Old name", profileLabel: "Eric",
            lastConversation: earlier, choices: [WidgetConversationChoice(reference: earlier, title: "Old", isPinned: true, recency: 1)],
            recency: 1
        )

        let built = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["default", "coder"], sessions: sessions,
            bots: [bot], workstreamIDs: ["work"], botsProfile: "default", previous: [before.id: before]
        )

        XCTAssertEqual(built.map(\.id.profile), ["default", "coder"])
        let main = built[0]
        XCTAssertEqual(main.dashboardLabel, "Studio")
        XCTAssertEqual(main.profileLabel, "Eric", "the label a visit there gave")
        XCTAssertEqual(main.lastConversation, earlier)
        XCTAssertEqual(Set(main.choices.map(\.reference.sessionID)), ["a", "old", "bot-chat"], "no cron run")
        XCTAssertEqual(main.choices.first { $0.reference.sessionID == "a" }?.isPinned, true, "Hermes' pin")
        XCTAssertEqual(main.choices.first { $0.reference.sessionID == "old" }?.isPinned, true, "the pin it showed")
        XCTAssertEqual(main.choices.first { $0.reference.kind == .bot }?.reference.botName, "coder")
        XCTAssertFalse(main.choices.contains { $0.reference.isUnverified }, "its roster was read")
        let coder = built[1]
        XCTAssertEqual(coder.profileLabel, "Coder")
        XCTAssertEqual(coder.choices.map(\.reference.sessionID), ["b"], "its Bot Chat isn't a chat of its own, nor its workstream")

        let unread = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["default"], sessions: sessions,
            bots: nil, botsProfile: "default", previous: [:]
        )
        XCTAssertTrue(unread[0].choices.allSatisfy { $0.reference.isUnverified && $0.reference.kind == .dashboard })

        // A profile whose chats couldn't be read, with none read before,
        // keeps what the widgets stored; one with nothing stored is built
        // as read (issue 3034).
        let failed = AppState.combinedWidgetWorkspaces(
            dashboardID: dashboardB, dashboardLabel: "Studio", profiles: ["default", "coder"], sessions: [],
            bots: [bot], botsProfile: "default", unreadProfiles: ["default", "coder"], previous: [before.id: before]
        )
        XCTAssertEqual(failed.first { $0.id.profile == "default" }, before, "what was stored stands")
        XCTAssertEqual(failed.first { $0.id.profile == "coder" }?.choices.isEmpty, true)
    }

    func testWidgetReloadDebouncerCoalescesBurstsAndPropagatesBotsChanged() async throws {
        var calls: [Bool] = []
        let debouncer = WidgetReloadDebouncer(delay: 0.05) { botsChanged in
            calls.append(botsChanged)
        }
        debouncer.schedule(botsChanged: false)
        debouncer.schedule(botsChanged: true)
        debouncer.schedule(botsChanged: false)
        XCTAssertTrue(debouncer.isPending)
        XCTAssertEqual(calls, [], "reloads coalesce within the debounce window")

        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(debouncer.isPending)
        XCTAssertEqual(calls, [true], "a single coalesced reload remembers botsChanged == true")

        debouncer.schedule(botsChanged: false)
        debouncer.flushNow()
        XCTAssertEqual(calls, [true, false], "non-bot updates reload without bots")
    }

    func testPublisherDiffsWidgetBotsBeforeMarkingBotsReload() throws {
        var botsFlags: [Bool] = []
        let diffingPublisher = WidgetSnapshotPublisher(store: store, reloadWithBots: { botsFlags.append($0) })
        let id = WidgetWorkspaceID(dashboardID: dashboardA, profile: "default")
        let chatRef = WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil, sessionID: "c1", isUnverified: false)
        let chatRef2 = WidgetConversationReference(kind: .dashboard, scopeProfile: "default", botName: nil, botLabel: nil, sessionID: "c2", isUnverified: false)
        let botRef = WidgetConversationReference(kind: .bot, scopeProfile: "atlas", botName: "atlas", botLabel: "Atlas", sessionID: "b1", isUnverified: false)

        let first = WidgetWorkspaceSnapshot(
            id: id, dashboardLabel: "D", profileLabel: "Default", lastConversation: chatRef,
            choices: [
                WidgetConversationChoice(reference: chatRef, title: "Chat 1", isPinned: false, recency: 1),
                WidgetConversationChoice(reference: botRef, title: "Atlas", isPinned: true, recency: 2),
            ],
            recency: 2
        )
        try diffingPublisher.publish(first, current: id, language: "en")
        XCTAssertEqual(botsFlags, [true], "initial write reloads bots")

        // Adding a plain chat without changing bots skips bots reload.
        let chatAdded = WidgetWorkspaceSnapshot(
            id: id, dashboardLabel: "D", profileLabel: "Default", lastConversation: chatRef2,
            choices: first.choices + [WidgetConversationChoice(reference: chatRef2, title: "Chat 2", isPinned: false, recency: 3)],
            recency: 3
        )
        try diffingPublisher.publish(chatAdded, current: id, language: "en")
        XCTAssertEqual(botsFlags, [true, false], "plain chat changes do not reload bots widget")

        // Changing a bot's recency or pin reloads bots.
        let botMoved = WidgetWorkspaceSnapshot(
            id: id, dashboardLabel: "D", profileLabel: "Default", lastConversation: chatRef2,
            choices: [
                WidgetConversationChoice(reference: chatRef, title: "Chat 1", isPinned: false, recency: 1),
                WidgetConversationChoice(reference: chatRef2, title: "Chat 2", isPinned: false, recency: 3),
                WidgetConversationChoice(reference: botRef, title: "Atlas", isPinned: true, recency: 9),
            ],
            recency: 9
        )
        try diffingPublisher.publish(botMoved, current: id, language: "en")
        XCTAssertEqual(botsFlags, [true, false, true], "bot roster change reloads bots widget")

        // Language change reloads bots too.
        try diffingPublisher.updateLanguage("fr")
        XCTAssertEqual(botsFlags, [true, false, true, true], "language change reloads bots widget")
    }

    private let dashboardA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let dashboardB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private func workspace(dashboard: UUID, profile: String, title: String) -> WidgetWorkspaceSnapshot {
        let id = WidgetWorkspaceID(dashboardID: dashboard, profile: profile)
        let reference = WidgetConversationReference(kind: .dashboard, scopeProfile: profile, botName: nil, botLabel: nil, sessionID: title, isUnverified: false)
        return WidgetWorkspaceSnapshot(
            id: id,
            dashboardLabel: "Dashboard",
            profileLabel: profile,
            lastConversation: reference,
            choices: [WidgetConversationChoice(reference: reference, title: title, isPinned: true, recency: 10)],
            recency: 10
        )
    }
}
