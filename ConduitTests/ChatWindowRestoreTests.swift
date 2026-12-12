import XCTest
@testable import Conduit

/// Chat windows kept to reopen after a quit (issue 931).
final class ChatWindowRestoreTests: XCTestCase {
    private let suiteName = "ChatWindowRestoreTests-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suiteName) ?? .standard

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func window(_ key: String) -> SavedChatWindow {
        SavedChatWindow(
            key: key,
            dashboardID: UUID(),
            profile: "default",
            sessionIDs: [key, "runtime-\(key)"],
            durableSessionID: key,
            title: "Chat \(key)"
        )
    }

    func testKeptWindowsComeBackAsSaved() {
        let kept = [window("a"), window("b")]
        SavedChatWindows.write(kept, defaults)
        XCTAssertEqual(SavedChatWindows.read(defaults), kept)
    }

    func testAtMostAsManyAsCanHaveWindowsAreKept() {
        let kept = (0..<6).map { window("chat-\($0)") }
        SavedChatWindows.write(kept, defaults)
        XCTAssertEqual(SavedChatWindows.read(defaults), Array(kept.prefix(AppState.chatWindowLimit)))
    }

    func testTheSwitchIsOnUntilTurnedOffAndOffKeepsNothing() {
        XCTAssertTrue(SavedChatWindows.isEnabled(defaults))
        SavedChatWindows.write([window("a")], defaults)
        defaults.set(false, forKey: SavedChatWindows.enabledKey)
        XCTAssertEqual(SavedChatWindows.read(defaults), [])
        SavedChatWindows.write([window("b")], defaults)
        defaults.set(true, forKey: SavedChatWindows.enabledKey)
        XCTAssertEqual(SavedChatWindows.read(defaults), [])
    }

    func testAnEmptyListForgetsTheKeptWindows() {
        SavedChatWindows.write([window("a")], defaults)
        SavedChatWindows.write([], defaults)
        XCTAssertNil(defaults.data(forKey: SavedChatWindows.listKey))
    }

    func testADroppedConnectionKeepsTheWindowAndARefusedChatDoesNot() {
        XCTAssertTrue(AppState.isPassingReopenFailure(HermesError.connectionClosed))
        XCTAssertTrue(AppState.isPassingReopenFailure(HermesError.notConnected))
        XCTAssertTrue(AppState.isPassingReopenFailure(HermesError.timeout("session.resume")))
        XCTAssertTrue(AppState.isPassingReopenFailure(CancellationError()))
        XCTAssertFalse(AppState.isPassingReopenFailure(HermesError.invalidResponse))
        XCTAssertFalse(AppState.isPassingReopenFailure(NSError(domain: "rpc", code: -32000)))
    }

    @MainActor
    func testReopenChatWindowExitsPromptlyOnTaskCancellation() async throws {
        let saved = window("cancel-window-\(UUID().uuidString)")
        let previous = SavedChatWindows.read()
        SavedChatWindows.write([saved])
        addTeardownBlock { SavedChatWindows.write(previous) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let reopenTask = Task { @MainActor in
            await appState.reopenChatWindow(saved.key)
        }
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        reopenTask.cancel()
        let reopened = await reopenTask.value
        let elapsed = ContinuousClock.now - start

        XCTAssertFalse(reopened)
        XCTAssertLessThan(elapsed, .seconds(2), "cancelled reopenChatWindow must exit promptly instead of waiting 60s")
    }
}
