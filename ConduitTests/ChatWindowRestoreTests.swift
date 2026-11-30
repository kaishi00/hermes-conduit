import XCTest
@testable import Conduit

/// Chat windows kept to reopen after a quit (issue 931).
final class ChatWindowRestoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "ChatWindowRestoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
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
}
