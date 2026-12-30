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
    /// Thrown after the failure is recorded when no request is waiting for
    /// an answer, so the test stops there: an answer it never gave would
    /// otherwise leave the code under test waiting, and the test with it,
    /// before the teardown that releases held requests could run.
    struct NoWaitingRequest: Error {}

    struct Sent {
        let method: String
        let path: String
        var query: String? = nil
        var body: Data? = nil
    }

    /// A request nobody answers ends as timed out after this long, far past
    /// any wait here: the test fails on its own checks, and the log names
    /// the request. Without it the test hung until its time limit ended the
    /// test process (the 2026-12-24 Nightly), and nothing said on what.
    private static let unansweredLimit: Duration = .seconds(60)

    let bridge: DashboardTicketBridge
    /// Every request sent, oldest first, answered or not.
    private(set) var sent: [Sent] = []
    private var waiting: [(url: URL, method: String, number: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>)] = []
    /// Set by `shutdown()`: later requests fail at once rather than wait.
    private var isShutDown = false

    init(baseURL: String, dashboardID: UUID? = nil) {
        bridge = DashboardTicketBridge(baseURL: baseURL, dashboardID: dashboardID)
        bridge.webViewCanRun = { false }
        // Never the simulator's own WebKit store: a loaded runner stalls it
        // past the 2s cookie wait, and a request with a shorter deadline (a
        // GPT-Live recall gets 1.5s) then ends before it's sent. A test about
        // the cookie wait sets its own.
        bridge.webKitCookiesForTesting = { _ in [] }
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
            let number = self.sent.count
            return try await withCheckedThrowingContinuation { continuation in
                self.waiting.append((request.url ?? URL(fileURLWithPath: "/"), method, number, continuation))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.unansweredLimit)
                    self?.giveUp(onRequest: number)
                }
            }
        }
    }

    /// The queries of the requests still waiting, oldest first.
    var waitingQueries: [String] { waiting.map { $0.url.query ?? "" } }

    /// Waits until `count` requests have been sent in all.
    func waitForRequests(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        // A cap, not a timing: a loaded runner can take a while to get to
        // the send.
        for _ in 0..<1_000 where sent.count < count {
            if isShutDown { break }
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
            if isShutDown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(matching(method).count, count, "\(method) requests sent",
                                    file: file, line: line)
    }

    /// Waits until `count` requests with `method` to `path` have been sent in
    /// all, and returns them, oldest first: the same chat can send another
    /// request of that kind elsewhere, and either can come first. Exactly
    /// `count` at that moment: one more already sent by then fails the test.
    func requests(_ count: Int, method: String, path: String,
                  file: StaticString = #filePath, line: UInt = #line) async throws -> [Sent] {
        func found() -> [Sent] { matching(method).filter { $0.path == path } }
        for _ in 0..<1_000 where found().count < count {
            if isShutDown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(found().count, count, "\(method) requests to \(path)", file: file, line: line)
        return found()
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
            if isShutDown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard waiting.count > place else {
            XCTFail("no request is waiting for an answer there", file: file, line: line)
            throw NoWaitingRequest()
        }
        let (url, _, _, continuation) = waiting.remove(at: place)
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
            if isShutDown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let place = waiting.firstIndex(where: { $0.method == method }) else {
            XCTFail("no \(method) request is waiting for an answer", file: file, line: line)
            throw NoWaitingRequest()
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
            if isShutDown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let place = waiting.firstIndex(where: { $0.url.path.hasSuffix(suffix) }) else {
            XCTFail("no request to \(suffix) is waiting for an answer", file: file, line: line)
            throw NoWaitingRequest()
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
            if isShutDown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let place = waiting.firstIndex(where: { matches($0.url) }) else {
            XCTFail("no request with \(fragment) is waiting for an answer", file: file, line: line)
            throw NoWaitingRequest()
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

    private func giveUp(onRequest number: Int) {
        guard let place = waiting.firstIndex(where: { $0.number == number }) else { return }
        let (url, method, _, continuation) = waiting.remove(at: place)
        print("HeldDashboardRequests: nothing answered \(method) \(url.path)?\(url.query ?? "")")
        continuation.resume(throwing: URLError(.timedOut))
    }

    func releaseAll() {
        let held = waiting
        waiting.removeAll()
        for (_, _, _, continuation) in held {
            continuation.resume(throwing: URLError(.cancelled))
        }
    }
}
