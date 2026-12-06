//
//  ChatCategoriesTests.swift
//  ConduitTests
//
//  Chat categories (ChatCategories, issue 3658): chats filed across
//  profiles by name, headings in the synced order, the rest by day, and
//  nothing changed while no chat is filed.
//

import XCTest
@testable import Conduit

final class ChatCategoriesTests: XCTestCase {
    /// With no chat filed there are no headings: the list is as before.
    func testNothingFiledDrawsNoHeadings() {
        let split = ChatCategories().sections(["a", "b"]) { _ in nil }
        XCTAssertTrue(split.headings.isEmpty)
        XCTAssertEqual(split.unfiled, ["a", "b"])
    }

    /// A chat is filed under its pin id, found by any of its ids, in its
    /// own profile, and filing again drops the ids it was kept under.
    func testAChatIsFoundByAnyOfItsIdsInItsProfile() {
        var categories = ChatCategories().filing(["root", "s2"], pinID: "root", profile: "default", under: " Work ")
        XCTAssertEqual(categories.name(of: ["s3", "root"], profile: "default"), "Work")
        XCTAssertNil(categories.name(of: ["root"], profile: "coder"))
        categories = categories.filing(["root", "s2"], pinID: "root", profile: "default", under: nil)
        XCTAssertNil(categories.name(of: ["root"], profile: "default"))
        XCTAssertTrue(categories.isEmpty)
    }

    /// Headings group by name in any case, across profiles, in the saved
    /// order, each with its chats in list order; the rest stay by day.
    func testHeadingsFollowTheOrderAndKeepListOrder() {
        let categories = ChatCategories(
            order: BotOrder(names: ["Home"]),
            chats: ["default": ["a": "Work", "c": "home"], "coder": ["b": "Work"]]
        )
        let filed = ["a": "Work", "b": "work", "c": "home"]
        let split = categories.sections(["a", "x", "b", "c"]) { filed[$0] }
        XCTAssertEqual(split.headings.map(\.name), ["home", "Work"])
        XCTAssertEqual(split.headings.map(\.items), [["c"], ["a", "b"]])
        XCTAssertEqual(split.unfiled, ["x"])
        XCTAssertEqual(categories.names, ["home", "Work"])
    }

    /// A rename refiles every chat in every profile and keeps its place; a
    /// delete takes them out and drops it from the order.
    func testRenameAndDeleteRefileEveryProfile() {
        let categories = ChatCategories(
            order: BotOrder(names: ["Work", "Home"]),
            chats: ["default": ["a": "Work"], "coder": ["b": "work", "c": "Home"]]
        )
        let renamed = categories.refiling("Work", to: "Job")
        XCTAssertEqual(renamed.order.names, ["Job", "Home"])
        XCTAssertEqual(renamed.name(of: ["b"], profile: "coder"), "Job")
        let deleted = renamed.refiling("Job", to: nil)
        XCTAssertEqual(deleted.order.names, ["Home"])
        XCTAssertNil(deleted.name(of: ["a"], profile: "default"))
        XCTAssertEqual(deleted.chats, ["coder": ["c": "Home"]])
    }

    /// Move Earlier and Move Later swap neighbours among the shown headings.
    func testMovingAHeading() {
        let categories = ChatCategories(chats: ["default": ["a": "Work", "b": "Home"]])
        XCTAssertEqual(categories.moving("Home", by: -1, shown: ["Work", "Home"]).order.names, ["Home", "Work"])
    }

    /// The synced value goes out and comes back the same, blank names and
    /// ids dropped, so the desktop and other phones read one shape.
    func testTheSyncedValueRoundTrips() {
        let categories = ChatCategories(
            order: BotOrder(names: ["Work"]),
            chats: ["default": ["a": "Work"]]
        )
        XCTAssertEqual(ChatCategories(value: categories.value), categories)
        XCTAssertNil(ChatCategories().value)
        let read = ChatCategories(value: ["order": ["  ", "Work"], "chats": ["default": ["a": " ", "": "Work", "b": "Home"]]])
        XCTAssertEqual(read.order.names, ["Work"])
        XCTAssertEqual(read.chats, ["default": ["b": "Home"]])
    }

    /// A deleted profile's filings go; the others stay.
    func testForgettingAProfile() {
        let categories = ChatCategories(chats: ["default": ["a": "Work"], "coder": ["b": "Work"]])
        XCTAssertEqual(categories.forgetting(profile: "coder").chats, ["default": ["a": "Work"]])
        XCTAssertEqual(categories.forgetting(profile: " Coder ").chats, ["default": ["a": "Work"]])
    }

    /// Manage Categories… covers categories with no visible heading (such as
    /// pinned-only chats): names still list them, and renaming/deleting updates
    /// filings and folded state cleanly (issue 3939).
    @MainActor
    func testManageCategoriesPromptAndPinnedOnlyRenameDelete() {
        XCTAssertEqual(ChatCategoryPrompt.manage.id, "manage")
        XCTAssertEqual(ChatCategoryPrompt.manage, .manage)

        let defaults = UserDefaults(suiteName: "ChatCategoriesTests.\(UUID().uuidString)")!
        let appState = AppState(defaults: defaults)
        let savedFolded = UserDefaults.standard.string(forKey: ChatCategories.foldedKey)
        defer {
            if let savedFolded {
                UserDefaults.standard.set(savedFolded, forKey: ChatCategories.foldedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ChatCategories.foldedKey)
            }
        }
        UserDefaults.standard.set(BotCategories.key("PinnedCat"), forKey: ChatCategories.foldedKey)

        appState.setChatCategories(ChatCategories(
            order: BotOrder(names: ["PinnedCat"]),
            chats: ["default": ["p1": "PinnedCat"]]
        ))
        XCTAssertEqual(appState.chatCategories.names, ["PinnedCat"])

        appState.renameChatCategory("PinnedCat", to: "RenamedCat")
        XCTAssertEqual(appState.chatCategories.names, ["RenamedCat"])
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: ChatCategories.foldedKey),
            BotCategories.key("RenamedCat")
        )

        appState.deleteChatCategory("RenamedCat")
        XCTAssertTrue(appState.chatCategories.names.isEmpty)
        XCTAssertTrue(appState.chatCategories.isEmpty)
    }

    /// Filing a pinned chat in a category takes it out of Pinned and says
    /// so; taking a chat out of a category, or filing an unpinned one,
    /// leaves the pin alone (Eric, 2026-12-05, desktop#1358).
    @MainActor
    func testFilingAPinnedChatUnpinsItAndSaysSo() {
        let suite = "ChatCategoriesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let chat = SessionSummary(
            id: "a", alternateIds: [], title: "Atlas", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        appState.toggleSessionPinned(chat)
        XCTAssertTrue(appState.isSessionPinned(chat))

        appState.fileChat(chat, under: "Work")
        XCTAssertEqual(appState.chatCategory(chat), "Work")
        XCTAssertFalse(appState.isSessionPinned(chat), "filed, it leaves Pinned")
        // The catalog's own wording, whatever language the runner uses.
        let title = "Atlas", category = "Work"
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("“\(title)” moved from Pinned to \(category).", table: .chat)
        )

        // Out of its category: the pin isn't touched.
        appState.toggleSessionPinned(chat)
        appState.pinSyncNotice = nil
        appState.fileChat(chat, under: nil)
        XCTAssertNil(appState.chatCategory(chat))
        XCTAssertTrue(appState.isSessionPinned(chat))
        XCTAssertNil(appState.pinSyncNotice)

        // An unpinned chat files with no notice.
        appState.toggleSessionPinned(chat)
        appState.fileChat(chat, under: "Home")
        XCTAssertFalse(appState.isSessionPinned(chat))
        XCTAssertNil(appState.pinSyncNotice)

        // Another profile's row in All, pinned by Hermes' flag: the row
        // handed in still says pinned, but the notice follows the unpin.
        appState.profiles = ["default", "work"]
        var theirs = SessionSummary(
            id: "b", alternateIds: [], title: "Brook", model: "Hermes", updatedLabel: "now",
            profile: "work", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        theirs.isPinned = true
        XCTAssertTrue(appState.isOtherProfileRow(theirs))
        XCTAssertTrue(appState.isSessionPinned(theirs))
        appState.fileChat(theirs, under: "Work")
        let theirTitle = "Brook"
        XCTAssertEqual(
            appState.pinSyncNotice?.message,
            AppLocalization.string("“\(theirTitle)” moved from Pinned to \(category).", table: .chat)
        )
    }

    private struct Row: Identifiable { let id: String }

    /// A heading marks the unread and waiting chats it hides: all of them
    /// folded, else only those past Show more (Eric, 2026-12-05).
    func testHiddenMarksCountWhatTheHeadingHides() {
        let all = (0..<7).map { Row(id: "r\($0)") }
        let shown = Array(all.prefix(5))
        let unread: (Row) -> Bool = { ["r1", "r6"].contains($0.id) }
        let waiting: (Row) -> Bool = { ["r2", "r5"].contains($0.id) }
        let open = ChatCategories.hiddenMarks(all: all, shown: shown, collapsed: false, key: \.id, isUnread: unread, isWaiting: waiting)
        XCTAssertEqual(open.unreadCount, 1)
        XCTAssertEqual(open.waitingCount, 1)
        let folded = ChatCategories.hiddenMarks(all: all, shown: shown, collapsed: true, key: \.id, isUnread: unread, isWaiting: waiting)
        XCTAssertEqual(folded.unreadCount, 2)
        XCTAssertEqual(folded.waitingCount, 2)
        let everyRow = ChatCategories.hiddenMarks(all: all, shown: all, collapsed: false, key: \.id, isUnread: unread, isWaiting: waiting)
        XCTAssertEqual(everyRow.unreadCount, 0)
        XCTAssertEqual(everyRow.waitingCount, 0)
        // Two profiles' chats with one id: told apart by the key, the hidden twin still counts.
        let twins = [Row(id: "a"), Row(id: "a")]
        let scoped = Array(zip(["p1", "p2"], twins))
        let twinMarks = ChatCategories.hiddenMarks(
            all: scoped, shown: [scoped[0]], collapsed: false,
            key: { $0.0 + $0.1.id }, isUnread: { $0.0 == "p2" }, isWaiting: { _ in false }
        )
        XCTAssertEqual(twinMarks.unreadCount, 1)
    }

    /// Today's unfiled chats sit over the headings, older days under them.
    func testTodayGoesAboveTheHeadings() {
        let groups = [ChatListSection.today, .yesterday, .older].map { ChatListSection.DateGroup(section: $0, nodes: []) }
        let split = ChatListSection.aroundHeadings(groups)
        XCTAssertEqual(split.above.map(\.section), [.today])
        XCTAssertEqual(split.below.map(\.section), [.yesterday, .older])
        XCTAssertTrue(ChatListSection.aroundHeadings(Array(groups.dropFirst())).above.isEmpty)
    }
}
