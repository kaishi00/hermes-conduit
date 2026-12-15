//
//  ChatListReturnTests.swift
//  Conduit
//
//  Going Back from a chat to the Chats list. Hermes pushes no catalog
//  changes, so the list reads the catalog again on the way back (RootView
//  calls refreshCatalogAfterLeavingChat when the chat is covered): a
//  conversation started from the compose button shows up once its first
//  turn is stored, without a pull to refresh. The chat just read there
//  doesn't come back with an unread dot for the turn the user watched.
//

import XCTest
@testable import Conduit

@MainActor
final class ChatListReturnTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ChatListReturnTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func row(
        _ id: String,
        profile: String,
        count: Int,
        lastActivityAt: TimeInterval,
        unread: Bool? = nil,
        watermark: Double? = nil,
        alternateIds: [String] = []
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: alternateIds,
            title: id,
            model: "Hermes",
            updatedLabel: "",
            lastActivityAt: lastActivityAt,
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            messageCount: count,
            isUnread: unread,
            readWatermark: watermark,
            lineageRootId: nil
        )
    }

    private func makeAppState(catalog: @escaping () -> [SessionSummary], loads: @escaping () -> Void = {}) -> AppState {
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            sessionCatalogLoader: { _ in
                loads()
                return catalog()
            }
        )
        appState.isConnected = true
        return appState
    }

    /// What Back does: the chat is covered (AppState), and RootView asks
    /// the list to read the catalog again.
    private func goBack(_ appState: AppState) {
        appState.showSidebar = true
        appState.refreshCatalogAfterLeavingChat()
    }

    /// A bridge to a synthetic host that never sends: no page, no cookies.
    private func offlineBridge() -> DashboardTicketBridge {
        let bridge = DashboardTicketBridge(baseURL: "https://hermes.test")
        bridge.webViewCanRun = { false }
        return bridge
    }

    func testBackListsAConversationStartedInTheChat() async {
        let now = Date().timeIntervalSince1970
        var remote: [SessionSummary] = []
        let appState = makeAppState(catalog: { remote })
        let profile = appState.activeProfile
        let older = row("older", profile: profile, count: 4, lastActivityAt: now - 3_600)
        remote = [older]
        appState.sessions = [older]
        // The new chat is on screen; Hermes lists it once its first turn
        // is stored.
        appState.activeSessionId = "new-chat"
        remote = [row("new-chat", profile: profile, count: 2, lastActivityAt: now - 1), older]

        goBack(appState)
        await appState.leaveCatalogRefreshTask?.value

        XCTAssertEqual(appState.activeProfileSessions.map(\.id), ["new-chat", "older"])
        XCTAssertFalse(appState.isSessionUnread(appState.activeProfileSessions[0]))
    }

    func testBackReadsTheCatalogOnlyWhileConnected() async {
        var loadCount = 0
        let appState = makeAppState(catalog: { [] }, loads: { loadCount += 1 })
        appState.isConnected = false
        appState.activeSessionId = "chat"

        goBack(appState)

        XCTAssertNil(appState.leaveCatalogRefreshTask)
        XCTAssertEqual(loadCount, 0)
    }

    func testAReturnDuringARefreshAsksForOneMore() async {
        var loadCount = 0
        var appState: AppState!
        appState = makeAppState(catalog: { [] }, loads: {
            loadCount += 1
            // Two more returns while the first read is out: one more read.
            if loadCount == 1 {
                appState.refreshCatalogAfterLeavingChat()
                appState.refreshCatalogAfterLeavingChat()
            }
        })

        appState.refreshCatalogAfterLeavingChat()
        // Asked again before the read started: that read covers it.
        appState.refreshCatalogAfterLeavingChat()
        await appState.leaveCatalogRefreshTask?.value

        XCTAssertEqual(loadCount, 2)
        XCTAssertNil(appState.leaveCatalogRefreshTask)
    }

    /// The reported dot: an older chat, opened and read (its watermark set),
    /// gets a turn while on screen. Hermes then flags it unread because the
    /// turn postdates the watermark, and its count grew past what this
    /// device had seen. Back counts both as read and clears the flag.
    func testBackKeepsTheChatJustReadFreeOfAnUnreadDot() async {
        let now = Date().timeIntervalSince1970
        var remote: [SessionSummary] = []
        let appState = makeAppState(catalog: { remote })
        // Clearing Hermes' flag goes through the dashboard bridge; the
        // synthetic host never answers, and the write is recorded first.
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        let watermark = now - 120
        let read = row("older", profile: profile, count: 4, lastActivityAt: now - 600, unread: false, watermark: watermark)
        remote = [read]
        appState.sessions = [read]
        appState.activeSessionId = "older"

        // A turn runs while the chat is on screen, then the user goes Back.
        let afterTurn = row("older", profile: profile, count: 6, lastActivityAt: now - 1, unread: true, watermark: watermark)
        remote = [afterTurn]
        goBack(appState)
        await appState.leaveCatalogRefreshTask?.value

        let listed = appState.activeProfileSessions.first { $0.id == "older" }
        XCTAssertEqual(listed?.messageCount, 6)
        XCTAssertFalse(appState.isSessionUnread(afterTurn))
        XCTAssertFalse(appState.chatReadState.lastWriteAttempts.isEmpty, "Hermes' flag is cleared, not just hidden")
    }

    /// Mark as read on a chat Hermes never tracked writes its watermark, so
    /// the user's other devices see it read (issue 3492); a gateway without
    /// the flag writes nothing.
    func testMarkAsReadSharesAnUntrackedChatButNotAFlaglessOne() {
        let now = Date().timeIntervalSince1970
        let appState = makeAppState(catalog: { [] })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        let untracked = row("untracked", profile: profile, count: 3, lastActivityAt: now - 60, unread: false)
        let flagless = row("flagless", profile: profile, count: 3, lastActivityAt: now - 60)
        appState.sessions = [untracked, flagless]

        appState.markSessionRead(flagless)
        XCTAssertTrue(appState.chatReadState.lastWriteAttempts.isEmpty)
        appState.markSessionRead(untracked)
        XCTAssertEqual(appState.chatReadState.lastWriteAttempts.count, 1)
        XCTAssertEqual(appState.chatReadState.sharedReads.count, 1)
    }

    /// Mark all read reaches a chat whose dot is only hidden here: Hermes
    /// still flags it, so its read goes to Hermes for the other devices.
    func testMarkAllReadClearsHermesFlagOnAChatOnlyHiddenHere() {
        let now = Date().timeIntervalSince1970
        let appState = makeAppState(catalog: { [] })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        let flagged = row("flagged", profile: profile, count: 3, lastActivityAt: now - 60, unread: true, watermark: now - 600)
        appState.sessions = [flagged]
        appState.updateChatReadState { $0.recordLocalRead(flagged, profile: profile) }
        XCTAssertFalse(appState.isSessionUnread(flagged), "Hidden here")

        appState.markAllSessionsRead()
        XCTAssertEqual(appState.chatReadState.lastWriteAttempts.count, 1)
    }

    /// A mark someone made on purpose (Mark as Unread, here or on Desktop)
    /// is never cleared by the return.
    func testBackLeavesAnExplicitMarkAlone() async {
        let now = Date().timeIntervalSince1970
        var remote: [SessionSummary] = []
        let appState = makeAppState(catalog: { remote })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        let read = row("read", profile: profile, count: 3, lastActivityAt: now - 600)
        remote = [read]
        appState.sessions = [read]
        appState.activeSessionId = "read"

        // Desktop marks it unread (watermark 0) while it is open here.
        remote = [row("read", profile: profile, count: 3, lastActivityAt: now - 600, unread: true, watermark: 0)]
        goBack(appState)
        await appState.leaveCatalogRefreshTask?.value

        XCTAssertTrue(appState.isSessionUnread(remote[0]))
        XCTAssertTrue(appState.chatReadState.lastWriteAttempts.isEmpty)
    }

    /// A list tap on another chat closes the list over the chat open
    /// before, then starts its open: the close doesn't read a reply that
    /// chat got while the list was up, since it never showed, nor does a
    /// listing while the open is on its way or the open failing; from the
    /// failure on, it's the chat on screen again (issue 4390).
    func testATapOnAnotherChatLeavesAReplyThatLandedUnderTheListUnread() async {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer(opening: true)
        // A listing landing while the open is on its way reads nothing either.
        appState.observeChatReadState()
        XCTAssertTrue(appState.isSessionUnread(replied))
        let open = appState.requestOpenSession("other")
        let opened = await open.value
        XCTAssertFalse(opened)

        XCTAssertTrue(appState.isSessionUnread(replied), "The reply it never showed stays unread")
        XCTAssertTrue(appState.chatReadState.lastWriteAttempts.isEmpty)
        XCTAssertNil(appState.chatListClosedForOpen, "The open didn't happen: the chat under the list is on screen again")

        // From its next listing on, what it shows is read.
        appState.observeChatReadState()
        XCTAssertFalse(appState.isSessionUnread(replied))
    }

    /// An open that never says it failed hands the chat under the list back
    /// once it has had its time to land: from then on, what it shows is read
    /// (issue 4390).
    func testAnOpenThatNeverLandsHandsTheChatUnderTheListBack() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        var now = Date()
        appState.chatReadStateNow = { now }
        appState.dismissSidebarDrawer(opening: true)
        appState.observeChatReadState()
        XCTAssertTrue(appState.isSessionUnread(replied), "The open is still on its way")

        XCTAssertFalse(appState.chatListHoldExpired(for: "open"))

        now = now.addingTimeInterval(AppState.chatListHoldSeconds + 1)
        XCTAssertTrue(appState.chatListHoldExpired(for: "open"), "Leaving it counts again")
        appState.observeChatReadState()
        XCTAssertFalse(appState.isSessionUnread(replied), "On screen again, it reads")
    }

    /// A tap on the chat under the list by another of its ids shows it: the
    /// list's hold goes before its open starts (issue 4390).
    func testATapOnTheChatUnderTheListByAnotherIdReleasesTheHold() {
        let now = Date().timeIntervalSince1970
        let appState = makeAppState(catalog: { [] })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        appState.sessions = [row("open", profile: profile, count: 4, lastActivityAt: now - 600, unread: false, watermark: now - 120, alternateIds: ["open-2"])]
        appState.activeSessionId = "open"
        appState.showSidebar = true
        appState.dismissSidebarDrawer(opening: true)
        XCTAssertEqual(appState.chatListClosedForOpen, "open")

        _ = appState.requestOpenSession("open-2")

        XCTAssertNil(appState.chatListClosedForOpen)
    }

    /// An id another listed chat carries too isn't the chat under the list:
    /// a tap on it keeps the hold (issue 4390, leftChatIsChatOnScreen).
    func testATapOnAnIdAnotherChatSharesKeepsTheHold() {
        let now = Date().timeIntervalSince1970
        let appState = makeAppState(catalog: { [] })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        appState.sessions = [
            row("open", profile: profile, count: 4, lastActivityAt: now - 600, unread: false, watermark: now - 120, alternateIds: ["shared"]),
            row("other", profile: profile, count: 2, lastActivityAt: now - 900, unread: false, watermark: now - 900, alternateIds: ["shared"]),
        ]
        appState.activeSessionId = "open"
        appState.showSidebar = true
        appState.dismissSidebarDrawer(opening: true)

        _ = appState.requestOpenSession("shared")

        XCTAssertEqual(appState.chatListClosedForOpen, "open")
        XCTAssertNotNil(appState.chatListClosedForOpenUntil)
        appState.releaseChatListHold()
        XCTAssertNil(appState.chatListClosedForOpenUntil, "The bound goes with the hold")
        XCTAssertNil(appState.chatLeftForList, "Showing again, leaving it counts again")
    }

    /// A resume giving the chat under the list a new id while the tap's
    /// open is on its way keeps it unread: the same conversation, still not
    /// shown (issue 4390).
    func testANewIdForTheChatUnderTheListKeepsItUnread() {
        let now = Date().timeIntervalSince1970
        let appState = makeAppState(catalog: { [] })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        let watermark = now - 120
        let other = row("other", profile: profile, count: 2, lastActivityAt: now - 900, unread: false, watermark: now - 900)
        appState.sessions = [row("open", profile: profile, count: 4, lastActivityAt: now - 600, unread: false, watermark: watermark, alternateIds: ["open-2"]), other]
        appState.activeSessionId = "open"
        appState.showSidebar = true
        let replied = row("open", profile: profile, count: 6, lastActivityAt: now + 60, unread: true, watermark: watermark, alternateIds: ["open-2"])
        appState.sessions = [replied, other]
        appState.dismissSidebarDrawer(opening: true)

        appState.activeSessionId = "open-2"

        XCTAssertTrue(appState.isSessionUnread(replied), "A new id for it isn't it showing")
        XCTAssertEqual(appState.chatListClosedForOpen, "open-2")
        XCTAssertEqual(appState.chatLeftForList, "open-2")
        appState.activeSessionId = "other"
        XCTAssertTrue(appState.isSessionUnread(replied), "Nor does leaving it for the tapped chat read it")
    }

    /// The other chat's open landing leaves the chat under the list once
    /// more (activeSessionId): the list already noted it as left, so the
    /// reply it got under the list stays unread (issue 4390).
    func testTheOpenLandingDoesNotLeaveTheChatUnderTheListAgain() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer(opening: true)
        appState.activeSessionId = "other"

        XCTAssertTrue(appState.isSessionUnread(replied), "Leaving it again doesn't read what it never showed")
        XCTAssertNil(appState.chatLeftForList)
        XCTAssertNil(appState.chatListClosedForOpen)
    }

    /// Issue 4405: the newest Bot Chat open owns the hold on the chat under
    /// the list, so an older open's late end can't hand it back while the
    /// newer one is on its way; the newer one's end does.
    func testOnlyTheNewestBotChatOpenHandsTheChatUnderTheListBack() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.beginOpeningBotChat("atlas")
        appState.showSidebar = true
        appState.beginOpeningBotChat("bolt")
        XCTAssertEqual(appState.chatListHoldOwner, "bolt")

        appState.endOpeningBotChat("atlas")
        XCTAssertEqual(appState.chatListClosedForOpen, "open", "atlas's late end leaves bolt's hold")
        XCTAssertTrue(appState.isSessionUnread(replied))

        appState.endOpeningBotChat("bolt")
        XCTAssertNil(appState.chatListClosedForOpen, "bolt opened nothing: the chat shows again")
        XCTAssertNil(appState.chatListHoldOwner)
    }

    /// Issue 4405: a New Chat still on its way past the hold's bound keeps
    /// the chat under the list unread; once it ends, the bound counts.
    func testANewChatSlowerThanTheBoundKeepsTheHold() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        var now = Date()
        appState.chatReadStateNow = { now }
        appState.dismissSidebarDrawer(opening: true)
        appState.isStartingNewChat = true
        now = now.addingTimeInterval(AppState.chatListHoldSeconds + 1)

        XCTAssertFalse(appState.chatListHoldExpired(for: "open"), "the New Chat hasn't failed, only taken long")
        XCTAssertTrue(appState.chatListHoldsChatOnScreen)
        appState.observeChatReadState()
        XCTAssertTrue(appState.isSessionUnread(replied))

        appState.isStartingNewChat = false
        XCTAssertTrue(appState.chatListHoldExpired(for: "open"))
        XCTAssertFalse(appState.chatListHoldsChatOnScreen)
    }

    /// Issue 4405 (Muse's review): a folder's create, another profile's
    /// switch before one, and a Bot Chat open the shell has placed but not
    /// ended each keep the hold past its bound.
    func testEveryOpenStillOnItsWayKeepsTheHold() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        var now = Date()
        appState.chatReadStateNow = { now }
        appState.dismissSidebarDrawer(opening: true)
        now = now.addingTimeInterval(AppState.chatListHoldSeconds + 1)

        appState.newSessionCreationsInFlight = 1
        XCTAssertFalse(appState.chatListHoldExpired(for: "open"), "a folder's create on its way")
        appState.newSessionCreationsInFlight = 0
        appState.chatListSwitchingOpens = 1
        XCTAssertFalse(appState.chatListHoldExpired(for: "open"), "another profile's switch before its create")
        appState.chatListSwitchingOpens = 0
        appState.botChatMarks["atlas"] = (taps: 1, pushed: true)
        XCTAssertNil(appState.botChatOpening, "the shell placed it")
        XCTAssertFalse(appState.chatListHoldExpired(for: "open"), "its open hasn't ended")
        appState.observeChatReadState()
        XCTAssertTrue(appState.isSessionUnread(replied))

        appState.botChatMarks["atlas"] = nil
        XCTAssertTrue(appState.chatListHoldExpired(for: "open"))
    }

    /// Issue 4405 (Muse's review): an open that settles late hands back
    /// only the hold it closed the list with, never a newer open's.
    func testALateFailedOpenLeavesANewerOpensHold() {
        let (appState, _) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer(opening: true)
        let older = appState.chatListHoldID
        appState.showSidebar = true
        appState.dismissSidebarDrawer(opening: true)
        let newer = appState.chatListHoldID
        XCTAssertNotEqual(older, newer)

        appState.releaseChatListHold(hold: older)
        XCTAssertEqual(appState.chatListClosedForOpen, "open", "the older open's late cleanup leaves the newer hold")
        appState.releaseChatListHold(hold: newer)
        XCTAssertNil(appState.chatListClosedForOpen)
    }

    /// Issue 4405 (Muse's review): a Bot Chat open's late end leaves a hold
    /// a newer, ordinary open made since.
    func testABotChatsLateEndLeavesANewerOrdinaryHold() {
        let (appState, _) = chatWithAReplyUnderTheList()
        appState.beginOpeningBotChat("atlas")
        XCTAssertEqual(appState.chatListHoldOwner, "atlas")
        appState.showSidebar = true
        appState.dismissSidebarDrawer(opening: true)
        XCTAssertNil(appState.chatListHoldOwner)

        appState.endOpeningBotChat("atlas")
        XCTAssertEqual(appState.chatListClosedForOpen, "open", "atlas doesn't own the newer hold")
    }

    /// Issue 4530: a far Bot Chat open from Needs you takes its own hold,
    /// even with the list already down: the list tap's older open settling
    /// late leaves it, and the far open's failure hands the chat back.
    func testAFarOpenAfterAListTapTakesItsOwnHold() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer(opening: true)
        let older = appState.chatListHoldID
        let far = appState.takeChatListHoldForFarOpen()
        XCTAssertNotEqual(older, far)

        appState.releaseChatListHold(hold: older)
        XCTAssertEqual(appState.chatListClosedForOpen, "open", "the list tap's late cleanup leaves the far open's hold")
        XCTAssertTrue(appState.isSessionUnread(replied))
        appState.releaseFarOpenHold(after: nil, hold: far)
        XCTAssertNil(appState.chatListClosedForOpen, "nothing opened: the chat shows again")
    }

    /// Issue 4530: a far open after a Bot Chat tap owns the hold from
    /// there: the Bot Chat's end leaves it, and the far open's own failure
    /// hands it back (the Bot Chat's owner no longer blocks it).
    func testAFarOpenTakesTheHoldFromAnEarlierBotChatOpen() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.beginOpeningBotChat("atlas")
        XCTAssertEqual(appState.chatListHoldOwner, "atlas")
        let far = appState.takeChatListHoldForFarOpen()
        XCTAssertNil(appState.chatListHoldOwner)

        appState.endOpeningBotChat("atlas")
        XCTAssertEqual(appState.chatListClosedForOpen, "open", "atlas's end leaves the far open's hold")
        XCTAssertTrue(appState.isSessionUnread(replied))
        appState.releaseFarOpenHold(after: .retry, hold: far)
        XCTAssertNil(appState.chatListClosedForOpen)
    }

    /// Issue 4530: a far open a newer navigation superseded leaves the hold
    /// to that navigation; one that opened leaves it to the open landing.
    func testASupersededOrOpenedFarOpenLeavesTheHold() {
        let (appState, _) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer(opening: true)
        let far = appState.takeChatListHoldForFarOpen()
        appState.releaseFarOpenHold(after: .superseded, hold: far)
        XCTAssertEqual(appState.chatListClosedForOpen, "open")
        appState.releaseFarOpenHold(after: .opened, hold: far)
        XCTAssertEqual(appState.chatListClosedForOpen, "open")
        appState.releaseFarOpenHold(after: .failed, hold: far)
        XCTAssertNil(appState.chatListClosedForOpen)
    }

    /// Issue 4530: another profile's row in All that a running call
    /// refuses to switch to opens nothing, so the chat under the list
    /// shows again at once.
    func testACallRefusingAnotherProfilesRowHandsTheChatUnderTheListBack() {
        let (appState, _) = chatWithAReplyUnderTheList()
        appState.profiles = [appState.activeProfile, "work"]
        appState.isNativeHermesCallActive = true
        XCTAssertTrue(appState.isCallEndingProfileSwitch)
        appState.dismissSidebarDrawer(opening: true)
        XCTAssertEqual(appState.chatListClosedForOpen, "open")

        appState.openListedSession(row("work-chat", profile: "work", count: 1, lastActivityAt: Date().timeIntervalSince1970))
        XCTAssertNil(appState.chatListClosedForOpen, "the call refused the switch: nothing opens")
        XCTAssertEqual(appState.activeSessionId, "open")
    }

    /// #4649's review: another workspace's row a call refuses hands the
    /// chat under the list back too.
    func testACallRefusingAnotherWorkspacesRowHandsTheChatUnderTheListBack() {
        let (appState, _) = chatWithAReplyUnderTheList()
        appState.isNativeHermesCallActive = true
        let elsewhere = UUID()
        XCTAssertTrue(appState.isCallEndingDashboardSwitch(to: elsewhere))
        appState.dismissSidebarDrawer(opening: true)
        XCTAssertEqual(appState.chatListClosedForOpen, "open")

        appState.openCombinedChat(row("far-chat", profile: appState.activeProfile, count: 1,
                                      lastActivityAt: Date().timeIntervalSince1970), in: elsewhere)
        XCTAssertNil(appState.chatListClosedForOpen, "the call refused the switch: nothing opens")
        XCTAssertEqual(appState.activeSessionId, "open")
    }

    /// Issue 4405: a New Chat in a folder for the profile in use whose
    /// create starts nothing hands the chat under the list back at once.
    func testAFailedNewChatInAFolderHandsTheChatUnderTheListBack() async {
        let (appState, _) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer(opening: true)
        XCTAssertEqual(appState.chatListClosedForOpen, "open")

        await appState.createNewSessionSwitchingIfNeeded(cwd: "/tmp/project", inProfile: appState.activeProfile)

        XCTAssertNil(appState.chatListClosedForOpen)
    }

    /// Conduit leaving the screen with the list up doesn't read the chat
    /// under it either; closing the list later, for nothing else, does.
    func testLeavingTheAppWithTheListUpLeavesTheReplyUnderItUnread() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.noteChatLeft(appState.activeSessionId)
        XCTAssertTrue(appState.isSessionUnread(replied))

        appState.dismissSidebarDrawer()
        XCTAssertFalse(appState.isSessionUnread(replied), "Uncovered, it shows the reply")
        XCTAssertNil(appState.chatLeftForList)
    }

    /// The list closing with no other chat to open uncovers the chat under
    /// it, which reads as seen (#454).
    func testClosingTheListOverTheOpenChatStillReadsIt() {
        let (appState, replied) = chatWithAReplyUnderTheList()
        appState.dismissSidebarDrawer()

        XCTAssertFalse(appState.isSessionUnread(replied), "Uncovered, it shows the reply")
    }

    /// "open" is open, the list covers it, then a reply lands on it, one
    /// Hermes counts after the moment the list covered it.
    private func chatWithAReplyUnderTheList() -> (AppState, SessionSummary) {
        let now = Date().timeIntervalSince1970
        let appState = makeAppState(catalog: { [] })
        appState.installDashboardTicketBridgeForTesting(offlineBridge())
        let profile = appState.activeProfile
        let watermark = now - 120
        let other = row("other", profile: profile, count: 2, lastActivityAt: now - 900, unread: false, watermark: now - 900)
        appState.sessions = [row("open", profile: profile, count: 4, lastActivityAt: now - 600, unread: false, watermark: watermark), other]
        appState.activeSessionId = "open"
        appState.showSidebar = true
        XCTAssertEqual(appState.chatLeftForList, "open")

        let replied = row("open", profile: profile, count: 6, lastActivityAt: now + 60, unread: true, watermark: watermark)
        appState.sessions = [replied, other]
        XCTAssertTrue(appState.isSessionUnread(replied))
        return (appState, replied)
    }
}
