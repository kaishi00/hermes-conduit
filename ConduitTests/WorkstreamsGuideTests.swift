import SwiftUI
import UIKit
import XCTest
@testable import Conduit

/// The Workstreams guide in the chat (WorkstreamsGuide, DiscoveryGuide):
/// when it comes up, how a first try goes on, and what it leaves alone.
@MainActor
final class WorkstreamsGuideTests: XCTestCase {
    private typealias Rules = WorkstreamsGuideRules
    private var defaults: UserDefaults!
    private let suite = "workstreams-guide"
    private var window: UIWindow?
    /// What the chat asked its dashboard, as "GET path".
    private(set) var asked: [String] = []

    override func setUp() async throws {
        DiscoveryGuides.shared.resetForTesting()
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        closeChat()
        DiscoveryGuides.shared.resetForTesting()
        TipQueue.shared.setGuideOpen(false)
        defaults.removePersistentDomain(forName: suite)
    }

    func row(_ ref: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["ref": ref, "kind": "workstream", "status": "running", "title": ref, "session_id": "s-\(ref)"].merging(more) { $1 }
    }

    func snapshot(_ rows: [[String: Any]] = [], _ more: [String: Any] = [:]) throws -> BotWorkSnapshot {
        let answer: [String: Any] = ["ok": true, "policy": "lookups", "bot": "Herta", "work": rows].merging(more) { $1 }
        return try XCTUnwrap(BotWorkSnapshot(response: answer, profile: "herta"))
    }

    func progress(_ step: WorkstreamsGuideProgress.Step, known: [String] = ["W1"]) -> WorkstreamsGuideProgress {
        WorkstreamsGuideProgress(step: step, dashboardID: nil, profile: "herta", known: known)
    }

    func testItOffersItselfOnlyWhereHermesSaysTheBotNeverRanOne() throws {
        XCTAssertFalse(Rules.neverUsed(nil), "nothing is known yet")
        XCTAssertTrue(Rules.neverUsed(try snapshot()))
        XCTAssertFalse(Rules.neverUsed(try snapshot([row("W1")])))
        XCTAssertFalse(Rules.neverUsed(try snapshot([], ["resolved_count": 2])))
        XCTAssertFalse(Rules.neverUsed(try snapshot([], ["workstream_sessions": ["s-W1"]])))
        XCTAssertFalse(Rules.neverUsed(try snapshot([], ["policy": "off"])))
        var kept = try snapshot()
        kept.isKept = true
        XCTAssertFalse(Rules.neverUsed(kept), "the phone's copy says nothing yet")
    }

    func testATryCountsOnlyWhatItStarted() throws {
        let items = try snapshot([row("W10"), row("W2"), row("W1"), row("W3", ["from_call": "phone"]), row("A4", ["kind": "ask_out"])]).items
        XCTAssertEqual(Rules.started(items, since: ["W1"]).map(\.ref), ["W2", "W10"])
    }

    func testATryGoesOnByThatWorkAndNeverBack() throws {
        let one = try snapshot([row("W1")]).items
        let two = try snapshot([row("W1"), row("W2")]).items
        let three = try snapshot([row("W1"), row("W2"), row("W3")]).items
        XCTAssertEqual(Rules.step(after: progress(.ask), items: one), .ask)
        XCTAssertEqual(Rules.step(after: progress(.ask), items: two), .askAgain)
        XCTAssertEqual(Rules.step(after: progress(.ask), items: three), .open)
        XCTAssertEqual(Rules.step(after: progress(.askAgain), items: one), .askAgain)
        XCTAssertEqual(Rules.step(after: progress(.open), items: one), .open)
        // Asked for again, it's at the step the work it has now is at.
        XCTAssertEqual(Rules.resumed(progress(.open), items: three), .open)
        XCTAssertEqual(Rules.resumed(progress(.open), items: two), .askAgain)
        XCTAssertEqual(Rules.resumed(progress(.open), items: one), .ask)
        XCTAssertEqual(Rules.resumed(progress(.setup), items: []), .setup)
        XCTAssertEqual(Rules.resumed(progress(.done), items: []), .teaser)
    }

    func testGoingBackIntoOneOfItsOwnEndsTheTry() {
        let guides = DiscoveryGuides(defaults: defaults)
        guides.keep(progress(.open))
        guides.noteOpened("W1", of: "herta", on: nil)
        guides.noteOpened("W2", of: "furina", on: nil)
        guides.noteOpened("W2", of: "herta", on: UUID())
        XCTAssertEqual(guides.progress?.step, .open, "older work, another bot's and another dashboard's don't count")
        guides.noteOpened("W2", of: "herta", on: nil)
        XCTAssertEqual(guides.progress?.step, .done)
        XCTAssertEqual(DiscoveryGuides(defaults: defaults).progress?.step, .done, "kept between runs")

        var away = progress(.open)
        away.isActive = false
        guides.keep(away)
        guides.noteOpened("W2", of: "herta", on: nil)
        XCTAssertEqual(guides.progress?.step, .open, "one put away is left alone")
    }

    func testAnOldTryAndAnotherBotsDontComeUp() {
        let guides = DiscoveryGuides(defaults: defaults)
        guides.keep(progress(.setup))
        XCTAssertNotNil(guides.progress(with: "Herta", on: nil))
        XCTAssertNil(guides.progress(with: "furina", on: nil))
        XCTAssertNil(guides.progress(with: "herta", on: UUID()))
        XCTAssertNil(guides.progress(with: "herta", on: nil, now: Date().addingTimeInterval(WorkstreamsGuideProgress.lasts + 60)))
        XCTAssertFalse(guides.isDone)
        guides.finish()
        XCTAssertTrue(DiscoveryGuides(defaults: defaults).isDone, "it offers itself once")
    }

    /// The keyboard has the guide's room on a phone, from when it comes until
    /// it goes; where the field keeps focus, or none comes, nothing takes it,
    /// so it stays and the messages hold still.
    func testTheKeyboardHasItsRoomOnlyWhileItsUp() {
        var keyboard = Rules.Keyboard()
        func room(typing: Bool = false, words: Bool = false, keeps: Bool = false) -> Rules.Room {
            Rules.room(typing: typing, hasWords: words, keepsFocusAfterSend: keeps, keyboard: keyboard)
        }
        XCTAssertEqual(room(), .shown)
        XCTAssertEqual(room(words: true), .draft)
        XCTAssertEqual(room(typing: true, keeps: true), .held)
        keyboard.typingChanged(true, keepsFocusAfterSend: false)
        XCTAssertEqual(room(typing: true), .shown, "the tap alone moves nothing")
        keyboard.comes(typing: true, keepsFocusAfterSend: false)
        XCTAssertEqual(room(typing: true), .given)
        keyboard.didntCome()
        // It goes before the composer says that nobody types: the guide came
        // back unseen, a gap over the composer.
        keyboard.goes(typing: true, hasWords: false)
        XCTAssertEqual(room(typing: true), .shown)
        keyboard.typingChanged(false, keepsFocusAfterSend: false)
        XCTAssertEqual(room(), .shown)

        keyboard.typingChanged(true, keepsFocusAfterSend: false)
        keyboard.didntCome()
        XCTAssertEqual(room(typing: true), .held, "an iPad's floating keyboard takes no room")
        keyboard.comes(typing: true, keepsFocusAfterSend: false)
        XCTAssertEqual(room(typing: true), .given, "one that came late does")
    }

    func testItsRoomIsntBackForWordsThatStayOrWereJustSent() {
        let now = Date()
        var up = Rules.Keyboard()
        up.comes(typing: true, keepsFocusAfterSend: false)

        var draft = up
        draft.goes(typing: true, hasWords: true, now: now)
        XCTAssertTrue(draft.hasRoom, "not for a moment, before the draft is known to stay")
        draft.typingChanged(false, keepsFocusAfterSend: false, now: now)
        XCTAssertEqual(Rules.room(typing: false, hasWords: true, keepsFocusAfterSend: false, keyboard: draft), .draft)

        // Sent: the keyboard may go before the composer says so, or after.
        var before = up, after = up
        before.goes(typing: true, hasWords: true, now: now)
        before.wordsWent(now: now)
        before.typingChanged(false, keepsFocusAfterSend: false, now: now)
        after.wordsWent(now: now)
        after.typingChanged(false, keepsFocusAfterSend: false, now: now)
        after.goes(typing: false, hasWords: false, now: now)
        for var sent in [before, after] {
            XCTAssertTrue(sent.hasRoom && sent.waitsForTurn, "the turn is about to start")
            sent.stopWaitingForTurn()
            XCTAssertFalse(sent.hasRoom)
        }

        // Taken out a while before: nothing was sent.
        up.wordsWent(now: now.addingTimeInterval(-5))
        up.goes(typing: true, hasWords: false, now: now)
        XCTAssertFalse(up.hasRoom)
    }

    func testTheTipsWaitWhileAGuideIsOpen() {
        let queue = TipQueue()
        queue.setReady(HelperModelTip.id, true)
        XCTAssertTrue(queue.shows(HelperModelTip.id))
        queue.setGuideOpen(true)
        XCTAssertFalse(queue.shows(HelperModelTip.id))
        queue.setGuideOpen(false)
        XCTAssertTrue(queue.shows(HelperModelTip.id))
    }

    /// Two messages at two times: the second is sent while the first runs,
    /// and the first is back before the second.
    func testTheStoryKeepsItsTwoMessagesApart() {
        typealias Story = WorkstreamsStoryTime
        let first = Story.jobs[0], second = Story.jobs[1]
        XCTAssertGreaterThan(second.on, first.go)
        XCTAssertLessThan(second.on, first.back)
        XCTAssertLessThan(first.back, second.back)
        XCTAssertLessThan(Story.word.0, first.back, "the toast is changed while the plans go on")
        XCTAssertEqual(Story.stills.last, Story.end)
        let clock = WorkstreamsStoryClock()
        let start = Date()
        XCTAssertEqual(clock.time(at: start), 0)
        XCTAssertEqual(clock.time(at: start.addingTimeInterval(4)), 0.05, accuracy: 0.0001, "a late frame skips nothing")
    }

    // MARK: - In the real chat

    /// A bot's chat at rest, on a Hermes whose bot has never run a workstream.
    func mountChat(policy: String = "lookups", work: [[String: Any]] = [],
                   style: UIUserInterfaceStyle = .dark) throws -> AppState {
        var operations = ChatResumeLifecycleOperations.live
        operations.sendPrompt = { _, _, _ in .accepted }
        let appState = AppState(defaults: defaults, loadSavedConnection: false, chatResumeLifecycleOperations: operations)
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.connection = connection
        // The composer asks for the app's own theme, whatever its window's.
        appState.themePreference = style == .light ? .light : .dark
        appState.client = HermesClient(connection: connection, profile: "default")
        let held = HeldDashboardRequests(baseURL: "https://one.example")
        held.bridge.loadWithoutPageForTesting = { [weak self] request in
            let url = try XCTUnwrap(request.url)
            self?.asked.append("\(request.httpMethod ?? "GET") \(url.path)")
            let known = url.path == BotWorkSettingsClient.path
            let settings: [String: Any] = ["ok": true, "policy": policy, "max_running": 4]
            let data = known ? try JSONSerialization.data(withJSONObject: settings) : Data("{}".utf8)
            return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: known ? 200 : 404, httpVersion: nil, headerFields: nil)))
        }
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.343.0", capabilities: [BotWorkSettingsClient.capability, DashboardPath.dashboardProfilesCapability]
        ))
        appState.botRoster = [BotProfile(
            name: "herta", botTitle: "Herta", displayName: "Herta", profileDescription: "", model: nil, provider: nil,
            hasAvatar: false, isPinned: false, isHiddenByMeta: false, appearanceColor: nil,
            canonicalSession: BotCanonicalSession(id: "herta-chat", resolvedID: nil, lastActive: 9, preview: nil), lastActive: 9
        )]
        appState.activeSessionId = "herta-chat"
        appState.isConnected = true
        appState.messages = [
            ChatMessage(id: "m1", role: .user, content: "Where should we stay in Montréal?", timestamp: "2026-01-01T09:36:00Z"),
            ChatMessage(id: "m2", role: .assistant, content: "Start in Old Montréal on Saturday and keep Sunday for the market. It’s ten minutes from the station on foot.", timestamp: "2026-01-01T09:37:00Z"),
            ChatMessage(id: "m3", role: .user, content: "Perfect. Sunday morning or afternoon?", timestamp: "2026-01-01T09:38:00Z"),
            ChatMessage(id: "m4", role: .assistant, content: "Morning. The good bread is gone by noon.", timestamp: "2026-01-01T09:38:30Z"),
        ]
        appState.botWork.set(try snapshot(work))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // The chat before it goes first, its guide with it.
        closeChat()
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = style
        let host = UIHostingController(rootView: DormancyHarnessEnvironment.applying(
            ChatView().environment(\.v2ComposerRests, true).environmentObject(appState)
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view) { scene.activationState == .foregroundActive })
        return appState
    }

    private func closeChat() {
        guard let old = window else { return }
        old.isHidden = true
        old.rootViewController = nil
        window = nil
        wait(0.5)
        TipQueue.shared.setGuideOpen(false)
    }

    func wait(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// It comes up by itself in a chat at rest, asks its Hermes only whether
    /// workstreams can run, and goes for the first words, which stay.
    func testItComesUpInAChatAtRestAndGoesForWords() throws {
        try XCTSkipIf(BotsHomeGesturesTip.hiddenForTesting, "tips are off in this run")
        let guides = DiscoveryGuides.shared
        let appState = try mountChat()
        XCTAssertNotNil(appState.workstreamsGuidePlace)
        wait(20) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "it offers itself")
        XCTAssertEqual(asked.filter { !$0.hasPrefix("GET ") }, [], "it changes nothing on the host")
        XCTAssertEqual(appState.messages.count, 4, "it adds nothing to the chat")

        appState.prefillComposer("Something of my own")
        wait(10) { !guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing, "words put it away")
        XCTAssertEqual(appState.messages.count, 4, "and nothing is sent")
    }

    /// Once is once: a message sent over it, before its story ended, puts it
    /// away for good, though the on-screen keyboard only took its room.
    func testAMessageSentOverItPutsItAwayForGood() throws {
        try XCTSkipIf(BotsHomeGesturesTip.hiddenForTesting, "tips are off in this run")
        let guides = DiscoveryGuides.shared
        let appState = try mountChat()
        wait(20) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "it offers itself")
        XCTAssertFalse(guides.isDone, "its story is still going")
        appState.messages.append(ChatMessage(id: "m5", role: .user, content: "Thanks!", timestamp: "2026-01-01T09:39:00Z"))
        appState.turnState = .running
        wait(10) { !guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing)
        appState.messages.append(ChatMessage(id: "m6", role: .assistant, content: "Any time.", timestamp: "2026-01-01T09:39:05Z"))
        appState.turnState = .idle
        wait(5) { guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing, "it doesn't offer itself again")
        XCTAssertTrue(guides.isDone)
    }

    /// A try left midway is there again in its chat, at the step it was at,
    /// with the work it knew of before.
    func testATryLeftMidwayComesUpAgainInItsChat() throws {
        let guides = DiscoveryGuides.shared
        let appState = try mountChat(work: [row("W1"), row("W2")])
        guides.finish()
        var kept = progress(.askAgain)
        kept.dashboardID = appState.activeDashboardID
        guides.keep(kept)
        TipQueue.shared.setReady(HelperModelTip.id, true)
        defer { TipQueue.shared.setReady(HelperModelTip.id, false) }
        XCTAssertTrue(TipQueue.shared.shows(HelperModelTip.id))
        appState.activeSessionId = nil
        wait(0.5)
        appState.activeSessionId = "herta-chat"
        wait(10) { !TipQueue.shared.shows(HelperModelTip.id) }
        XCTAssertFalse(TipQueue.shared.shows(HelperModelTip.id), "the guide is open, so the tips wait")
        XCTAssertEqual(guides.progress?.step, .askAgain)
        XCTAssertEqual(guides.progress?.known, ["W1"], "the same try, not a new one")
    }

    /// Not to someone whose bot has worked, nor where workstreams are off.
    func testItStaysAwayWhereItIsntNewOrCantRun() throws {
        let guides = DiscoveryGuides.shared
        _ = try mountChat(work: [row("W1")])
        wait(4)
        XCTAssertFalse(guides.showsDrawing, "the bot has run one")
        asked = []
        _ = try mountChat(policy: "off")
        wait(20) { asked.contains("GET \(BotWorkSettingsClient.path)") }
        XCTAssertTrue(asked.contains("GET \(BotWorkSettingsClient.path)"), "it asks first")
        wait(2)
        XCTAssertFalse(guides.showsDrawing, "they're off")
        guides.ask()
        wait(10) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "asked for, it shows all the same")
    }
}
