import Foundation
import XCTest
@testable import Conduit

/// Hermes' `status.update` of kind `fallback` reads the chat's runtime, and
/// the composer chip shows the model now serving the turn (issue 4432).
final class FallbackRouteChipTests: XCTestCase {

    @MainActor
    private func makeConnectedState(reads: @escaping () -> Void) -> AppState {
        let suite = "FallbackRouteChipTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashboard = SavedDashboard(id: UUID(), label: "Test", normalizedURL: "https://test.example")
        let registry = SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard])
        let state = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved-ticket")
        state.connection = connection
        state.client = HermesClient(connection: connection, profile: "default")
        state.isConnected = true
        state.setActiveSessionState(id: "s1")
        var runtime = state.runtime
        runtime.model = "k3.1-pro"
        runtime.provider = "kimi-coding"
        state.setRuntime(runtime)
        state.chatRouteRead = { _, _, _ in
            reads()
            return SessionRuntimeSnapshot(object: ["model": .string("glm-5"), "provider": .string("zai")])
        }
        return state
    }

    @MainActor
    func testFallbackStatusRefreshesTheChipsModelAndProvider() async throws {
        var reads = 0
        let state = makeConnectedState { reads += 1 }

        state.handleStreamEvent(.statusUpdate(sessionId: "s1", kind: .other("fallback"), text: "Switching to glm-5"))

        for _ in 0..<50 where state.runtime.model != "glm-5" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(state.chatRuntimeState.model, "glm-5")
        XCTAssertEqual(state.chatRuntimeState.provider, "zai")
    }

    @MainActor
    func testOtherStatusKindsAndOtherChatsReadNothing() async throws {
        var reads = 0
        let state = makeConnectedState { reads += 1 }

        state.handleStreamEvent(.statusUpdate(sessionId: "s1", kind: .other("lifecycle"), text: "Thinking"))
        state.handleStreamEvent(.statusUpdate(sessionId: "s2", kind: .other("fallback"), text: "Switching"))
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(reads, 0)
        XCTAssertEqual(state.runtime.model, "k3.1-pro")
    }

    @MainActor
    func testAnAnswerThatLandsAfterTheChatChangedIsDropped() async throws {
        let state = makeConnectedState {}
        let gate = AsyncStream<Void>.makeStream()
        state.chatRouteRead = { _, _, _ in
            for await _ in gate.stream { break }
            return SessionRuntimeSnapshot(object: ["model": .string("glm-5")])
        }

        state.handleStreamEvent(.statusUpdate(sessionId: "s1", kind: .other("fallback"), text: nil))
        state.setActiveSessionState(id: "s2")
        gate.continuation.yield()
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertNotEqual(state.runtime.model, "glm-5")
    }

    @MainActor
    func testARouteChangedWhileTheReadWasOutStands() async throws {
        let state = makeConnectedState {}
        let gate = AsyncStream<Void>.makeStream()
        state.chatRouteRead = { _, _, _ in
            for await _ in gate.stream { break }
            return SessionRuntimeSnapshot(object: ["model": .string("glm-5")])
        }

        state.handleStreamEvent(.statusUpdate(sessionId: "s1", kind: .other("fallback"), text: nil))
        var picked = state.runtime
        picked.model = "claude-sonnet-5-5"
        state.setRuntime(picked)
        gate.continuation.yield()
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(state.runtime.model, "claude-sonnet-5-5")
    }

    /// A chat kept in the pane (or a chat window): its chip reads its
    /// followed runtime, which takes the fallback's route too.
    @MainActor
    func testAKeptChatsChipTakesTheFallbacksRoute() async throws {
        var reads = 0
        let state = makeConnectedState { reads += 1 }
        let chat = BackgroundChat(sessionIDs: ["beside"], durableSessionID: "beside", title: "Beside",
                                  dashboardID: try XCTUnwrap(state.activeDashboardID), profile: state.activeProfile,
                                  isBotChat: false, rows: [], streamingText: "")
        chat.state.followedRuntime.model = "k3.1-pro"
        state.backgroundChats = [chat]
        state.besideChatIDs = ["beside"]
        addTeardownBlock { @MainActor in
            state.besideChatIDs = nil
            state.backgroundChats = []
        }

        state.handleStreamEvent(.statusUpdate(sessionId: "beside", kind: .other("fallback"), text: "Switching to glm-5"))

        for _ in 0..<50 where chat.state.followedRuntime.model != "glm-5" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(chat.state.followedRuntime.model, "glm-5")
        XCTAssertEqual(chat.state.followedRuntime.provider, "zai")
        XCTAssertEqual(state.runtime.model, "k3.1-pro", "the chat on screen keeps its own route")
    }
}
