//
//  KeptCardTests.swift
//  Conduit
//
//  A reply's card kept as a Live Page (KeptCards): keeping it, reading and
//  refreshing it, and where what the user sets in it goes.
//

import XCTest
@testable import Conduit

@MainActor
final class KeptCardTests: XCTestCase {
    private let base = "/api/plugins/conduit_push/pages"
    private var answers: [String: Result<[String: Any], Error>] = [:]
    private var requests: [(call: String, body: [String: Any]?)] = []

    private var client: PagesClient {
        PagesClient(profile: "default") { [unowned self] path, method, body in
            self.requests.append(("\(method) \(path)", body))
            guard let answer = self.answers["\(method) \(path)"] else {
                throw DashboardTicketBridgeError.http(status: 404, detail: "Not found")
            }
            return try answer.get()
        }
    }

    private func card(_ text: String, version: Int = 1, filled: [String] = ["wait"], problems: [String] = []) -> [String: Any] {
        let item: [String: Any] = ["kind": "text", "text": text]
        let card: [String: Any] = ["type": "composed", "title": "Queue", "sections": [["items": [item]]]]
        return ["ok": true, "page": ["card": card, "markdown": text, "markup": "<Text>\(text)</Text>", "filled": filled,
                                     "version": version, "refreshed_at": 1_790_000_000.0, "problems": problems] as [String: Any]]
    }

    private func text(_ kept: KeptCard?) -> String? { kept?.shown.card?.sections.first?.elements.first?.text }

    private func serve(current: Int = 1) {
        let page: [String: Any] = ["id": "queue", "title": "Queue", "kind": "card", "current": current,
                                   "versions": (1...current).map { ["n": $0] }]
        answers["GET \(base)/queue?profile=default"] = .success(["ok": true, "page": page])
        answers["GET \(base)/queue/card?profile=default"] = .success(card("12 minutes", version: current))
        answers["POST \(base)/queue/refresh?profile=default"] = .success(card("9 minutes", version: current))
    }

    func testKeepingACardSendsItsMarkupAndTheChatsIDs() async throws {
        answers["POST \(base)?profile=default"] = .success(["ok": true, "page": ["id": "queue", "title": "Queue", "kind": "card"]])
        let page = try await client.keep("<Text>Hi</Text>", sessionIDs: ["a", "b", "c", "d", "e"])
        XCTAssertTrue(page.summary.isCard)
        XCTAssertEqual(requests.first?.body?["markup"] as? String, "<Text>Hi</Text>")
        XCTAssertEqual(requests.first?.body?["sessions"] as? [String], ["a", "b", "c", "d"])
        XCTAssertEqual(PageSummary(["id": "habits"])?.isCard, false)
    }

    func testAnAnswerThatIsNoCardIsRefused() {
        XCTAssertNil(KeptCard(["version": 1]))
        XCTAssertNil(KeptCard(["version": 1, "card": ["type": "weather"]]))
    }

    /// It opens as its card, never as HTML, with its live values asked when
    /// they're a few minutes old; Reload asks them now.
    func testAKeptCardOpensAsItsCardAndAsksForItsLiveValues() async {
        serve()
        let viewer = PageViewerModel(id: "queue", client: client, title: "Kept")
        await viewer.load()
        XCTAssertEqual(viewer.title, "Queue")
        XCTAssertNil(viewer.html)
        XCTAssertEqual(text(viewer.card), "9 minutes")
        XCTAssertEqual(requests.last?.body?["max_age"] as? Double, PagesClient.cardFreshFor)
        XCTAssertFalse(requests.contains { $0.call.contains("/html") })

        await viewer.load(reloading: true)
        XCTAssertEqual(viewer.reloads, 1)
        XCTAssertEqual(requests.last?.body?["max_age"] as? Double, 0)
    }

    func testValuesTheHostCantHaveStayAsTheyWereAndSaySo() async {
        serve()
        answers["POST \(base)/queue/refresh?profile=default"] = .failure(URLError(.timedOut))
        let viewer = PageViewerModel(id: "queue", client: client, title: "Queue")
        await viewer.load()
        XCTAssertEqual(text(viewer.card), "12 minutes")
        XCTAssertTrue(viewer.hasStaleValues)
        XCTAssertNil(viewer.reloadFailure, "the page itself was read")

        answers["POST \(base)/queue/refresh?profile=default"] = .success(card("12 minutes", problems: ["wait: no answer"]))
        await viewer.refreshValues(maxAge: 0)
        XCTAssertTrue(viewer.hasStaleValues)
        answers["POST \(base)/queue/refresh?profile=default"] = .success(card("8 minutes"))
        await viewer.refreshValues(maxAge: 0)
        XCTAssertFalse(viewer.hasStaleValues)
        XCTAssertEqual(text(viewer.card), "8 minutes")
    }

    func testAnOlderVersionAndACardWithNothingLiveAskForNothing() async {
        serve(current: 2)
        answers["GET \(base)/queue/card?v=1&profile=default"] = .success(card("Yesterday"))
        let older = PageViewerModel(id: "queue", client: client, title: "Queue", version: 1)
        await older.load()
        XCTAssertEqual(text(older.card), "Yesterday")
        XCTAssertTrue(older.isOlder)

        answers["GET \(base)/queue/card?profile=default"] = .success(card("Boil first", version: 2, filled: []))
        let still = PageViewerModel(id: "queue", client: client, title: "Queue")
        await still.load()
        XCTAssertEqual(text(still.card), "Boil first")
        XCTAssertFalse(requests.contains { $0.call.contains("/refresh") })
    }

    func testAKeptCardGoneFromTheHostIsntLeftOnScreen() async {
        serve()
        let viewer = PageViewerModel(id: "queue", client: client, title: "Queue")
        await viewer.load()
        answers = [:]
        await viewer.load(reloading: true)
        XCTAssertNil(viewer.card)
        XCTAssertTrue(viewer.isGone)
    }

    /// What the user sets is the page's data; a read-only version saves none of it.
    func testWhatTheUserSetsInAKeptCardIsThePagesData() async {
        let state: [[String: Any]] = [["name": "people", "number": 4]]
        answers["GET \(base)/queue/data?profile=default"] = .success(["ok": true, "data": ["card-state": state]])
        answers["PUT \(base)/queue/data/card-state?profile=default"] = .success(["ok": true])
        let access = client.cardState("queue", key: "queue", readOnly: false)
        let read = await access.read()
        XCTAssertEqual(CardCode.savedState(read?["queue"])["people"] as? Int, 4)
        let saved = await access.save(["key": "queue", "title": "Queue", "state": state])
        XCTAssertTrue(saved)
        XCTAssertEqual((requests.last?.body?["value"] as? [[String: Any]])?.first?["number"] as? Int, 4)

        let count = requests.count
        let ignored = await client.cardState("queue", key: "queue", readOnly: true).save(["state": state])
        XCTAssertTrue(ignored)
        XCTAssertEqual(requests.count, count)
        answers = [:]
        let unread = await access.read()
        XCTAssertNil(unread, "a page that can't be read saves nothing over what it keeps")
    }
}
