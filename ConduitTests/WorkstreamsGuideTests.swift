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
        ComposerLayout.hardwareKeyboardForTesting = nil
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
        // One put away since still counts, so the second is the second.
        var began = Rules.withWork(progress(.ask), items: two)
        XCTAssertEqual(began.tried, ["W2"])
        XCTAssertEqual(Rules.step(after: began, items: one), .askAgain)
        began = Rules.withWork(began, items: try snapshot([row("W1"), row("W3")]).items)
        XCTAssertEqual(began.tried, ["W2", "W3"])
        XCTAssertEqual(Rules.step(after: began, items: one), .open)
        // Asked for again, it's at the step the work it has now is at.
        XCTAssertEqual(Rules.resumed(progress(.open), items: three), .open)
        XCTAssertEqual(Rules.resumed(progress(.open), items: two), .askAgain)
        XCTAssertEqual(Rules.resumed(progress(.open), items: one), .ask)
        XCTAssertEqual(Rules.resumed(progress(.setup), items: []), .setup)
        XCTAssertEqual(Rules.resumed(progress(.done), items: []), .teaser)
        XCTAssertEqual(Rules.resumed(progress(.open), items: nil), .askAgain, "nothing to name before the work is read")
        // The same first try, not a new one, unless it was put away.
        XCTAssertEqual(Rules.resumed(progress(.ask), items: two), .askAgain)
        // What it started still counts once it's resolved.
        var one2 = progress(.askAgain)
        one2.tried = ["W2"]
        XCTAssertEqual(Rules.resumed(one2, items: one), .askAgain)
        one2.tried = ["W2", "W3"]
        XCTAssertEqual(Rules.resumed(one2, items: one), .askAgain, "none left to open")
        XCTAssertEqual(Rules.resumed(one2, items: two), .open)
        XCTAssertEqual(Rules.started(try snapshot([row("W2", ["session_id": ""])]).items, since: []), [], "it has no chat to open yet")
        var away = progress(.ask)
        away.isActive = false
        XCTAssertEqual(Rules.resumed(away, items: two), .ask)
    }

    /// Opened before the bot's work was read, a try takes the first list
    /// that comes for what was there before it.
    func testATryBegunBeforeTheListCameCountsNoOlderWork() throws {
        var early = progress(.ask, known: [])
        early.unread = true
        let older = try snapshot([row("W1"), row("W2")]).items
        XCTAssertEqual(Rules.step(after: early, items: older), .ask)
        let read = Rules.withWork(early, items: older)
        XCTAssertEqual(read.known, ["W1", "W2"])
        XCTAssertNil(read.unread)
        XCTAssertEqual(Rules.step(after: read, items: older + (try snapshot([row("W3")]).items)), .askAgain)
    }

    /// A try kept by the build before these fields still reads.
    func testATryKeptByAnEarlierBuildStillReads() throws {
        let id = UUID()
        let kept = #"{"step":"askAgain","dashboardID":"\#(id.uuidString)","profile":"herta","known":["W1"],"isActive":true,"startedAt":\#(Date().timeIntervalSinceReferenceDate)}"#
        defaults.set(Data(kept.utf8), forKey: DiscoveryGuides.progressKey)
        let read = DiscoveryGuides(defaults: defaults).progress(with: "herta", on: id)
        XCTAssertEqual(read?.step, .askAgain)
        XCTAssertEqual(read.map { Rules.withWork($0, items: (try? snapshot([row("W1"), row("W2")]).items) ?? []) }?.tried, ["W2"])
    }

    func testGoingBackIntoOneOfItsOwnEndsTheTry() throws {
        let guides = DiscoveryGuides(defaults: defaults)
        let two = try snapshot([row("W1"), row("W2")]).items
        let three = try snapshot([row("W1"), row("W2"), row("W3")]).items
        guides.keep(progress(.askAgain))
        guides.noteOpened("W2", of: "herta", on: nil, items: two)
        XCTAssertEqual(guides.progress?.step, .askAgain, "with one started there's still the second to ask for")
        guides.keep(progress(.open))
        guides.noteOpened("W1", of: "herta", on: nil, items: three)
        guides.noteOpened("W9", of: "herta", on: nil, items: three)
        guides.noteOpened("W2", of: "furina", on: nil, items: three)
        guides.noteOpened("W2", of: "herta", on: UUID(), items: three)
        XCTAssertEqual(guides.progress?.step, .open, "older work, one it doesn't know, another bot's and another dashboard's don't count")
        guides.noteOpened("W2", of: "herta", on: nil, items: three)
        XCTAssertEqual(guides.progress?.step, .done)
        XCTAssertEqual(DiscoveryGuides(defaults: defaults).progress?.step, .done, "kept between runs")

        var away = progress(.open)
        away.isActive = false
        guides.keep(away)
        guides.noteOpened("W2", of: "herta", on: nil, items: three)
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
        XCTAssertEqual(Story.stills, Story.stills.sorted())
        // Read in full, just before it shrinks into the toast.
        XCTAssertEqual(Story.stills.filter { $0 > Story.word.0 + 0.2 && $0 < Story.word.1 - 0.05 }.count, 1, "a still shows the word")
        let clock = WorkstreamsStoryClock()
        let start = Date()
        XCTAssertEqual(clock.time(at: start), 0)
        XCTAssertEqual(clock.time(at: start.addingTimeInterval(4)), 0.05, accuracy: 0.0001, "a late frame skips nothing")
    }

    // MARK: - In the real chat

    /// A bot's chat at rest, on a Hermes whose bot has never run a workstream.
    func mountChat(policy: String = "lookups", work: [[String: Any]] = [],
                   style: UIUserInterfaceStyle = .dark, shell: V2ShellContext = V2ShellContext(), older: Int = 0) throws -> AppState {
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
        appState.messages = (0..<older).map {
            ChatMessage(id: "o\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant,
                        content: String(repeating: "Something said before. ", count: 6), timestamp: "2026-01-01T08:00:00Z")
        } + [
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
            ChatView().environment(\.v2ComposerRests, true).environment(\.v2Shell, shell).environmentObject(appState)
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

    private func find<T: UIView>(_ type: T.Type, in view: UIView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for subview in view.subviews { if let match = find(type, in: subview) { return match } }
        return nil
    }

    private func keyboard(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }

    /// The tap takes nothing but its room; the first word puts it away.
    func testTheFirstWordTypedOverItPutsItAwayWithTheKeyboardUp() throws {
        try XCTSkipIf(BotsHomeGesturesTip.hiddenForTesting, "tips are off in this run")
        ComposerLayout.hardwareKeyboardForTesting = false
        let guides = DiscoveryGuides.shared
        _ = try mountChat()
        wait(20) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "it offers itself")
        let field = try XCTUnwrap(find(ReturnKeyTextView.self, in: window))
        field.becomeFirstResponder()
        wait(0.3)
        keyboard(UIResponder.keyboardWillShowNotification)
        wait(5) { !guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing, "the keyboard has its room")
        XCTAssertFalse(guides.isDone, "and that's all it has")
        field.insertText("H")
        wait(5) { guides.isDone }
        XCTAssertTrue(guides.isDone)
        field.deleteBackward()
        field.resignFirstResponder()
        keyboard(UIResponder.keyboardWillHideNotification)
        wait(3) { guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing, "nor is it back once the word is deleted")
    }

    /// With a hardware keyboard its room stays under the words, so the
    /// messages hold still, and goes once they're deleted.
    func testWithAHardwareKeyboardItsRoomGoesOnceTheWordsAreDeleted() throws {
        try XCTSkipIf(BotsHomeGesturesTip.hiddenForTesting, "tips are off in this run")
        ComposerLayout.hardwareKeyboardForTesting = true
        let guides = DiscoveryGuides.shared
        _ = try mountChat()
        let list = try XCTUnwrap(find(UICollectionView.self, in: window))
        wait(20) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "it offers itself")
        let field = try XCTUnwrap(find(ReturnKeyTextView.self, in: window))
        field.becomeFirstResponder()
        // A simulator brings its on-screen keyboard too, which adds its own.
        wait(2)
        let held = list.contentInset.bottom
        field.insertText("H")
        wait(5) { guides.isDone }
        XCTAssertTrue(guides.isDone)
        wait(2.5)
        XCTAssertEqual(list.contentInset.bottom, held, accuracy: 2, "the messages hold still under the word")
        field.deleteBackward()
        wait(6) { list.contentInset.bottom < held - 60 }
        XCTAssertLessThan(list.contentInset.bottom, held - 60, "no empty room stays")
        XCTAssertFalse(guides.showsDrawing)
    }

    /// Asked for with a draft already there, a tap into the box doesn't
    /// count as typing over it.
    func testAskedForOverADraftItOutlivesATapIntoTheBox() throws {
        ComposerLayout.hardwareKeyboardForTesting = false
        let guides = DiscoveryGuides.shared
        let appState = try mountChat(work: [row("W1")])
        appState.prefillComposer("Half a thought")
        // Filled in, the box has focus and brings the keyboard, which has the
        // guide's room for as long as it's up. The draft waits without it.
        wait(10) { self.find(ReturnKeyTextView.self, in: self.window).map { $0.isFirstResponder && $0.text == "Half a thought" } ?? false }
        let filled = try XCTUnwrap(find(ReturnKeyTextView.self, in: window))
        XCTAssertEqual(filled.text, "Half a thought")
        XCTAssertTrue(filled.isFirstResponder, "the box has focus once it's filled in")
        filled.resignFirstResponder()
        keyboard(UIResponder.keyboardWillHideNotification)
        wait(1)
        guides.ask()
        wait(10) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "asked for, it shows over a draft")
        let field = try XCTUnwrap(find(ReturnKeyTextView.self, in: window))
        XCTAssertFalse(field.isFirstResponder, "the draft waits on its own")
        field.becomeFirstResponder()
        wait(0.3)
        keyboard(UIResponder.keyboardWillShowNotification)
        wait(5) { !guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing)
        XCTAssertFalse(guides.isDone)
        field.resignFirstResponder()
        keyboard(UIResponder.keyboardWillHideNotification)
        wait(5) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing, "it's back as the keyboard goes")
        XCTAssertEqual(field.text, "Half a thought")
    }

    /// Someone reading further up isn't interrupted, and is asked once
    /// they're back at the end.
    func testItWaitsForTheReaderToBeAtTheEnd() throws {
        try XCTSkipIf(BotsHomeGesturesTip.hiddenForTesting, "tips are off in this run")
        let guides = DiscoveryGuides.shared
        _ = try mountChat(older: 30)
        let list = try XCTUnwrap(find(UICollectionView.self, in: window))
        let controller = try XCTUnwrap(list.delegate as? TranscriptViewController)
        wait(0.5)
        controller.scroller.userDragBegan()
        list.contentOffset.y -= 600
        controller.scroller.userDragEnded()
        wait(4) { guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing)
        controller.scroller.userDragBegan()
        list.contentOffset.y = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        controller.scroller.userDragEnded()
        wait(10) { guides.showsDrawing }
        XCTAssertTrue(guides.showsDrawing)
    }

    /// Behind Settings in the chat's own column it would use up its one
    /// showing unseen.
    func testItDoesntOfferItselfBehindSettings() throws {
        let guides = DiscoveryGuides.shared
        var covered = V2ShellContext()
        covered.isChatCovered = true
        _ = try mountChat(shell: covered)
        wait(5) { guides.showsDrawing }
        XCTAssertFalse(guides.showsDrawing)
        XCTAssertFalse(guides.isDone)
        XCTAssertFalse(asked.contains("GET \(BotWorkSettingsClient.path)"), "nor does it ask whether it could")
    }

    /// Its chat isn't one to introduce workstreams in, also when only the
    /// list of every workstream's chat knows it (a resolved one, by a link).
    func testAResolvedWorkstreamsChatHasNoGuide() throws {
        let appState = try mountChat()
        XCTAssertNotNil(appState.workstreamsGuidePlace)
        let other = try XCTUnwrap(BotWorkSnapshot(
            response: ["ok": true, "policy": "lookups", "bot": "Furina", "work": [], "workstream_sessions": ["herta-chat"]], profile: "furina"
        ))
        appState.botWork.set(other)
        XCTAssertNotNil(appState.workstreamsGuidePlace, "another bot's chat can have the same id")
        appState.botWork.set(try snapshot([], ["workstream_sessions": ["herta-chat"]]))
        XCTAssertNil(appState.workstreamsGuidePlace)
    }

    /// One beside the Bot Chat counts once it has opened, and as its own
    /// dashboard's.
    func testAWorkstreamBesideCountsOnceItsOpenAndOnItsOwnDashboard() throws {
        let appState = try mountChat(work: [row("W2")])
        let item = try XCTUnwrap(appState.botWork.snapshot("herta")?.items.first)
        let far = UUID()
        func beside(owner: FarChatOwner?, isOpening: Bool) -> WorkBesideChat {
            WorkBesideChat(ids: ["s-W2"], owner: owner, botProfile: "herta", item: item, farDashboardID: owner?.dashboardID, isOpening: isOpening)
        }
        appState.workBeside = beside(owner: nil, isOpening: true)
        XCTAssertNil(appState.workstreamOnScreenRef)
        appState.workBeside = beside(owner: nil, isOpening: false)
        XCTAssertEqual(appState.workstreamOnScreenRef, WorkstreamOnScreen(dashboardID: appState.activeDashboardID, profile: "herta", ref: "W2"))
        appState.workBeside = beside(owner: FarChatOwner(dashboardID: far, profile: "herta"), isOpening: false)
        XCTAssertEqual(appState.workstreamOnScreenRef?.dashboardID, far)
        appState.workBeside = nil
    }

    /// In the chat's place it counts once its messages are there.
    func testAWorkstreamInTheChatsPlaceCountsOnceItsMessagesAreThere() throws {
        let appState = try mountChat(work: [row("W2", ["session_id": "herta-chat"])])
        XCTAssertEqual(appState.workstreamOnScreenRef?.ref, "W2")
        let messages = appState.messages
        appState.messages = []
        XCTAssertNil(appState.workstreamOnScreenRef, "it may yet fail to load")
        appState.messages = messages
        XCTAssertEqual(appState.workstreamOnScreenRef?.ref, "W2")
    }

    /// Two begun before the guide could move on (the bot still answering): being in one of them is the end of the try too.
    func testAWorkstreamOpenedBeforeTheGuideMovedOnCounts() throws {
        let items = try snapshot([row("W1"), row("W2"), row("W3")]).items
        var kept = progress(.ask)
        kept.known = ["W1"]
        XCTAssertEqual(WorkstreamsGuideRules.opened("W2", in: kept, items: items).step, .done)
        XCTAssertEqual(WorkstreamsGuideRules.opened("W2", in: kept, items: items.filter { $0.ref != "W3" }).step, .ask)
    }

    /// The second one started with the first open beside the chat: the try is over without opening one again.
    func testASecondStartedWithTheFirstBesideEndsTheTry() throws {
        let guides = DiscoveryGuides.shared
        let appState = try mountChat(work: [row("W1"), row("W2")])
        guides.finish()
        var kept = progress(.askAgain)
        kept.tried = ["W2"]
        kept.dashboardID = appState.activeDashboardID
        guides.keep(kept)
        let item = try XCTUnwrap(appState.botWork.snapshot("herta")?.items.first { $0.ref == "W2" })
        appState.workBeside = WorkBesideChat(ids: ["s-W2"], owner: nil, botProfile: "herta", item: item, farDashboardID: nil, isOpening: false)
        defer { appState.workBeside = nil }
        wait(1)
        XCTAssertEqual(guides.progress?.step, .askAgain)
        appState.botWork.set(try snapshot([row("W1"), row("W2"), row("W3")]))
        wait(5) { guides.progress?.step == .done }
        XCTAssertEqual(guides.progress?.step, .done)
    }

    /// The bot's work comes in after the try began, then the try's own.
    func testATryInTheChatCountsFromTheFirstListRead() throws {
        let guides = DiscoveryGuides.shared
        let appState = try mountChat(work: [row("W1")])
        guides.finish()
        var kept = try snapshot([row("W1")])
        kept.isKept = true
        appState.botWork.set(kept)
        var early = progress(.ask, known: [])
        early.unread = true
        early.dashboardID = appState.activeDashboardID
        guides.keep(early)
        wait(1)
        XCTAssertEqual(guides.progress?.unread, true, "the phone's own copy isn't Hermes' answer")
        appState.botWork.set(try snapshot([row("W1"), row("W2")]))
        wait(5) { guides.progress?.unread == nil }
        XCTAssertEqual(guides.progress?.known, ["W1", "W2"])
        XCTAssertEqual(guides.progress?.step, .ask)
        appState.botWork.set(try snapshot([row("W1"), row("W2"), row("W3")]))
        wait(5) { guides.progress?.step == .askAgain }
        XCTAssertEqual(guides.progress?.step, .askAgain)
        XCTAssertEqual(guides.progress?.tried, ["W3"])
    }

    /// Resolved work leaves nothing to open: the guide goes, and is back
    /// with the bot's next. Asked for meanwhile, it's the same try.
    func testATryWhoseWorkWasResolvedGoesOnWithTheNext() throws {
        let guides = DiscoveryGuides.shared
        let appState = try mountChat(work: [row("W1"), row("W2"), row("W3")])
        guides.finish()
        var kept = progress(.askAgain)
        kept.dashboardID = appState.activeDashboardID
        guides.keep(kept)
        TipQueue.shared.setReady(HelperModelTip.id, true)
        defer { TipQueue.shared.setReady(HelperModelTip.id, false) }
        func isOpen() -> Bool { !TipQueue.shared.shows(HelperModelTip.id) }
        appState.activeSessionId = nil
        wait(0.5)
        appState.activeSessionId = "herta-chat"
        wait(10) { isOpen() && guides.progress?.step == .open }
        XCTAssertTrue(isOpen())
        XCTAssertEqual(guides.progress?.tried, ["W2", "W3"])
        appState.botWork.set(try snapshot([row("W1")]))
        wait(5) { !isOpen() }
        XCTAssertFalse(isOpen(), "nothing to open")
        guides.ask()
        wait(5) { isOpen() }
        XCTAssertTrue(isOpen())
        XCTAssertEqual(guides.progress?.step, .askAgain)
        XCTAssertEqual(guides.progress?.known, ["W1"], "the same try")
        XCTAssertEqual(guides.progress?.tried, ["W2", "W3"])
        appState.botWork.set(try snapshot([row("W1"), row("W4")]))
        wait(5) { guides.progress?.step == .open }
        XCTAssertEqual(guides.progress?.step, .open)
        // Each list in a frame of its own: SwiftUI drops a second change to
        // one value within a frame, and real reads are further apart.
        wait(0.5)
        appState.botWork.set(try snapshot([row("W1")]))
        wait(5) { !isOpen() }
        XCTAssertFalse(isOpen())
        wait(0.5)
        appState.botWork.set(try snapshot([row("W1"), row("W5")]))
        wait(5) { isOpen() }
        XCTAssertTrue(isOpen(), "back by itself with the next")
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
