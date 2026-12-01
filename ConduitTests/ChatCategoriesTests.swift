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
}
