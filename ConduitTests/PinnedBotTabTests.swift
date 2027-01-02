import XCTest
@testable import Conduit

final class PinnedBotTabTests: XCTestCase {
    private func makeBot(
        name: String,
        displayName: String? = nil,
        canonicalID: String = "canon",
        resolvedID: String = "live",
        lastActive: Double? = nil,
        hidden: Bool = false
    ) -> BotProfile {
        BotProfile(
            name: name,
            botTitle: nil,
            displayName: displayName ?? name.capitalized,
            profileDescription: "",
            model: nil,
            provider: nil,
            hasAvatar: false,
            isPinned: false,
            isHiddenByMeta: hidden,
            appearanceColor: nil,
            canonicalSession: BotCanonicalSession(
                id: canonicalID,
                resolvedID: resolvedID,
                lastActive: lastActive,
                preview: nil
            ),
            lastActive: lastActive
        )
    }

    // MARK: - V2Tab & V2TabLayout

    func testPinnedBotTabMetadataAndOptionalDefaults() {
        XCTAssertEqual(V2Tab.pinnedBot.rawValue, "pinnedBot")
        XCTAssertEqual(V2Tab.pinnedBot.symbol, "face.smiling")
        XCTAssertEqual(V2Tab.pinnedBot.customImageName, "PinnedBotTabIcon")
        XCTAssertEqual(V2Tab.pinnedBot.title, AppLocalization.string("Pinned Bot"))
        XCTAssertFalse(V2Tab.pinnedBot.isPage)
        XCTAssertFalse(V2Tab.chatTabs.contains(.pinnedBot))
        XCTAssertEqual(V2Tab.conversationTab(selected: .pinnedBot, isBotsChat: false), .chats)
        XCTAssertEqual(V2Tab.conversationTab(selected: .pinnedBot, isBotsChat: true), .chats)

        XCTAssertTrue(V2TabLayout.optional.contains(.pinnedBot))
        XCTAssertTrue(V2TabLayout.standard.isHidden(.pinnedBot))
        XCTAssertEqual(V2TabLayout.mostShown, 5)
        XCTAssertLessThan(
            V2TabLayout.allTabs.firstIndex(of: .pinnedBot) ?? Int.max,
            V2TabLayout.allTabs.firstIndex(of: .settings) ?? 0
        )
    }

    func testPinnedBotTabCanBeEnabledWithinCapAndMovedFirst() {
        var layout = V2TabLayout.standard
        // Bar is already at 5 tabs; cannot turn on until one gives way.
        XCTAssertFalse(layout.canShow(.pinnedBot))
        layout.setHidden(.tasks, true)
        XCTAssertTrue(layout.canShow(.pinnedBot))
        layout.setHidden(.pinnedBot, false)
        XCTAssertEqual(layout.shown, [.bots, .chats, .places, .pinnedBot, .settings])

        // Reordering `.pinnedBot` to 1st makes Conduit launch directly on it.
        if let index = layout.order.firstIndex(of: .pinnedBot) {
            layout.move(fromOffsets: IndexSet(integer: index), toOffset: 0)
        }
        XCTAssertEqual(layout.first, .pinnedBot)
        XCTAssertEqual(V2TabLayout(stored: layout.stored), layout)

        layout.reset()
        XCTAssertTrue(layout.isHidden(.pinnedBot))
    }

    // MARK: - PinnedBotStore persistence & resolution

    @MainActor
    func testPinnedBotStorePersistsPerDashboardAndUnpins() {
        let defaults = makeScratchDefaults("persist")
        let store = PinnedBotStore(defaults: defaults)
        let dashA = UUID()
        let dashB = UUID()
        let combinedC = UUID()

        XCTAssertNil(store.selection(for: dashA))
        XCTAssertFalse(store.isPinned(profileName: "atlas", for: dashA))

        store.pin(profileName: "atlas", botDashboardID: nil, for: dashA)
        store.pin(profileName: "nova", botDashboardID: combinedC, for: dashB)

        XCTAssertEqual(store.selection(for: dashA), PinnedBotSelection(dashboardID: nil, profileName: "atlas"))
        XCTAssertEqual(store.selection(for: dashB), PinnedBotSelection(dashboardID: combinedC, profileName: "nova"))
        XCTAssertTrue(store.isPinned(profileName: "ATLAS", botDashboardID: nil, for: dashA))
        XCTAssertTrue(store.isPinned(profileName: "atlas", botDashboardID: dashA, for: dashA))
        XCTAssertTrue(store.isPinned(profileName: "nova", botDashboardID: combinedC, for: dashB))
        XCTAssertFalse(store.isPinned(profileName: "nova", botDashboardID: nil, for: dashB))

        // Reloading from UserDefaults preserves selections across instances.
        let reloaded = PinnedBotStore(defaults: defaults)
        XCTAssertEqual(reloaded.selection(for: dashA), PinnedBotSelection(dashboardID: nil, profileName: "atlas"))
        XCTAssertEqual(reloaded.selection(for: dashB), PinnedBotSelection(dashboardID: combinedC, profileName: "nova"))

        // Unpinning one dashboard leaves others intact.
        store.unpin(for: dashA)
        XCTAssertNil(store.selection(for: dashA))
        XCTAssertEqual(store.selection(for: dashB), PinnedBotSelection(dashboardID: combinedC, profileName: "nova"))
    }

    func testPinnedBotResolutionDefaultFallbackAndDeletedStates() {
        let dashA = UUID()
        let dashB = UUID()
        let defaultBot = makeBot(name: "default", displayName: "Hermes")
        let atlas = makeBot(name: "atlas")
        let farBot = makeBot(name: "nova")

        // Unpinned falls back to "default" when present.
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: nil,
                activeDashboardID: dashA,
                ownRoster: [atlas, defaultBot],
                ownRosterLoaded: true
            ),
            .bot(defaultBot, dashboardID: nil)
        )

        // Unpinned without "default" stays pending (never falsely deleted).
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: nil,
                activeDashboardID: dashA,
                ownRoster: [atlas],
                ownRosterLoaded: true
            ),
            .pending(.fallback)
        )

        // Explicit pin matched case-insensitively on active dashboard.
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: PinnedBotSelection(dashboardID: nil, profileName: "ATLAS"),
                activeDashboardID: dashA,
                ownRoster: [defaultBot, atlas],
                ownRosterLoaded: true
            ),
            .bot(atlas, dashboardID: nil)
        )

        // Explicit pin missing before roster loads is `.pending`.
        let ghost = PinnedBotSelection(dashboardID: nil, profileName: "ghost")
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: ghost,
                activeDashboardID: dashA,
                ownRoster: [],
                ownRosterLoaded: false
            ),
            .pending(ghost)
        )

        // Explicit pin missing after roster loads is `.deleted(name:)`.
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: ghost,
                activeDashboardID: dashA,
                ownRoster: [defaultBot, atlas],
                ownRosterLoaded: true
            ),
            .deleted(name: "ghost")
        )

        // Combined dashboard bot resolves when present in combined roster.
        let farSelection = PinnedBotSelection(dashboardID: dashB, profileName: "nova")
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: farSelection,
                activeDashboardID: dashA,
                ownRoster: [defaultBot],
                ownRosterLoaded: true,
                combinedRosters: [dashB: [farBot]],
                loadedCombinedDashboardIDs: [dashB],
                availableCombinedDashboardIDs: [dashB]
            ),
            .bot(farBot, dashboardID: dashB)
        )

        // Combined dashboard bot missing after its roster loads reports `.deleted(name:)`.
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: farSelection,
                activeDashboardID: dashA,
                ownRoster: [defaultBot],
                ownRosterLoaded: true,
                combinedRosters: [dashB: [atlas]],
                loadedCombinedDashboardIDs: [dashB],
                availableCombinedDashboardIDs: [dashB]
            ),
            .deleted(name: "nova")
        )

        // Combined dashboard removed from combined group also reports `.deleted(name:)`.
        XCTAssertEqual(
            PinnedBotStore.resolve(
                selection: farSelection,
                activeDashboardID: dashA,
                ownRoster: [defaultBot],
                ownRosterLoaded: true,
                combinedRosters: [:],
                loadedCombinedDashboardIDs: [],
                availableCombinedDashboardIDs: []
            ),
            .deleted(name: "nova")
        )
    }

    // MARK: - Floating tab bar, chatVoiceBeside & clearance

    func testFloatingBarAndVoiceButtonLogicForPinnedBotTab() {
        // Resting on iPhone: floating bar shows, chat voice button steps aside, clearance applied.
        XCTAssertTrue(V2PinnedBotBarLayout.showsFloatingTabBar(
            hasStatusStrip: false,
            selectedTab: .pinnedBot,
            split: false,
            listSetAside: false,
            conversationVisible: false,
            pulseVisible: false,
            pinnedBotShowsChat: true,
            pinnedComposerActive: false
        ))
        XCTAssertTrue(V2PinnedBotBarLayout.hasChatVoiceBeside(
            selectedTab: .pinnedBot,
            split: false,
            path: [],
            inRoom: false,
            pinnedBotShowsChat: true,
            roundButtonBeside: true
        ))
        XCTAssertEqual(
            V2PinnedBotBarLayout.pinnedConversationClearance(
                tabBarHeight: 62,
                hasStatusStrip: false,
                pinnedBotShowsChat: true,
                pinnedComposerActive: false
            ),
            62
        )

        // Composer expands / keyboard opens: floating bar hides and clearance drops to 0.
        XCTAssertFalse(V2PinnedBotBarLayout.showsFloatingTabBar(
            hasStatusStrip: false,
            selectedTab: .pinnedBot,
            split: false,
            listSetAside: false,
            conversationVisible: false,
            pulseVisible: false,
            pinnedBotShowsChat: true,
            pinnedComposerActive: true
        ))
        XCTAssertFalse(V2PinnedBotBarLayout.showsFloatingTabBar(
            hasStatusStrip: false,
            selectedTab: .pinnedBot,
            split: true,
            listSetAside: false,
            conversationVisible: false,
            pulseVisible: false,
            pinnedBotShowsChat: true,
            pinnedComposerActive: true
        ))
        XCTAssertEqual(
            V2PinnedBotBarLayout.pinnedConversationClearance(
                tabBarHeight: 62,
                hasStatusStrip: false,
                pinnedBotShowsChat: true,
                pinnedComposerActive: true
            ),
            0
        )

        // Deleted-bot empty state: floating bar stays up, voice button stays visible, clearance kept.
        XCTAssertTrue(V2PinnedBotBarLayout.showsFloatingTabBar(
            hasStatusStrip: false,
            selectedTab: .pinnedBot,
            split: false,
            listSetAside: false,
            conversationVisible: false,
            pulseVisible: false,
            pinnedBotShowsChat: false,
            pinnedComposerActive: true
        ))
        XCTAssertEqual(
            V2PinnedBotBarLayout.pinnedConversationClearance(
                tabBarHeight: 62,
                hasStatusStrip: false,
                pinnedBotShowsChat: false,
                pinnedComposerActive: true
            ),
            62
        )
        XCTAssertFalse(V2PinnedBotBarLayout.hasChatVoiceBeside(
            selectedTab: .pinnedBot,
            split: false,
            path: [],
            inRoom: false,
            pinnedBotShowsChat: false,
            roundButtonBeside: true
        ))

        // On Mac (no round voice button beside composer), chatVoiceBeside is false.
        XCTAssertFalse(V2PinnedBotBarLayout.hasChatVoiceBeside(
            selectedTab: .pinnedBot,
            split: true,
            path: [],
            inRoom: false,
            pinnedBotShowsChat: true,
            roundButtonBeside: false
        ))

        // On iPhone Duo (status strip present), floating bar is never shown and clearance is 0.
        XCTAssertFalse(V2PinnedBotBarLayout.showsFloatingTabBar(
            hasStatusStrip: true,
            selectedTab: .pinnedBot,
            split: false,
            listSetAside: false,
            conversationVisible: false,
            pulseVisible: false,
            pinnedBotShowsChat: true,
            pinnedComposerActive: false
        ))
        XCTAssertEqual(
            V2PinnedBotBarLayout.pinnedConversationClearance(
                tabBarHeight: 62,
                hasStatusStrip: true,
                pinnedBotShowsChat: true,
                pinnedComposerActive: false
            ),
            0
        )

        // Voice button padding lifts by tabBarClearance when resting on Pinned Bot.
        XCTAssertEqual(
            V2ConversationScreen.voiceButtonBottomPadding(restingComposerHeight: 48, composerStaysExpanded: false, tabBarClearance: 62),
            V2ConversationScreen.voiceButtonBottomPadding(restingComposerHeight: 48, composerStaysExpanded: false, tabBarClearance: 0) + 62
        )
        XCTAssertFalse(V2SplitLayout.tabBarUnderList(split: true, tab: .pinnedBot))
    }

    // MARK: - TabMark for .pinnedBot

    @MainActor
    func testPinnedBotTabMarksReflectUnreadAndNeedsYou() {
        let defaults = makeScratchDefaults("tabMarks")
        let pinnedStore = PinnedBotStore(defaults: defaults)
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let dashboardID = UUID()
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: dashboardID,
            dashboards: [SavedDashboard(id: dashboardID, label: "Home", normalizedURL: "https://home.example")]
        )
        appState.chatReadStateDashboardID = dashboardID
        appState.isSceneActive = true
        appState.showSidebar = true
        appState.chatReadStateNow = { Date(timeIntervalSince1970: 1_000) }

        let atlas = makeBot(name: "atlas", canonicalID: "atlas-canon", resolvedID: "atlas-live", lastActive: 1_000)
        let defaultBot = makeBot(name: "default", canonicalID: "def-canon", resolvedID: "def-live", lastActive: 1_000)
        appState.botRoster = [defaultBot, atlas]
        appState.seedBotsHomeReadBaselines(bots: appState.botRoster)
        XCTAssertNil(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot])

        // Pin atlas; unread reply on default does NOT light up pinnedBot.
        pinnedStore.pin(profileName: "atlas", for: dashboardID)
        appState.botRoster = [
            makeBot(name: "default", canonicalID: "def-canon", resolvedID: "def-live", lastActive: 1_100),
            atlas
        ]
        XCTAssertNil(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot])

        // Unread reply on atlas lights up `.pinnedBot` as `.unread`.
        appState.botRoster = [
            defaultBot,
            makeBot(name: "atlas", canonicalID: "atlas-canon", resolvedID: "atlas-live", lastActive: 1_200)
        ]
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot], .unread)

        // Ordinary chat wait for atlas does NOT outrank unread on `.pinnedBot`.
        let ordinaryWait = NeedsYouItem(waitID: "w-ordinary", profile: "atlas", kind: .question, sessionIDs: ["regular-chat"])
        appState.needsYou.apply([ordinaryWait], profile: "atlas", dashboardID: dashboardID) { _ in false }
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot], .unread)

        // Bot Chat wait for atlas outranks unread -> `.needsYou`.
        let botChatWait = NeedsYouItem(waitID: "w-bot", profile: "atlas", kind: .approval, sessionIDs: ["atlas-live"])
        appState.needsYou.apply([botChatWait], profile: "atlas", dashboardID: dashboardID) { _ in false }
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot], .needsYou)

        // Workstream wait for atlas also marks `.pinnedBot` as `.needsYou`.
        var workWait = NeedsYouItem(waitID: "w-work", profile: "atlas", kind: .workstream, sessionIDs: ["ws-1"])
        workWait.work = "W1"
        appState.needsYou.apply([workWait], profile: "atlas", dashboardID: dashboardID) { _ in false }
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot], .needsYou)

        // Group room wait does NOT mark `.pinnedBot` as `.needsYou` (falls back to unread).
        let roomWait = NeedsYouItem(waitID: "w-room", profile: "atlas", kind: .approval, sessionIDs: ["x"], roomID: "room-1")
        appState.needsYou.apply([roomWait], profile: "atlas", dashboardID: dashboardID) { _ in false }
        XCTAssertEqual(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot], .unread)

        // Unpin reverts to default bot; default bot has no unread/waits -> nil.
        appState.needsYou.apply([], profile: "atlas", dashboardID: dashboardID) { _ in false }
        pinnedStore.unpin(for: dashboardID)
        XCTAssertNil(appState.currentTabMarks(defaults: defaults, pinnedBotStore: pinnedStore)[.pinnedBot])
    }
}
