//
//  DashboardDroppedReadRetryTests.swift
//  ConduitTests
//
//  A dashboard read whose request died at the network layer goes out once
//  more before the failure reaches the user (#4845). A device changing its
//  network path — Wi-Fi or VPN flapping, a tablet waking — kills the request
//  in flight; WebKit answers "TypeError: Load failed" and the page-free path
//  fails with URLSession's code for the connection going away.
//  Neither says anything about the dashboard, and a read is safe to repeat. Writes are
//  not, and stay single-send. Slow answers (aborts, timeouts) are a
//  different condition and are not retried. Synthetic host only
//  (dashboard.example.test); every request goes out through the page-free
//  test seam, the way background requests do, so no WebKit nondeterminism.
//

import Foundation
import XCTest
@testable import Conduit

@MainActor
final class DashboardDroppedReadRetryTests: XCTestCase {

    // MARK: - The transport classifier

    func testThePagesFetchDeathIsADroppedRead() {
        XCTAssertTrue(DashboardTicketBridge.isDroppedFetchTransport(status: 0, detail: "TypeError: Load failed"))
    }

    /// URLSession's deaths are known by their code, which no locale or host
    /// renames: any of them, not a list of the usual ones (issue 5687).
    func testURLSessionDeathsAreKnownByTheirCode() {
        for code in [
            URLError.Code.networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
            .dnsLookupFailed, .secureConnectionFailed, .cannotParseResponse, .badServerResponse, .unknown
        ] {
            XCTAssertTrue(DashboardTicketBridge.asksAgain(after: code), "\(code)")
        }
    }

    /// A cancel, a spent time budget, and what another try can't change.
    func testCancelsTimeoutsAndRefusalsAreNotAskedAgain() {
        for code in [
            URLError.Code.cancelled, .timedOut, .badURL, .appTransportSecurityRequiresSecureConnection,
            .serverCertificateUntrusted, .clientCertificateRequired, .dataNotAllowed
        ] {
            XCTAssertFalse(DashboardTicketBridge.asksAgain(after: code), "\(code)")
        }
    }

    func testTheClassifierLeavesSlowAnswersAndRealAnswersAlone() {
        for (status, words) in [
            (0, "AbortError: The user aborted a request."),
            (0, "The request timed out."),
            (0, "The operation timed out."),
            (0, "response_too_large"),
            (404, "The network connection was lost."), // a status means an answer came back
            (502, "Load failed from behind the proxy")
        ] {
            XCTAssertFalse(DashboardTicketBridge.isDroppedFetchTransport(status: status, detail: words), words)
        }
    }

    // MARK: - The one retry

    func testADroppedReadIsAskedAgainAndLands() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.networkConnectionLost))
        h.thenAnswer(["rows": [1, 2, 3]])
        let answer = try await h.bridge.requestJSON(path: "/api/test/read")
        XCTAssertEqual(answer["rows"] as? [Int], [1, 2, 3])
        XCTAssertEqual(h.paths, ["/api/test/read", "/api/test/read"], "the read went out twice, no more")
    }

    /// The history page is a POST that only reads — the read the failed
    /// resume actually made in the field (#4845) — and is safe to repeat.
    func testADroppedHistoryPageReadIsAskedAgain() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.notConnectedToInternet))
        h.thenAnswer(["page": ["hello"]])
        let answer = try await h.bridge.requestJSON(
            path: "/api/history/page",
            method: "POST",
            body: ["session_id": "s1", "limit": 50],
            readsOnly: true
        )
        XCTAssertEqual(answer["page"] as? [String], ["hello"])
        XCTAssertEqual(h.paths, ["/api/history/page", "/api/history/page"])
        XCTAssertEqual(h.methods, ["POST", "POST"])
    }

    func testAWriteIsSentOnceEvenWhenThePathDies() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.networkConnectionLost))
        h.thenAnswer(["ok": true])
        do {
            _ = try await h.bridge.requestJSON(
                path: "/api/test/write",
                method: "POST",
                body: ["value": 1]
            )
            XCTFail("the death of a write must reach the caller, not be replayed")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 0)
            XCTAssertTrue(detail.lowercased().contains("network connection was lost")
                || detail.contains("NSURLErrorDomain error -1005"), detail)
        }
        XCTAssertEqual(h.paths, ["/api/test/write"], "a write is never sent a second time")
    }

    /// The caller hears the same words as before the retry existed: the
    /// failure's own sentence, nothing added to it.
    func testAFailedRetryKeepsTheWordsTheCallerHeard() async throws {
        let h = try Harness()
        h.alwaysFail(with: URLError(.networkConnectionLost))
        do {
            _ = try await h.bridge.requestJSON(path: "/api/test/dead")
            XCTFail("the read must fail once its one retry died too")
        } catch DashboardTicketBridgeError.http(_, let detail) {
            XCTAssertEqual(detail, URLError(.networkConnectionLost).localizedDescription)
        }
    }

    /// A read whose caller paces its own sends is sent once.
    func testAReadThatOptsOutIsSentOnce() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.networkConnectionLost))
        h.thenAnswer(["ok": true])
        do {
            _ = try await h.bridge.requestJSON(
                path: "/api/test/recall",
                method: "POST",
                body: ["query": "x"],
                readsOnly: true,
                retriesDroppedRead: false
            )
            XCTFail("an opted-out read hears its first failure")
        } catch DashboardTicketBridgeError.http(let status, _) {
            XCTAssertEqual(status, 0)
        }
        XCTAssertEqual(h.paths, ["/api/test/recall"])
    }

    func testATimeoutIsSentOnce() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.timedOut))
        h.thenAnswer(["ok": true])
        do {
            _ = try await h.bridge.requestJSON(path: "/api/test/slow")
            XCTFail("a slow answer must reach the caller as the failure it is")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 0)
            XCTAssertTrue(detail.lowercased().contains("timed out")
                || detail.contains("NSURLErrorDomain error -1001"), detail)
        }
        XCTAssertEqual(h.paths, ["/api/test/slow"], "a slow answer is not a dropped read")
    }

    func testASecondDropReachesTheCaller() async throws {
        let h = try Harness()
        h.alwaysFail(with: URLError(.networkConnectionLost))
        do {
            _ = try await h.bridge.requestJSON(path: "/api/test/dead")
            XCTFail("the read must fail once its one retry died too")
        } catch DashboardTicketBridgeError.http(let status, let detail) {
            XCTAssertEqual(status, 0)
            XCTAssertTrue(detail.lowercased().contains("network connection was lost")
                || detail.contains("NSURLErrorDomain error -1005"), detail)
        }
        XCTAssertEqual(h.paths.count, 2, "exactly one retry, never a loop")
    }

    func testACancelledReadIsNotReSent() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: CancellationError())
        h.thenAnswer(["ok": true])
        do {
            _ = try await h.bridge.requestJSON(path: "/api/test/cancelled")
            XCTFail("cancellation must reach the caller")
        } catch is CancellationError {
            // The read heard its caller stop, as before this change.
        }
        XCTAssertEqual(h.paths, ["/api/test/cancelled"])
    }

    /// Issue 5687: a chat's history failed in 0.00 to 0.14 s, sooner than
    /// the retry's wait, on a code the retry didn't list.
    func testAReadCutOffInItsHandshakeIsAskedAgain() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.secureConnectionFailed))
        h.thenAnswer(["ok": true])
        let answer = try await h.bridge.requestJSON(path: "/api/test/read")
        XCTAssertEqual(answer["ok"] as? Bool, true)
        XCTAssertEqual(h.paths, ["/api/test/read", "/api/test/read"])
        XCTAssertEqual(h.events, ["Dashboard read answered when asked again, after network error -1200 (TLS error)"])
    }

    /// A read that landed is no failed step in the connection's summary,
    /// which knows one by its words, whatever the first try died of.
    func testARecoveredReadIsNoFailedStep() async throws {
        for code in [URLError.Code.secureConnectionFailed, .dnsLookupFailed, .networkConnectionLost, .cannotParseResponse] {
            let h = try Harness()
            h.failFirstAttempt(with: URLError(code))
            h.thenAnswer(["ok": true])
            _ = try await h.bridge.requestJSON(path: "/api/test/read")
            var timeline = ConnectionTimeline(trigger: "Test")
            h.events.forEach { timeline.record($0) }
            XCTAssertEqual(timeline.events.count, 1, "\(code)")
            XCTAssertEqual(timeline.failedSteps, [], "\(code)")
        }
    }

    // MARK: - What the Connection timeline says

    func testTheTimelineSaysWhatFailedAndHowOftenItWasAsked() async throws {
        let twice = try Harness()
        twice.alwaysFail(with: URLError(.networkConnectionLost))
        _ = try? await twice.bridge.requestJSON(path: "/api/test/dead")
        XCTAssertEqual(twice.events, [
            "Dashboard read got no answer, asked twice: network error -1005 (connection lost), then network error -1005 (connection lost)"
        ])
        let once = try Harness()
        once.alwaysFail(with: URLError(.timedOut))
        _ = try? await once.bridge.requestJSON(path: "/api/test/slow")
        XCTAssertEqual(once.events, ["Dashboard read got no answer, asked once: network error -1001 (timed out)"])
    }

    /// The caller's own cancel is no failure of the network's.
    func testACancelledReadIsNoFailedRead() async throws {
        let h = try Harness()
        h.failFirstAttempt(with: URLError(.cancelled))
        do {
            _ = try await h.bridge.requestJSON(path: "/api/test/cancelled")
            XCTFail("cancellation must reach the caller")
        } catch is CancellationError {}
        XCTAssertEqual(h.paths, ["/api/test/cancelled"])
        XCTAssertEqual(h.events, [])
    }

    /// WebKit's words can name a host; the timeline's never do.
    func testThePagesFailuresAreToldApartInFixedWords() {
        XCTAssertEqual(DashboardTicketBridge.pageFailureCause("TypeError: Load failed (host.example.test)"),
                       "the page's request lost its connection")
        XCTAssertEqual(DashboardTicketBridge.pageFailureCause("TypeError: cancelled"),
                       "WebKit cancelled the page's request")
        XCTAssertEqual(DashboardTicketBridge.pageFailureCause("AbortError: Fetch is aborted"),
                       "the page's request timed out or was aborted")
        XCTAssertEqual(DashboardTicketBridge.pageFailureCause("Error at host.example.test"),
                       "the page's request ended for another reason")
    }

    // MARK: - The seam

    /// A bridge whose requests go out page-free (the way background requests
    /// do), recorded in order, answered by the scripted outcomes below.
    @MainActor
    private final class Harness {
        let bridge: DashboardTicketBridge
        private(set) var methods: [String] = []
        private(set) var paths: [String] = []
        private(set) var events: [String] = []
        private var failures: [Error] = []
        private var scriptedAnswers: [[String: Any]] = []
        private var failForever: Error?

        init() throws {
            let baseURL = "https://dashboard.example.test"
            bridge = DashboardTicketBridge(baseURL: baseURL, dashboardID: nil)
            bridge.webViewCanRun = { false }
            // The page's own load says its steps here too, whenever it starts.
            bridge.onPageEvent = { [weak self] event in
                if event.hasPrefix("Dashboard read ") { self?.events.append(event) }
            }
            let host = try XCTUnwrap(URL(string: baseURL)?.host)
            let cookie = try XCTUnwrap(HTTPCookie(properties: [
                .name: "session", .value: "test", .domain: host, .path: "/"
            ]))
            bridge.backgroundIssuedCookies = [cookie]
            bridge.loadWithoutPageForTesting = { [weak self] request in
                guard let self, let url = request.url else { throw URLError(.badURL) }
                self.methods.append(request.httpMethod ?? "GET")
                self.paths.append(url.path)
                if let error = self.takeFailure() {
                    throw error
                }
                let json = self.takeAnswer() ?? [String: Any]()
                let data = try JSONSerialization.data(withJSONObject: json)
                let response = try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
                )
                return (data, response)
            }
        }

        func failFirstAttempt(with error: Error) { failures.append(error) }
        func alwaysFail(with error: Error) { failForever = error }
        func thenAnswer(_ json: [String: Any]) { scriptedAnswers.append(json) }

        private func takeFailure() -> Error? {
            if let error = failures.first {
                failures.removeFirst()
                return error
            }
            return failForever
        }

        private func takeAnswer() -> [String: Any]? {
            guard !scriptedAnswers.isEmpty else { return nil }
            return scriptedAnswers.removeFirst()
        }
    }
}
