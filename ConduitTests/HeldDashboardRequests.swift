//
//  HeldDashboardRequests.swift
//  ConduitTests
//
//  A dashboard bridge whose requests wait for the test to answer them. They
//  go out the way they do while the phone app is in the background (without
//  the page, #378), which is the one path that doesn't depend on WebKit's
//  nondeterministic page callbacks in the test host.
//

import Foundation
import XCTest
@testable import Conduit

@MainActor
final class HeldDashboardRequests {
    struct Sent {
        let method: String
        let path: String
        var query: String? = nil
        var body: Data? = nil
    }

    let bridge: DashboardTicketBridge
    /// Every request sent, oldest first, answered or not.
    private(set) var sent: [Sent] = []
    private var waiting: [(url: URL, method: String, continuation: CheckedContinuation<(Data, URLResponse), Error>)] = []
    /// Set by `shutdown()`: later requests fail at once rather than wait.
    private var isShutDown = false
    /// Answers a `/mutation-snapshot` read at once with an empty object,
    /// rather than holding it for the test. Every `sendSessionMutation`
    /// asks for one before its write, and a test about the write itself
    /// need not answer both.
    var answersMutationSnapshots = false

    init(baseURL: String, dashboardID: UUID? = nil) {
        bridge = DashboardTicketBridge(baseURL: baseURL, dashboardID: dashboardID)
        bridge.webViewCanRun = { false }
        if let host = URL(string: baseURL)?.host,
           let cookie = HTTPCookie(properties: [.name: "session", .value: "held", .domain: host, .path: "/"]) {
            bridge.backgroundIssuedCookies = [cookie]
        }
        // Weak: a request a test left running (an early read it didn't
        // take, still in its cookie lookup) can reach here after the test.
        bridge.loadWithoutPageForTesting = { [weak self] request in
            guard let self, !self.isShutDown else { throw URLError(.cancelled) }
            let method = request.httpMethod ?? "GET"
            self.sent.append(Sent(
                method: method,
                path: request.url?.path ?? "",
                query: request.url?.query,
                body: request.httpBody
            ))
            if self.answersMutationSnapshots, method == "GET", let url = request.url,
               url.path.hasSuffix("/mutation-snapshot") {
                let data = try JSONSerialization.data(withJSONObject: [String: Any](), options: [.fragmentsAllowed])
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (data, response)
            }
            return try await withCheckedThrowingContinuation { continuation in
                self.waiting.append((request.url ?? URL(fileURLWithPath: "/"), method, continuation))
            }
        }
    }

    /// The queries of the requests still waiting, oldest first.
    var waitingQueries: [String] { waiting.map { $0.url.query ?? "" } }

    /// Waits until `count` requests have been sent in all.
    func waitForRequests(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        // A cap, not a timing: the cookie lookup before each request can
        // wait on WebKit's store for up to 2s.
        for _ in 0..<1_000 where sent.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(sent.count, count, "requests sent", file: file, line: line)
    }

    /// Waits until `count` requests with `method` have been sent in all.
    /// Another read may go through the same bridge meanwhile (a list read
    /// the app starts, a cold page's own GET), so a test about one kind of
    /// request counts that kind rather than every request.
    func waitForRequests(_ count: Int, method: String,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1_000 where matching(method).count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(matching(method).count, count, "\(method) requests sent",
                                    file: file, line: line)
    }

    /// The requests sent with `method`, oldest first.
    func requests(method: String) -> [Sent] { matching(method) }

    private func matching(_ method: String) -> [Sent] { sent.filter { $0.method == method } }

    /// Answers the oldest request still waiting, once one is, or the one
    /// `at` that place among those waiting, oldest first.
    func answer(
        _ json: Any = [String: Any](),
        status: Int = 200,
        at place: Int = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<1_000 where waiting.count <= place {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard waiting.count > place else {
            XCTFail("no request is waiting for an answer there", file: file, line: line)
            return
        }
        let (url, _, continuation) = waiting.remove(at: place)
        let data = try JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed])
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        continuation.resume(returning: (data, response))
    }

    /// Answers the oldest request still waiting with `method`, once one is,
    /// leaving any other request waiting.
    func answer(
        _ json: Any = [String: Any](),
        status: Int = 200,
        toMethod method: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<1_000 where !waiting.contains(where: { $0.method == method }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let place = waiting.firstIndex(where: { $0.method == method }) else {
            XCTFail("no \(method) request is waiting for an answer", file: file, line: line)
            return
        }
        try await answer(json, status: status, at: place, file: file, line: line)
    }

    /// Answers the oldest request still waiting whose path ends in
    /// `suffix`, once one is, leaving any other request waiting.
    func answer(
        _ json: Any,
        toPathEnding suffix: String,
        status: Int = 200,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<1_000 where !waiting.contains(where: { $0.url.path.hasSuffix(suffix) }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let place = waiting.firstIndex(where: { $0.url.path.hasSuffix(suffix) }) else {
            XCTFail("no request to \(suffix) is waiting for an answer", file: file, line: line)
            return
        }
        try await answer(json, status: status, at: place, file: file, line: line)
    }

    /// Answers the oldest request still waiting whose query holds
    /// `fragment`, once one is, leaving any other request waiting.
    func answer(
        _ json: Any,
        toQueryContaining fragment: String,
        status: Int = 200,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        func matches(_ url: URL) -> Bool { url.query?.contains(fragment) ?? false }
        for _ in 0..<1_000 where !waiting.contains(where: { matches($0.url) }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let place = waiting.firstIndex(where: { matches($0.url) }) else {
            XCTFail("no request with \(fragment) is waiting for an answer", file: file, line: line)
            return
        }
        try await answer(json, status: status, at: place, file: file, line: line)
    }

    /// Fails every request still waiting, so nothing is left suspended.
    /// Releases every request held and fails any sent later, so a test
    /// that gives up early never hangs on a request made after it (#2759
    /// review, issue 2763).
    func shutdown() {
        isShutDown = true
        releaseAll()
    }

    func releaseAll() {
        let held = waiting
        waiting.removeAll()
        for (_, _, continuation) in held {
            continuation.resume(throwing: URLError(.cancelled))
        }
    }
}
