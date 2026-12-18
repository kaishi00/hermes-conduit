//
//  DashboardDroppedReadRetryTests.swift
//  ConduitTests
//
//  A dashboard read whose request died at the network layer goes out once
//  more before the failure reaches the user (#4845). A device changing its
//  network path — Wi-Fi or VPN flapping, a tablet waking — kills the request
//  in flight; WebKit answers "TypeError: Load failed" and the page-free path
//  answers URLSession's words and error code for the connection going away.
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

    func testTheClassifierNamesTransportDeaths() {
        for words in [
            "TypeError: Load failed",                                  // WebKit's fetch death
            "The Internet connection appears to be offline.",          // URLSession, path down
            "The network connection was lost.",                        // URLSession, path died mid-flight
            "Could not connect to the server.",                        // URLSession, nothing answered
            "A server with the specified hostname could not be found." // URLSession, DNS path gone
        ] {
            XCTAssertTrue(DashboardTicketBridge.isDroppedFetchTransport(status: 0, detail: words), words)
        }
        // The form a host without Foundation's friendly strings carries: the
        // generic sentence, where the code is the only signal in it. The
        // page-free path appends the code beside the sentence for exactly
        // this reader (#4845).
        for generic in [
            "The operation couldn't be completed. (NSURLErrorDomain error -1005.)",
            "The operation couldn't be completed. (NSURLErrorDomain error -1009.)"
        ] {
            XCTAssertTrue(DashboardTicketBridge.isDroppedFetchTransport(status: 0, detail: generic), generic)
        }
    }

    func testTheClassifierLeavesSlowAnswersAndRealAnswersAlone() {
        for (status, words) in [
            (0, "AbortError: The user aborted a request."),
            (0, "The request timed out."),
            (0, "The operation timed out."),
            (0, "The operation couldn't be completed. (NSURLErrorDomain error -1001.)"),  // the timeout's number, same as its words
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

    // MARK: - The seam

    /// A bridge whose requests go out page-free (the way background requests
    /// do), recorded in order, answered by the scripted outcomes below.
    @MainActor
    private final class Harness {
        let bridge: DashboardTicketBridge
        private(set) var methods: [String] = []
        private(set) var paths: [String] = []
        private var failures: [Error] = []
        private var scriptedAnswers: [[String: Any]] = []
        private var failForever: Error?

        init() throws {
            let baseURL = "https://dashboard.example.test"
            bridge = DashboardTicketBridge(baseURL: baseURL, dashboardID: nil)
            bridge.webViewCanRun = { false }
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
