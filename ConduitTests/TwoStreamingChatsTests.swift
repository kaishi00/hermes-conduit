import Combine
import Foundation
import SwiftUI
import XCTest
@testable import Conduit

/// Two chats streaming at once: the one on screen, and one left mid-reply
/// that Conduit follows (issues 1722 and 1723).
@MainActor
final class TwoStreamingChatsTests: XCTestCase {

    /// A few minutes of both replies over a long chat list: every word
    /// lands in its own chat, and none publishes AppState, so no list, tab
    /// or sheet redraws for it. Both chats sit at the list's end, where
    /// finding them costs the most. Hermes' gateway names a chat by its
    /// stored id; `hermes dashboard` gives it a runtime id.
    func testMinutesOfTwoStreamedRepliesPublishNothingToTheApp() throws {
        for usesRuntimeIDs in [false, true] {
            let state = makeState()
            let rows = (0..<1_000).map { row($0, usesRuntimeIDs: usesRuntimeIDs) }
            state.sessions = rows
            if usesRuntimeIDs {
                for row in rows {
                    state.conversationIdentityIndex.recordAuthoritative(
                        runtimeID: row.id, durableID: try XCTUnwrap(row.storedSessionId),
                        profile: state.activeProfile, source: .activeList
                    )
                }
            }
            let left = rows[998].id, onScreen = rows[999].id
            leaveMidReply(left, for: onScreen, in: state)

            let hiddenTab = V2ShownUpdates(state)
            hiddenTab.isShown = false
            var publishes = 0
            let changes = state.objectWillChange.sink { publishes += 1 }
            defer { changes.cancel() }

            // 5 minutes at 20 events a second in each chat.
            let events = 6_000
            let started = ContinuousClock.now
            for index in 0..<events {
                state.handleStreamEvent(.messageDelta(sessionId: onScreen, text: "s\(index) "))
                state.handleStreamEvent(.messageDelta(sessionId: left, text: "l\(index) "))
            }
            // For comparing builds by hand; a shared runner's clock proves nothing.
            print("Two streaming chats, runtime ids \(usesRuntimeIDs): \(events * 2) events in \(ContinuousClock.now - started)")

            XCTAssertEqual(publishes, 0)
            XCTAssertFalse(hiddenTab.heldAnUpdate, "A hidden tab has nothing to catch up on")
            XCTAssertEqual(state.shownChat.streamingBuffer, (0..<events).map { "s\($0) " }.joined())
            let followed = try XCTUnwrap(state.backgroundChats.first)
            XCTAssertEqual(followed.state.streamingBuffer, "Once upon " + (0..<events).map { "l\($0) " }.joined())
            XCTAssertTrue(followed.isRunning)
        }
    }

    /// An id's own row wins over one that only lists it, whichever list
    /// each is in, and an alias two rows list is neither's.
    func testAnIDsOwnRowWinsAcrossBothLists() {
        let state = makeState()
        var borrower = row(1, usesRuntimeIDs: false)
        borrower.alternateIds = ["cron-own", "shared", "lent"]
        var cron = row(2, usesRuntimeIDs: false)
        cron.storedSessionId = "cron-own"
        cron.alternateIds = ["shared"]
        state.sessions = [borrower]
        state.cronSessions = [cron]

        XCTAssertEqual(state.owningSessionRow(for: "cron-own")?.id, cron.id)
        XCTAssertFalse(state.isSharedAlias("cron-own"))
        XCTAssertNil(state.owningSessionRow(for: "shared"))
        XCTAssertTrue(state.isSharedAlias("shared"))
        XCTAssertEqual(state.owningSessionRow(for: "lent")?.id, borrower.id)
        XCTAssertFalse(state.isSharedAlias("lent"))
        XCTAssertNil(state.owningSessionRow(for: "unknown"))

        // A changed list is read as it now stands.
        borrower.alternateIds = ["shared"]
        state.sessions = [borrower]
        XCTAssertNil(state.owningSessionRow(for: "lent"))
    }

    /// One id can name a chat on two Hermes: the dashboard in scope's
    /// followed chat takes it, wherever it is in the list.
    func testAReboundIDGoesToTheDashboardInScopeFirst() throws {
        let state = makeState()
        let here = try XCTUnwrap(state.activeDashboardID)
        func chat(_ dashboard: UUID) -> BackgroundChat {
            BackgroundChat(sessionIDs: ["stored"], durableSessionID: "stored", title: "Chat", dashboardID: dashboard,
                           profile: state.activeProfile, isBotChat: false, state: ChatState())
        }
        state.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "new-runtime", durableID: "stored", profile: state.activeProfile, source: .activeList
        )

        state.backgroundChats = [chat(UUID()), chat(UUID()), chat(here)]
        XCTAssertEqual(state.followedChatIndex(reboundTo: "new-runtime"), 2)
        state.backgroundChats = [chat(UUID()), chat(UUID())]
        XCTAssertEqual(state.followedChatIndex(reboundTo: "new-runtime"), 0)
        XCTAssertNil(state.followedChatIndex(reboundTo: "another-runtime"))
    }

    /// The pane beside the open chat draws its text as the chat column does,
    /// settled rows and the reply streaming alike: a text view of its own
    /// for each was most of what a reply streaming there cost.
    func testThePaneBesideTheChatDrawsItsTextWithoutTextViews() throws {
        let state = makeState()
        let chat = BackgroundChat(
            sessionIDs: ["stored-1"], durableSessionID: "stored-1", title: "Beside",
            dashboardID: try XCTUnwrap(state.activeDashboardID), profile: state.activeProfile, isBotChat: false,
            rows: [
                ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1"),
                ChatMessage(id: "a1", role: .assistant, content: "A settled **answer**.", timestamp: "2"),
                ChatMessage(id: "u2", role: .user, content: "And another", timestamp: "3"),
            ],
            streamingText: "Once upon a time"
        )
        let host = UIHostingController(rootView: V2BesideChatPane(chat: chat, windowKey: nil).environmentObject(state))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 700))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func texts() -> [SelectableTextViewHostView] { Self.all(SelectableTextViewHostView.self, in: window) }
        func shows(_ words: String) -> Bool { texts().contains { $0.displayedText.contains(words) } }
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view) { shows("Once upon a time") && shows("A settled answer") },
                      "the pane never drew its rows: \(texts().map(\.displayedText))")

        chat.state.streamingBuffer += ", in a far land"
        state.besideChatLive.moved(chat)
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: host.view) { shows("in a far land") },
                      "the reply stopped growing: \(texts().map(\.displayedText))")
        XCTAssertEqual(texts().filter { $0.textView != nil }.map(\.displayedText), [], "text no one touched has a text view")

        // A touch still gets the real one, with its links and selection.
        let settled = try XCTUnwrap(texts().first { $0.displayedText.contains("A settled answer") })
        XCTAssertEqual(settled.mountTextViewForTouch().text, "A settled answer.")
    }

    private static func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    private func makeState() -> AppState {
        let defaults = makeScratchDefaults("TwoStreamingChatsTests")
        let dashboard = SavedDashboard(id: UUID(), label: "Test", normalizedURL: "https://test.example")
        return AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
    }

    private func row(_ index: Int, usesRuntimeIDs: Bool) -> SessionSummary {
        let stored = "stored-\(index)"
        return SessionSummary(
            id: usesRuntimeIDs ? "runtime-\(index)" : stored,
            storedSessionId: stored,
            alternateIds: [stored],
            title: "Chat \(index)",
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false
        )
    }

    /// `left` is replying as `next` opens, and `next` starts a reply too.
    private func leaveMidReply(_ left: String, for next: String, in state: AppState) {
        state.isConnected = true
        state.setActiveSessionState(id: left)
        state.messages = [ChatMessage(id: "u1", role: .user, content: "Tell me a story", timestamp: "1")]
        state.turnState = .running
        state.handleStreamEvent(.messageDelta(sessionId: left, text: "Once upon "))
        state.setActiveSessionState(id: next)
        state.messages = [ChatMessage(id: "u2", role: .user, content: "And another", timestamp: "2")]
        state.clearStreamingText()
        state.turnState = .running
    }
}
