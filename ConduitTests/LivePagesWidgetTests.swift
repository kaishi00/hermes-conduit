import XCTest
@testable import Conduit

final class LivePagesWidgetTests: XCTestCase {
    private let workspace = WidgetWorkspaceID(dashboardID: UUID(), profile: "default")

    private func make(_ slug: String = "habits", in scope: WidgetWorkspaceID? = nil,
                      title: String = "Habits", version: Int = 1) -> LivePagesWidgetSnapshot.Page {
        .init(workspace: scope ?? workspace, slug: slug, title: title, summary: "One\n  two",
              version: version, updated: Date(timeIntervalSince1970: 80))
    }

    func testPinSurvivesRenameButNeverFollowsTheSameSlugIntoAnotherProfileOrDashboard() {
        let pin = make().id
        let renamed = make(title: "Weekly", version: 3)
        let latest = make("latest")
        let list = LivePagesWidgetSnapshot(workspace: workspace, pages: [latest, renamed])
        XCTAssertEqual(list.selection(pin: pin, limit: 3), [renamed])
        XCTAssertEqual(list.selection(pin: nil, limit: 1), [latest])
        XCTAssertEqual(LivePagesWidgetSnapshot(workspace: workspace, pages: [latest]).selection(pin: pin, limit: 6), [])
        for other in [WidgetWorkspaceID(dashboardID: UUID(), profile: workspace.profile),
                      WidgetWorkspaceID(dashboardID: workspace.dashboardID, profile: "other")] {
            let elsewhere = LivePagesWidgetSnapshot(workspace: other, pages: [make(in: other)])
            XCTAssertTrue(elsewhere.selection(pin: pin, limit: 1).isEmpty)
        }
    }

    func testBoundedSingleLineListingAndDuplicates() {
        let page = make(title: String(repeating: "a", count: 140))
        XCTAssertEqual(page.title.count, 120)
        XCTAssertEqual(page.summary, "One two")
        let pages = [page, page] + (1...110).map { make("page-\($0)") }
        let list = LivePagesWidgetSnapshot(workspace: workspace, pages: pages)
        XCTAssertEqual(list.pages.count, 100)
        XCTAssertEqual(list.selection(pin: nil, limit: 2).map(\.slug), ["habits", "page-1"])
    }

    func testTapIsStrictAndContainsNoPageTextOrProfile() {
        let link = LivePagesWidgetLink(page: make())
        let snapshot = LivePagesWidgetSnapshot(workspace: workspace, pages: [make()])
        XCTAssertEqual(snapshot.resolve(link, in: workspace), make())
        XCTAssertNil(snapshot.resolve(link, in: nil))
        XCTAssertNil(snapshot.resolve(link, in: WidgetWorkspaceID(dashboardID: UUID(), profile: workspace.profile)))
        XCTAssertNil(snapshot.resolve(.list, in: workspace))
        let raw = link.url.absoluteString
        XCTAssertFalse(raw.contains("habits"))
        XCTAssertFalse(raw.contains("default"))
        XCTAssertEqual(LivePagesWidgetLink(url: link.url), link)
        XCTAssertEqual(LivePagesWidgetLink(url: LivePagesWidgetLink.list.url), .list)
        for bad in [raw + "?profile=other", raw + "#x", raw + "/", String(raw.dropLast()),
                    raw.replacingOccurrences(of: "widget", with: "user@widget"),
                    "conduit://widget/live-pages/other", "conduit://widget/live-pages/%61ll"] {
            XCTAssertNil(LivePagesWidgetLink(url: URL(string: bad)!))
        }
    }

    func testReplacementClearingAndCorruptData() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = LivePagesWidgetSnapshot(workspace: workspace, pages: [make()])
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(first, at: url))
        XCTAssertFalse(try LivePagesWidgetSnapshot.replace(first, at: url))
        XCTAssertEqual(LivePagesWidgetSnapshot.read(from: url), first)
        try Data("invalid".utf8).write(to: url)
        XCTAssertNil(LivePagesWidgetSnapshot.read(from: url))
        XCTAssertTrue(try LivePagesWidgetSnapshot.replace(nil, at: url))
        XCTAssertFalse(try LivePagesWidgetSnapshot.replace(nil, at: url))
        XCTAssertNil(LivePagesWidgetSnapshot.read(from: url))
    }
}
