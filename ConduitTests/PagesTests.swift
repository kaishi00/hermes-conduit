//
//  PagesTests.swift
//  Conduit
//
//  Live Pages (PagesClient): the `::page{id="…"}` directive, the client's
//  routes and answers, the list's model and a page's storage bridge, each
//  over a request stub that records what it was asked.
//

import XCTest
@testable import Conduit

/// Answers the pages routes from a table and keeps every request.
@MainActor
private final class PagesStub {
    var answers: [String: Result<[String: Any], Error>] = [:]
    private(set) var requests: [(path: String, method: String, body: [String: Any]?)] = []

    func client(profile: String = "default") -> PagesClient {
        PagesClient(profile: profile) { [unowned self] path, method, body in
            self.requests.append((path, method, body))
            guard let answer = self.answers["\(method) \(path)"] else {
                throw DashboardTicketBridgeError.http(status: 404, detail: "Not found")
            }
            return try answer.get()
        }
    }
}

private let base = "/api/plugins/conduit_push/pages"

private func page(_ id: String, title: String, updated: Double, versions: Int = 1, description: String = "") -> [String: Any] {
    ["id": id, "title": title, "description": description, "created_at": 1_000.0, "updated_at": updated,
     "current": versions, "version_count": versions]
}

@MainActor
final class PagesTests: XCTestCase {
    // MARK: - The viewer

    /// A reload that fails keeps the page drawn, says so with Try Again, and
    /// a retry that works draws it afresh.
    func testAFailedReloadKeepsThePageAndARetryDrawsItAfresh() async {
        let stub = PagesStub()
        let meta = Result<[String: Any], Error>.success(["ok": true, "page": page("habits", title: "Habits", updated: 2)])
        stub.answers["GET \(base)/habits?profile=default"] = meta
        stub.answers["GET \(base)/habits/html?profile=default"] = .success(["html": "<p>one</p>"])
        let viewer = PageViewerModel(id: "habits", client: stub.client(), title: "Kept title")
        await viewer.load()
        XCTAssertEqual(viewer.html, "<p>one</p>")
        XCTAssertEqual(viewer.title, "Habits")
        XCTAssertNil(viewer.reloadFailure)
        let drawn = viewer.reloads
        let storage = viewer.storage

        stub.answers["GET \(base)/habits?profile=default"] = .failure(URLError(.timedOut))
        await viewer.load(reloading: true)
        XCTAssertEqual(viewer.html, "<p>one</p>", "the previous copy stays")
        XCTAssertNotNil(viewer.reloadFailure)
        XCTAssertEqual(viewer.reloads, drawn, "nothing new to draw")
        XCTAssertTrue(viewer.storage === storage)

        stub.answers["GET \(base)/habits?profile=default"] = meta
        await viewer.load(reloading: true)
        XCTAssertNil(viewer.reloadFailure)
        XCTAssertEqual(viewer.reloads, drawn + 1, "drawn afresh though its HTML is the same")
        XCTAssertFalse(viewer.storage === storage, "its data is read again")
    }

    /// A page gone from the host isn't kept on screen, and one that never
    /// loaded has no copy to keep.
    func testAPageGoneOrNeverReadShowsWhyInsteadOfACopy() async {
        let stub = PagesStub()
        let viewer = PageViewerModel(id: "habits", client: stub.client(), title: "Habits", version: 3, html: "<p>card</p>")
        XCTAssertTrue(viewer.isOlder, "a version a reply named is read-only")
        await viewer.load(reloading: true) // the stub's 404
        XCTAssertNil(viewer.html)
        XCTAssertNil(viewer.reloadFailure)
        XCTAssertEqual(viewer.failure, AppLocalization.string("Page no longer on the host", table: .chat))

        stub.answers["GET \(base)/habits?profile=default"] = .failure(URLError(.timedOut))
        let unread = PageViewerModel(id: "habits", client: stub.client(), title: "Habits")
        await unread.load()
        XCTAssertNil(unread.html)
        XCTAssertNotNil(unread.failure)
        XCTAssertNil(unread.reloadFailure)
    }

    /// The reply's card says why it isn't drawn, and offers Try Again only
    /// where trying again can help.
    func testAnUnavailableCardSaysWhyAndOffersARetryUnlessThePageIsGone() {
        func card(_ reason: PageUnavailableCard.Reason) -> PageUnavailableCard { PageUnavailableCard(reason: reason) {} }
        XCTAssertEqual(card(.read(.failed("Timed out"))).detail, "Timed out")
        XCTAssertTrue(card(.read(.failed("Timed out"))).offersRetry)
        XCTAssertTrue(card(.read(.unreachable)).offersRetry)
        XCTAssertFalse(card(.read(.gone)).offersRetry)
        XCTAssertEqual(card(.read(.gone)).detail, AppLocalization.string("Page no longer on the host", table: .chat))
        XCTAssertFalse(card(.notDrawn).offersRetry)
        XCTAssertNil(card(.notDrawn).detail)
        XCTAssertFalse(PageUnavailableCard(reason: .read(.unreachable)).offersRetry, "nothing to retry with")
    }

    // MARK: - The directive

    func testAQuotedPageDirectiveIsAPage() {
        XCTAssertEqual(TranscriptDirectives.segments(in: #"::page{id="habit-tracker-x7k2"}"#),
                       [.page(PageDirective(id: "habit-tracker-x7k2"))])
        XCTAssertEqual(TranscriptDirectives.segments(in: #"::page{id="habit-tracker-x7k2" v="3"}"#),
                       [.page(PageDirective(id: "habit-tracker-x7k2", version: 3))])
    }

    func testABarePageDirectiveReadsToo() {
        XCTAssertEqual(TranscriptDirectives.segments(in: "::page{id=habit-tracker-x7k2 v=2}"),
                       [.page(PageDirective(id: "habit-tracker-x7k2", version: 2))])
    }

    func testAPageDirectiveWithABadIDOrVersionStaysText() {
        XCTAssertNil(TranscriptDirectives.segments(in: #"::page{id="Bad ID!"}"#))
        XCTAssertNil(TranscriptDirectives.segments(in: #"::page{id="tracker" v="latest"}"#))
        // Bare too: a version that is no whole number isn't read as left
        // out, which would draw the current page for a reply that named another.
        XCTAssertNil(TranscriptDirectives.segments(in: #"::page{id="tracker" v="1.5"}"#))
        XCTAssertNil(TranscriptDirectives.segments(in: "::page{id=tracker v=1.5}"))
        XCTAssertNil(TranscriptDirectives.segments(in: "::page{id=tracker v=latest}"))
        XCTAssertNil(TranscriptDirectives.segments(in: "::page{id=Bad_ID}"))
        XCTAssertNil(TranscriptDirectives.segments(in: "`::page{id=\"tracker\"}`"))
    }

    func testReadersSayAPageWithoutItsDirective() {
        let said = TranscriptDirectives.naming(in: "Here it is:\n::page{id=\"tracker-1\"}\nEnjoy.")
        XCTAssertFalse(said.contains("::page"))
        XCTAssertTrue(said.contains("(a page in the chat)"))
    }

    func testTheMarkdownParserDrawsAPageCard() {
        let blocks = MarkdownParser.parse("Your tracker:\n\n::page{id=\"tracker-1\"}", recognizesGatewayMedia: false)
        XCTAssertTrue(blocks.contains(.livePage(PageDirective(id: "tracker-1"))))
    }

    // MARK: - The client

    func testTheListIsReadForTheProfileNewestFirst() async throws {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=work"] = .success(["ok": true, "pages": [
            page("older-aaa", title: "Older", updated: 100),
            page("newer-bbb", title: "Newer", updated: 200, versions: 3),
            ["id": "NOT VALID"],
        ]])
        let pages = try await stub.client(profile: "work").list()
        XCTAssertEqual(pages.map(\.id), ["newer-bbb", "older-aaa"])
        XCTAssertEqual(pages.first?.versionCount, 3)
        XCTAssertEqual(pages.first?.updatedAt, Date(timeIntervalSince1970: 200))
    }

    func testMetaListsTheVersionsNewestFirst() async throws {
        let stub = PagesStub()
        var meta = page("tracker-1", title: "Tracker", updated: 300, versions: 2)
        meta["versions"] = [["n": 1, "created_at": 100.0, "size": 10], ["n": 2, "created_at": 300.0, "size": 12, "note": "Adds streaks"]]
        stub.answers["GET \(base)/tracker-1?profile=default"] = .success(["ok": true, "page": meta])
        let read = try await stub.client().meta("tracker-1")
        XCTAssertEqual(read.versions.map(\.number), [2, 1])
        XCTAssertEqual(read.versions.first?.note, "Adds streaks")
        XCTAssertEqual(read.summary.current, 2)
    }

    func testHTMLIsReadAsTheDashboardHandsBackText() async throws {
        let stub = PagesStub()
        stub.answers["GET \(base)/tracker-1/html?v=2&profile=default"] = .success(["value": "<p>v2</p>"])
        let html = try await stub.client().html("tracker-1", version: 2)
        XCTAssertEqual(html, "<p>v2</p>")
    }

    func testAPageTheHostDoesntHaveIsGone() async {
        let stub = PagesStub()
        do {
            _ = try await stub.client().html("missing-page")
            XCTFail("expected gone")
        } catch {
            XCTAssertEqual(error as? PagesClient.Failure, .gone)
        }
    }

    func testDataIsWrittenUnderACheckedKey() async throws {
        let stub = PagesStub()
        stub.answers["PUT \(base)/tracker-1/data/streak?profile=default"] = .success(["ok": true, "key": "streak", "value": 4])
        try await stub.client().setData("tracker-1", key: "streak", value: 4)
        XCTAssertEqual(stub.requests.last?.body?["value"] as? Int, 4)
        do {
            try await stub.client().setData("tracker-1", key: "../escape", value: 1)
            XCTFail("expected a refused key")
        } catch {
            XCTAssertEqual(error as? PagesClient.Failure, .badKey)
        }
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testAnOverLimitAnswerIsTooLarge() async {
        let stub = PagesStub()
        stub.answers["PUT \(base)/tracker-1/data/big?profile=default"] = .failure(
            DashboardTicketBridgeError.http(status: 413, detail: "Too large"))
        do {
            try await stub.client().setData("tracker-1", key: "big", value: "x")
            XCTFail("expected too large")
        } catch {
            XCTAssertEqual(error as? PagesClient.Failure, .tooLarge)
        }
    }

    // MARK: - The list

    private let own = PageSource(profile: "default")

    func testTheListIsSearchedByTitleAndDescription() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("habits-aaa", title: "Habit tracker", updated: 200),
            page("budget-bbb", title: "Budget", updated: 100, description: "Monthly spending"),
        ]])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.shown(query: "habit").map(\.page.id), ["habits-aaa"])
        XCTAssertEqual(model.shown(query: "spending").map(\.page.id), ["budget-bbb"])
        XCTAssertEqual(model.shown(query: "  ").count, 2)
    }

    func testTheChatsSearchFindsPagesByTitleAloneWithAccentsFolded() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("cafe-aaa", title: "Café budget", updated: 200),
            page("habits-bbb", title: "Habit tracker", updated: 100, description: "Budget for the gym"),
        ]])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(PagesListModel.titled(model.rows, query: "cafe").map(\.page.id), ["cafe-aaa"])
        // The description is the list's own search, not Chats'.
        XCTAssertEqual(PagesListModel.titled(model.rows, query: "BUDGET").map(\.page.id), ["cafe-aaa"])
        XCTAssertEqual(PagesListModel.titled(model.rows, query: "  "), [])
    }

    func testABotsOverviewReadsItsOwnStoreWhereItsDashboardKeepsPages() {
        let here = UUID(), far = UUID()
        let source = { (dashboard: UUID?, servesHere: Bool, servesFar: Bool) in
            AppState.botPageSource("furina", far: dashboard, onScreen: here, servesHere: servesHere) { _ in servesFar }
        }
        XCTAssertEqual(source(nil, true, false), PageSource(profile: "furina"))
        XCTAssertNil(source(nil, false, true))
        // Named as far but on screen: this dashboard's own store.
        XCTAssertEqual(source(here, true, false), PageSource(profile: "furina"))
        XCTAssertEqual(source(far, false, true), PageSource(profile: "furina", dashboardID: far))
        XCTAssertNil(source(far, true, false))
    }

    func testEveryStoreIsListedNewestFirstUnderItsOwnName() async {
        let stub = PagesStub()
        let bot = PageSource(profile: "furina", label: "Furina")
        let far = PageSource(profile: "default", label: "Office", dashboardID: UUID())
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("habits-aaa", title: "Habits", updated: 200),
        ]])
        // The same id in another profile is another page.
        stub.answers["GET \(base)?profile=furina"] = .success(["ok": true, "pages": [
            page("habits-aaa", title: "Habits", updated: 300),
            page("trips-ccc", title: "Trips", updated: 100),
        ]])
        let model = PagesListModel()
        await model.reload([own, bot]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.rows.map(\.source.label), ["Furina", nil, "Furina"])
        XCTAssertEqual(model.rows.map(\.page.id), ["habits-aaa", "habits-aaa", "trips-ccc"])
        XCTAssertEqual(Set(model.rows.map(\.id)).count, 3)
        XCTAssertEqual(model.shown(query: "furina").count, 2)
        XCTAssertEqual(V2PagesListDetail.label(model.rows[0]), "Furina")
        // A store that can't be read keeps what it showed; the others still list.
        stub.answers["GET \(base)?profile=furina"] = .failure(DashboardTicketBridgeError.http(status: 500, detail: "Broken"))
        await model.reload([own, bot]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.rows.count, 3)
        // A store no longer read takes its rows with it.
        await model.reload([own, far]) { source in
            source.dashboardID == nil ? stub.client(profile: source.profile) : PagesClient(profile: source.profile) { _, _, _ in
                ["ok": true, "pages": [page("office-ddd", title: "Office", updated: 50)]]
            }
        }
        XCTAssertEqual(model.rows.map(\.page.id), ["habits-aaa", "office-ddd"])
        XCTAssertEqual(model.rows.map(\.source.label), [nil, "Office"])
    }

    func testADeleteTheHostRefusesPutsThePageBack() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
            page("second-bbb", title: "Second", updated: 100),
        ]])
        stub.answers["DELETE \(base)/first-aaa?profile=default"] = .failure(
            DashboardTicketBridgeError.http(status: 500, detail: "Broken"))
        stub.answers["DELETE \(base)/second-bbb?profile=default"] = .success(["ok": true, "deleted": "second-bbb"])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        let refused = await model.delete(model.rows[0], with: stub.client())
        XCTAssertEqual(refused, false)
        XCTAssertEqual(model.rows.map(\.page.id), ["first-aaa", "second-bbb"])
        let deleted = await model.delete(model.rows[1], with: stub.client())
        XCTAssertEqual(deleted, true)
        XCTAssertEqual(model.rows.map(\.page.id), ["first-aaa"])
    }

    /// A read that began before a delete and answers after it listed the
    /// page again until the next refresh (issue 4244).
    func testAReadThatBeganBeforeADeleteDoesNotPutThePageBack() async {
        let stub = PagesStub()
        let both: [String: Any] = ["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
            page("second-bbb", title: "Second", updated: 100),
        ]]
        stub.answers["GET \(base)?profile=default"] = .success(both)
        stub.answers["DELETE \(base)/first-aaa?profile=default"] = .success(["ok": true, "deleted": "first-aaa"])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }

        // The second read's answer is held until the delete has finished.
        var release: CheckedContinuation<Void, Never>?
        let slow = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return both
        }
        let reading = Task { await model.reload([own]) { _ in slow } }
        while release == nil { await Task.yield() }
        let deleted = await model.delete(model.rows[0], with: stub.client())
        XCTAssertEqual(deleted, true)
        release?.resume()
        await reading.value

        XCTAssertEqual(model.rows.map(\.page.id), ["second-bbb"])
        XCTAssertEqual(model.phase, .loaded)
        // The next read is the host's word again.
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [page("second-bbb", title: "Second", updated: 100)]])
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.rows.map(\.page.id), ["second-bbb"])
    }

    /// A refresh begun while the delete is still with the host can answer
    /// with the page listed too (#4262's review).
    func testAReadBegunWhileADeleteIsUnderWayDoesNotPutThePageBack() async {
        let stub = PagesStub()
        let both: [String: Any] = ["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
            page("second-bbb", title: "Second", updated: 100),
        ]]
        stub.answers["GET \(base)?profile=default"] = .success(both)
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }

        // The delete's answer is held while a whole refresh runs.
        var release: CheckedContinuation<Void, Never>?
        let slow = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return ["ok": true, "deleted": "first-aaa"]
        }
        let first = model.rows[0]
        let deleting = Task { await model.delete(first, with: slow) }
        while release == nil { await Task.yield() }
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.rows.map(\.page.id), ["second-bbb"])
        release?.resume()
        let deleted = await deleting.value
        XCTAssertEqual(deleted, true)
        XCTAssertEqual(model.rows.map(\.page.id), ["second-bbb"])
    }

    /// A delete that answers after the list was reset (another dashboard)
    /// leaves the next list alone, a page with the same name included.
    func testADeleteThatAnswersAfterAResetLeavesTheNextListAlone() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
        ]])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }

        var release: CheckedContinuation<Void, Never>?
        let slow = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return ["ok": true, "deleted": "first-aaa"]
        }
        let first = model.rows[0]
        let deleting = Task { await model.delete(first, with: slow) }
        while release == nil { await Task.yield() }
        model.reset()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        release?.resume()
        _ = await deleting.value
        XCTAssertEqual(model.rows.map(\.page.id), ["first-aaa"])
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.rows.map(\.page.id), ["first-aaa"])
    }

    /// A delete that fails after the list was reset has nothing to report:
    /// the alert would show over the next dashboard's list (issue 4244).
    func testADeleteThatFailsAfterAResetReportsNothing() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
        ]])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }

        var release: CheckedContinuation<Void, Never>?
        let failing = PagesClient(profile: "default") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            throw DashboardTicketBridgeError.http(status: 500, detail: "Broken")
        }
        let first = model.rows[0]
        let deleting = Task { await model.delete(first, with: failing) }
        while release == nil { await Task.yield() }
        model.reset()
        release?.resume()
        let outcome = await deleting.value
        XCTAssertNil(outcome)
        XCTAssertTrue(model.rows.isEmpty)

        // A confirmation still up over the reset: its row is no longer on
        // the list, so nothing is sent and nothing reported.
        var sent = 0
        let counting = PagesClient(profile: "default") { _, _, _ in
            sent += 1
            return ["ok": true]
        }
        let unsent = await model.delete(first, with: counting)
        XCTAssertNil(unsent)
        XCTAssertEqual(sent, 0)
    }

    /// A refresh under the confirmation changed the page's title: it is
    /// still the page asked for, so the delete is sent (#4273's review).
    func testADeleteFindsAPageARefreshRetitled() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
        ]])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        let asked = model.rows[0]
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("first-aaa", title: "Renamed", updated: 300),
        ]])
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertNotEqual(model.rows[0], asked)

        var sent = 0
        let counting = PagesClient(profile: "default") { _, _, _ in
            sent += 1
            return ["ok": true, "deleted": "first-aaa"]
        }
        let deleted = await model.delete(asked, with: counting)
        XCTAssertEqual(deleted, true)
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(model.rows.isEmpty)
    }

    /// A confirmation still up over a dashboard switch never deletes the
    /// next dashboard's page of the same profile and id (#4273's review).
    func testADeleteAskedBeforeAResetLeavesTheNextDashboardsSamePageAlone() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .success(["ok": true, "pages": [
            page("first-aaa", title: "First", updated: 200),
        ]])
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        let asked = model.rows[0]
        model.reset()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        XCTAssertEqual(model.rows.map(\.id), [asked.id])

        var sent = 0
        let counting = PagesClient(profile: "default") { _, _, _ in
            sent += 1
            return ["ok": true, "deleted": "first-aaa"]
        }
        let outcome = await model.delete(asked, with: counting)
        XCTAssertNil(outcome)
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(model.rows.map(\.page.id), ["first-aaa"])
    }

    func testAFailedReadSaysWhy() async {
        let stub = PagesStub()
        stub.answers["GET \(base)?profile=default"] = .failure(DashboardTicketBridgeError.http(status: 500, detail: "Broken"))
        let model = PagesListModel()
        await model.reload([own]) { stub.client(profile: $0.profile) }
        guard case .failed = model.phase else { return XCTFail("expected a failure, got \(model.phase)") }
    }

    // MARK: - Storage

    func testStorageReadsOnceAndAnswersAsJSON() async {
        let stub = PagesStub()
        stub.answers["GET \(base)/tracker-1/data?profile=default"] = .success(["ok": true, "data": ["streak": 3, "name": "Run"]])
        let storage = PageStorage(pageID: "tracker-1", client: stub.client())
        let streak = await storage.answer(["op": "get", "key": "streak"])
        XCTAssertEqual(streak.reply, "3")
        let keys = await storage.answer(["op": "keys"])
        XCTAssertEqual(keys.reply, #"["name","streak"]"#)
        let missing = await storage.answer(["op": "get", "key": "nothing"])
        XCTAssertNil(missing.reply)
        XCTAssertNil(missing.error)
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testASetGoesToTheHostThenAnswersFromHere() async {
        let stub = PagesStub()
        stub.answers["GET \(base)/tracker-1/data?profile=default"] = .success(["ok": true, "data": [:]])
        stub.answers["PUT \(base)/tracker-1/data/done?profile=default"] = .success(["ok": true])
        stub.answers["DELETE \(base)/tracker-1/data/done?profile=default"] = .success(["ok": true, "removed": true])
        let storage = PageStorage(pageID: "tracker-1", client: stub.client())
        let set = await storage.answer(["op": "set", "key": "done", "value": #"{"monday":true}"#])
        XCTAssertNil(set.error)
        XCTAssertEqual((stub.requests.last?.body?["value"] as? [String: Any])?["monday"] as? Bool, true)
        let read = await storage.answer(["op": "get", "key": "done"])
        XCTAssertEqual(read.reply, #"{"monday":true}"#)
        _ = await storage.answer(["op": "remove", "key": "done"])
        let gone = await storage.answer(["op": "get", "key": "done"])
        XCTAssertNil(gone.reply)
    }

    func testTwoSetsInFlightAtOnceBothStay() async {
        // The first key's save is still on its way to the host when the second lands.
        let client = PagesClient(profile: "default") { path, method, _ in
            if method == "PUT", path.contains("/data/first") {
                for _ in 0..<20 { await Task.yield() }
            }
            return method == "GET" ? ["ok": true, "data": [:]] : ["ok": true]
        }
        let storage = PageStorage(pageID: "tracker-1", client: client)
        _ = await storage.answer(["op": "keys"])
        let first = Task { await storage.answer(["op": "set", "key": "first", "value": "1"]) }
        let second = Task { await storage.answer(["op": "set", "key": "second", "value": "2"]) }
        let one = await first.value
        let two = await second.value
        XCTAssertNil(one.error)
        XCTAssertNil(two.error)
        let readFirst = await storage.answer(["op": "get", "key": "first"])
        let readSecond = await storage.answer(["op": "get", "key": "second"])
        XCTAssertEqual(readFirst.reply, "1")
        XCTAssertEqual(readSecond.reply, "2", "the later save isn't overwritten by the earlier one's older copy")
    }

    func testStorageRefusesBadCallsWithACode() async {
        let stub = PagesStub()
        stub.answers["GET \(base)/tracker-1/data?profile=default"] = .success(["ok": true, "data": [:]])
        let storage = PageStorage(pageID: "tracker-1", client: stub.client())
        let badKey = await storage.answer(["op": "get", "key": "no spaces"])
        XCTAssertEqual(badKey.error, "bad_key")
        // `data/..` would be the page's own route: a remove there would delete the page.
        let climbing = await storage.answer(["op": "remove", "key": ".."])
        XCTAssertEqual(climbing.error, "bad_key")
        XCTAssertFalse(PagesClient.isDataKey("."))
        XCTAssertTrue(PagesClient.isDataKey("a..b"))
        let unknown = await storage.answer(["op": "drop"])
        XCTAssertEqual(unknown.error, "bad_request")
        let notJSON = await storage.answer(["op": "set", "key": "a", "value": "{nope"])
        XCTAssertEqual(notJSON.error, "bad_request")
        let huge = String(repeating: "x", count: PageStorageBridge.maximumValueBytes + 1)
        let tooLarge = await storage.answer(["op": "set", "key": "a", "value": "\"\(huge)\""])
        XCTAssertEqual(tooLarge.error, "too_large")
    }

    func testAnOlderVersionsStorageIsReadOnly() async {
        let stub = PagesStub()
        stub.answers["GET \(base)/tracker-1/data?profile=default"] = .success(["ok": true, "data": ["a": 1]])
        let storage = PageStorage(pageID: "tracker-1", client: stub.client(), readOnly: true)
        let read = await storage.answer(["op": "get", "key": "a"])
        XCTAssertEqual(read.reply, "1")
        let write = await storage.answer(["op": "set", "key": "a", "value": "2"])
        XCTAssertEqual(write.error, "read_only")
        XCTAssertFalse(stub.requests.contains { $0.method == "PUT" })
    }

    // MARK: - A file a page opens

    private let fileRoute = "GET /api/plugins/conduit_push/artifacts/file?path=%2Fsrv%2Fout%2FQ3%20report.pdf&profile=work"
    private let filePath = "/srv/out/Q3 report.pdf"

    private func row(exists: Bool = true) -> [String: Any] {
        ["kind": "document", "source": "delivered", "path": filePath, "name": "Q3 report.pdf", "exists": exists,
         "session_id": "s1", "message_id": 4, "timestamp": 1_000.0]
    }

    func testAListedFileIsReadForTheProfile() async throws {
        let stub = PagesStub()
        stub.answers[fileRoute] = .success(["ok": true, "file": row()])
        let item = try await stub.client(profile: "work").file(filePath)
        XCTAssertEqual(item?.path, filePath)
        XCTAssertEqual(item?.exists, true)
        stub.answers[fileRoute] = .success(["ok": true, "file": NSNull()])
        let unlisted = try await stub.client(profile: "work").file(filePath)
        XCTAssertNil(unlisted)
    }

    func testAFileThatCannotOpenSaysWhyToThePageAndTheUser() async {
        let stub = PagesStub()
        let client = stub.client(profile: "work")
        let appState = AppState()
        let resolver = GatewayMediaDataURLResolver(appState: appState, profile: "work")
        func opened(_ path: String?) async -> (code: String?, files: PageFiles) {
            let files = PageFiles()
            return (await files.open(path, client: client, files: resolver), files)
        }
        let old = await opened(filePath)
        XCTAssertEqual(old.code, "unavailable", "a plugin without the route")
        stub.answers[fileRoute] = .success(["ok": true, "file": NSNull()])
        let unlisted = await opened(filePath)
        XCTAssertEqual(unlisted.code, "not_listed")
        XCTAssertTrue(unlisted.files.saysFailure)
        XCTAssertNil(unlisted.files.shown)
        stub.answers[fileRoute] = .success(["ok": true, "file": row(exists: false)])
        let gone = await opened(filePath)
        XCTAssertEqual(gone.code, "gone")
        XCTAssertEqual(gone.files.failure, .gone)
        let asked = stub.requests.count
        let empty = await opened("  ")
        XCTAssertEqual(empty.code, "bad_request")
        let none = await opened(nil)
        XCTAssertEqual(none.code, "bad_request")
        XCTAssertEqual(stub.requests.count, asked, "nothing to ask the host")
    }

    func testAPageThatLeftOpensNothingAndSaysNothing() async {
        let files = PageFiles()
        var release: CheckedContinuation<Void, Never>?
        let row = row()
        let client = PagesClient(profile: "work") { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return ["ok": true, "file": row]
        }
        let first = Task { await files.open(filePath, client: client, files: nil) }
        while release == nil { await Task.yield() }
        let second = await files.open(filePath, client: client, files: nil)
        XCTAssertEqual(second, "busy")
        files.leave()
        release?.resume()
        let answer = await first.value
        XCTAssertEqual(answer, "unavailable")
        XCTAssertFalse(files.saysFailure)
        XCTAssertNil(files.shown)
    }

    func testATapOpensOneFileAndSoon() {
        var now = Date(timeIntervalSince1970: 100)
        let tap = PageTap(now: { now })
        XCTAssertFalse(tap.take(), "nobody tapped")
        tap.tapped()
        XCTAssertTrue(tap.take())
        XCTAssertFalse(tap.take(), "one tap, one file")
        tap.tapped()
        now += PageTap.lastsFor
        XCTAssertFalse(tap.take(), "the tap was a while ago")
        tap.tapped()
        tap.forget()
        XCTAssertFalse(tap.take(), "the tap was in the page before")
    }

    func testAPageOpensAFileOnlyForATap() async {
        let coordinator = HTMLPreviewWebView.Coordinator()
        var asked: [String?] = []
        coordinator.opensFile = { asked.append($0); return nil }
        let untapped = await coordinator.openFile(filePath)
        XCTAssertEqual(untapped, "not_allowed")
        XCTAssertTrue(asked.isEmpty)
        coordinator.tap.tapped()
        let tapped = await coordinator.openFile(filePath)
        XCTAssertNil(tapped)
        XCTAssertEqual(asked, [filePath])
    }

    func testOnlyOpenFileReachesTheOpener() async {
        let stub = PagesStub()
        stub.answers["GET \(base)/tracker-1/data?profile=default"] = .success(["ok": true, "data": ["a": 1]])
        stub.answers["PUT \(base)/tracker-1/data/a?profile=default"] = .success(["ok": true])
        var asked: [String?] = []
        let handler = PageStorageHandler(PageStorage(pageID: "tracker-1", client: stub.client())) {
            asked.append($0)
            return "not_listed"
        }
        let opened = await handler.answer(["op": "openFile", "value": filePath])
        XCTAssertNil(opened.reply)
        XCTAssertEqual(opened.error, "not_listed")
        let read = await handler.answer(["op": "get", "key": "a"])
        XCTAssertEqual(read.reply, "1")
        let saved = await handler.answer(["op": "set", "key": "a", "value": "2"])
        XCTAssertNil(saved.error)
        XCTAssertEqual(asked, [filePath])
    }

    /// Only a page with storage gets the tap script, in a world the page can't post from.
    func testOnlyALivePageListensForTaps() {
        let proxy = MarkupMessageProxy(HTMLPreviewWebView.Coordinator())
        let plain = HTMLPreviewWebView.configuration(reportsHeight: false, handler: proxy, tap: PageTap())
        XCTAssertTrue(plain.userContentController.userScripts.isEmpty)
        let storage = PageStorage(pageID: "tracker-1", client: PagesStub().client())
        let live = HTMLPreviewWebView.configuration(reportsHeight: false, handler: proxy, storage: storage, tap: PageTap())
        XCTAssertEqual(live.userContentController.userScripts.map(\.source), [PageTap.source])
        XCTAssertNotEqual(PageTap.world, .page)
        XCTAssertTrue(PageStorageBridge.script.contains("openFile"))
        XCTAssertFalse(PageStorageBridge.script.contains(PageTap.messageHandlerName))
    }

    // MARK: - The page around it

    /// A `<head>` written in a comment took the storage script, and the
    /// theme, into the comment (issue 4244).
    func testThePreludeSkipsAHeadWrittenInAComment() throws {
        let theme = HTMLPreviewTheme(light: true)
        let page = HTMLPreviewPage.framed(
            "<!doctype html><!-- <head> goes here --><html><head><title>T</title></head><body><script>go()</script></body></html>",
            theme: theme, presentation: .fullScreen, storage: true)
        let comment = try XCTUnwrap(page.range(of: "-->"))
        let bridge = try XCTUnwrap(page.range(of: PageStorageBridge.messageHandlerName))
        let title = try XCTUnwrap(page.range(of: "<title>"))
        XCTAssertLessThan(comment.upperBound, bridge.lowerBound)
        XCTAssertLessThan(bridge.lowerBound, title.lowerBound)
        // Only a commented head: the prelude still lands outside the comment.
        let headless = HTMLPreviewPage.framed("<!-- <head> --><p>Hi</p>", theme: theme, presentation: .fullScreen, storage: true)
        let handed = try XCTUnwrap(headless.range(of: PageStorageBridge.messageHandlerName))
        XCTAssertLessThan(handed.lowerBound, try XCTUnwrap(headless.range(of: "<!--")).lowerBound)
        // The comment closes inside the tag it holds: the real head is next,
        // not one after a later comment.
        let unclosed = HTMLPreviewPage.framed(
            "<!-- <head --><html><head><title>T</title></head><body><!-- later --><textarea><head></textarea></body></html>",
            theme: theme, presentation: .fullScreen, storage: true)
        let early = try XCTUnwrap(unclosed.range(of: PageStorageBridge.messageHandlerName))
        XCTAssertLessThan(early.lowerBound, try XCTUnwrap(unclosed.range(of: "<title>")).lowerBound)
    }

    func testOnlyAPageWithStorageIsHandedIt() throws {
        let theme = HTMLPreviewTheme(light: true)
        let withStorage = HTMLPreviewPage.framed("<html><head></head><body><script>go()</script></body></html>",
                                                 theme: theme, presentation: .fullScreen, storage: true)
        XCTAssertTrue(withStorage.contains(PageStorageBridge.messageHandlerName))
        // Handed before the page's own scripts, and not replaced after them.
        let bridge = try XCTUnwrap(withStorage.range(of: PageStorageBridge.messageHandlerName)).lowerBound
        XCTAssertLessThan(bridge, try XCTUnwrap(withStorage.range(of: "go()")).lowerBound)
        XCTAssertEqual(withStorage.components(separatedBy: "window.hermes=").count, 2)
        XCTAssertTrue(withStorage.contains("undelivered"))

        let plain = HTMLPreviewPage.framed("<p>hi</p>", theme: theme, presentation: .inline)
        XCTAssertFalse(plain.contains(PageStorageBridge.messageHandlerName))
        XCTAssertTrue(plain.contains("undelivered"))
    }

    // MARK: - The tab

    func testLivePagesIsAnOptionalTabOffUntilTurnedOn() {
        XCTAssertTrue(V2TabLayout.optional.contains(.pages))
        XCTAssertTrue(V2TabLayout.standard.isHidden(.pages))
        // Places takes the fifth place a full bar has: Tasks makes room.
        var layout = V2TabLayout(stored: ["bots", "chats", "-tasks", "places", "settings"])
        layout.setHidden(.pages, false)
        XCTAssertTrue(layout.shown.contains(.pages))
        XCTAssertEqual(V2TabLayout(stored: layout.stored), layout)
    }

    func testTheViewerDrawsAPageOnlyUpToWhatACardDraws() {
        let cap = HTMLPreviewPage.maximumDocumentBytes
        XCTAssertTrue(PageViewerModel.draws(String(repeating: "a", count: cap)))
        XCTAssertFalse(PageViewerModel.draws(String(repeating: "a", count: cap + 1)))
        // Bytes, not characters: a page of wide characters is measured as it's sent.
        XCTAssertFalse(PageViewerModel.draws(String(repeating: "é", count: cap / 2 + 1)))
    }
}
