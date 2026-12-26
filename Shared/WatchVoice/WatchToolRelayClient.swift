//
//  WatchToolRelayClient.swift
//  Conduit Watch app (built into Conduit too, for its tests)
//
//  A Watch call's web_search and recall_memory through the push relay, over
//  the Watch's own internet, for while the iPhone can't be reached (wrist
//  down), its chat search and reading (plugin 0.18, wrist up or down), its
//  Hermes jobs when the grant carries them
//  (WatchJobRelay.swift), and a fresh Gemini token when it carries
//  live_token (WatchLiveToken). The call's grant came from the iPhone with the
//  session; each call is sealed with it (WatchToolRelay.swift), held open
//  on the relay until Hermes answers, and opened here. Anything that
//  doesn't get an answer falls back to the iPhone's path.
//

import Foundation

@MainActor
final class WatchToolRelayClient {
    enum Outcome {
        /// Hermes' answer, as its route would give it.
        case answered([String: Any])
        /// The relay timed out. The host may not have picked up the call.
        case timedOut
        /// Not answered this way; `grantGone` when the grant can't be used
        /// again (closed, expired, spent), `sent` when the call went out,
        /// which spends one of the grant's calls here.
        case unavailable(reason: String, grantGone: Bool, sent: Bool)

        /// For logs.
        var logLabel: String {
            switch self {
            case .answered: return "answered"
            case .timedOut: return "timedOut"
            case .unavailable: return "unavailable"
            }
        }
    }

    /// The relay holds a call 25 s for Hermes; this waits a little longer.
    static let requestTimeout: TimeInterval = 35
    /// A grant this close to its end isn't used.
    static let expiryMargin: TimeInterval = 30

    /// Shared ephemeral session for production relay calls. `WatchToolRelayNoRedirects`
    /// is stateless, so reusing one session avoids leaking a URLSession+delegate
    /// pair for every short-lived grant.
    static let session: URLSession = makeSession(protocolClasses: nil)

    private static func makeSession(protocolClasses: [AnyClass]?) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.requestTimeout
        configuration.timeoutIntervalForResource = Self.requestTimeout + 5
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        // The relay key travels in a header: never to another host.
        return URLSession(configuration: configuration, delegate: WatchToolRelayNoRedirects(), delegateQueue: nil)
    }

    let grantID: String
    let memoryScope: UUID?
    let tools: Set<String>
    let expiresAt: Date?
    /// Jobs one call may start this way; 0 without jobs.
    let maxJobs: Int
    /// The model may answer approvals (the user's setting on the iPhone).
    let voiceApprovals: Bool
    /// The user's profiles a job may name, where the host runs jobs on
    /// others; nil otherwise.
    let jobProfiles: [WatchVoiceWire.JobProfileName]?
    /// Those others, lowercased.
    let hostJobProfiles: Set<String>
    private let grantURL: URL
    private let watchKey: String
    private let keys: WatchToolSeal.Keys
    private let maxCalls: Int
    // nonisolated(unsafe): deinit only invalidates a per-instance test session.
    nonisolated(unsafe) private let session: URLSession
    private let ownsSession: Bool
    private(set) var callsSent = 0
    private(set) var isGone = false
    private var inFlight = 0
    private var closing = false
    private var closeSent = false

    /// Nil for a grant that can't be read or doesn't use https.
    /// `protocolClasses` is for tests.
    init?(_ grant: WatchVoiceWire.DirectToolGrant, protocolClasses: [AnyClass]? = nil) {
        guard let base = URL(string: grant.relayURL), base.scheme == "https", base.host != nil,
              grant.grantID.count == 22, WatchToolSeal.data(base64URL: grant.grantID) != nil,
              !grant.watchKey.isEmpty, WatchToolSeal.data(base64URL: grant.watchKey) != nil,
              let root = WatchToolSeal.data(base64URL: grant.key),
              let keys = WatchToolSeal.Keys(root: root) else { return nil }
        grantID = grant.grantID
        memoryScope = grant.tools.contains(WatchMemoryRead.tool) ? grant.memoryScope : nil
        let jobs = Set(grant.tools).isSuperset(of: WatchJobAnswer.tools.union(WatchJobAnswer.calls))
        tools = Set(grant.tools).intersection(
            WatchToolAnswer.tools
                .union(jobs ? WatchJobAnswer.tools.union(WatchJobAnswer.calls).union([WatchJobAnswer.interruptJob]) : [])
                .union([WatchLiveToken.tool, WatchLiveToken.qwenTool])
                .union(grant.memoryScope != nil ? [WatchMemoryRead.tool] : [])
        )
        expiresAt = grant.expiresAt
        maxJobs = jobs ? max(0, grant.maxJobs ?? 0) : 0
        voiceApprovals = jobs && grant.voiceApprovals == true
        jobProfiles = jobs && grant.hostJobProfiles != nil ? grant.jobProfiles : nil
        hostJobProfiles = Set((grant.hostJobProfiles ?? []).map { $0.lowercased() })
        grantURL = base.appendingPathComponent("v1/watch-tools/grants/\(grant.grantID)")
        watchKey = grant.watchKey
        self.keys = keys
        maxCalls = grant.maxCalls
        if let protocolClasses {
            session = Self.makeSession(protocolClasses: protocolClasses)
            ownsSession = true
        } else {
            session = Self.session
            ownsSession = false
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    /// Where a start_job for `instructions` (and the model's `profile`)
    /// goes, when the host runs jobs on the user's other profiles.
    func jobRoute(instructions: String, spokenProfile: String?) -> VoiceJobProfiles.RelayRoute? {
        guard let names = jobProfiles else { return nil }
        return VoiceJobProfiles.relayRoute(instructions: instructions, spokenProfile: spokenProfile, names: names, hosted: hostJobProfiles)
    }

    /// Whether the grant carries Hermes jobs.
    var hasJobs: Bool { maxJobs > 0 }

    /// Calls the grant still allows; the Watch renews it before they run
    /// out.
    var callsLeft: Int { max(0, maxCalls - callsSent) }

    /// Whether `name` can go this way now.
    func canRun(_ name: String) -> Bool {
        !isGone && tools.contains(name) && callsSent < maxCalls && !expiresSoon
    }

    /// Less than `margin` left.
    func expires(within margin: TimeInterval) -> Bool {
        expiresAt.map { $0.timeIntervalSinceNow < margin } ?? false
    }

    private var expiresSoon: Bool { expires(within: Self.expiryMargin) }

    /// A lookup, asked as the iPhone's client would ask its route.
    func run(name: String, query: String) async -> Outcome {
        await run(WatchToolAnswer.request(name: name, query: query), name: name)
    }

    /// A job call: `arguments` as the host's job call takes them.
    func run(name: String, arguments: [String: Any]) async -> Outcome {
        await run(["tool": name, "args": arguments], name: name)
    }

    /// A spoken retry checks the original start, never a second start.
    /// An older host may return its ordinary list: that is not a receipt.
    func start(_ request: WatchJobStarts.Request) async -> Outcome {
        guard request.grant == grantID else { return .unavailable(reason: "grantChanged", grantGone: false, sent: true) }
        if request.retry {
            let check = await run(name: WatchJobAnswer.listJobs, arguments: ["start_rid": request.rid])
            guard case .answered(var body) = check, body["start_rid"] as? String == request.rid,
                  body["ok"] as? Bool == true, let id = body["job_id"] as? String, !id.isEmpty,
                  let status = body["status"] as? String, ["started", "accepted"].contains(status) else {
                // The original request may still be running, even if this
                // check was refused. Do not forward the ID to the model.
                return .unavailable(reason: "receiptUnconfirmed", grantGone: isGone, sent: true)
            }
            body.removeValue(forKey: "start_rid")
            return .answered(body)
        }
        return await run(["tool": WatchJobAnswer.startJob, "args": request.arguments], name: WatchJobAnswer.startJob, rid: request.rid)
    }

    private func run(_ call: [String: Any], name: String, rid: String = WatchToolSeal.newRequestID()) async -> Outcome {
        guard tools.contains(name) else { return .unavailable(reason: "notGranted", grantGone: false, sent: false) }
        // Closed or spent ends it; one that expires soon isn't gone, it's
        // skipped until the iPhone renews it.
        guard !isGone else { return .unavailable(reason: "grantEnded", grantGone: true, sent: false) }
        guard callsSent < maxCalls else {
            isGone = true
            return .unavailable(reason: "grantSpent", grantGone: true, sent: false)
        }
        guard !expiresSoon else { return .unavailable(reason: "grantExpiring", grantGone: false, sent: false) }
        let body: Data
        do {
            let plaintext = try WatchToolSeal.json(call)
            guard plaintext.count <= WatchToolSeal.maxCallBytes else { return .unavailable(reason: "tooLarge", grantGone: false, sent: false) }
            let sealed = try WatchToolSeal.seal(plaintext, keys: keys, direction: .call, grantID: grantID, rid: rid)
            body = try WatchToolSeal.json(["rid": rid, "n": sealed.n, "ct": sealed.ct])
        } catch {
            return .unavailable(reason: "sealFailed", grantGone: false, sent: false)
        }
        var request = URLRequest(url: grantURL.appendingPathComponent("calls"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(watchKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        callsSent += 1
        inFlight += 1
        defer {
            inFlight -= 1
            if closing, inFlight == 0 { sendClose() }
        }
        let data: Data
        let status: Int
        do {
            let (received, response) = try await session.data(for: request)
            data = received
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            let code = (error as? URLError)?.code
            return .unavailable(reason: code == .timedOut ? "requestTimedOut" : "network \(code?.rawValue ?? 0)", grantGone: false, sent: true)
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch status {
        case 200:
            guard let n = object?["n"] as? String, let ct = object?["ct"] as? String,
                  let plain = try? WatchToolSeal.open(.init(n: n, ct: ct), keys: keys, direction: .result, grantID: grantID, rid: rid),
                  let answer = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else {
                return .unavailable(reason: "unreadableAnswer", grantGone: false, sent: true)
            }
            // Hermes' own word that this grant is over: not for the model. A
            // 429 isn't: it's the host's search limit, which the model hears
            // as the iPhone's path would pass it on. (The host's call budget
            // also answers 429, but the Watch stops at the same count first.)
            // A sealed denial of memory is NOT closure of the shared
            // audio/jobs grant. Relay-level errors still retire it below.
            if name != WatchMemoryRead.tool, answer["ok"] as? Bool == false, let code = answer["status"] as? Int, [403, 410].contains(code) {
                isGone = true
                return .unavailable(reason: "host \(code)", grantGone: true, sent: true)
            }
            return .answered(answer)
        case 504:
            return .timedOut
        case 401, 404, 410:
            isGone = true
            return .unavailable(reason: "relay \(status)", grantGone: true, sent: true)
        default:
            let error = object?["error"] as? String
            if error == "grant_exhausted" { isGone = true }
            return .unavailable(reason: "relay \(status)\(error.map { " \($0)" } ?? "")", grantGone: isGone, sent: true)
        }
    }

    /// Ends the grant on the relay, which tells Hermes, once no lookup
    /// waits on it. Best effort: it expires there anyway.
    func close() {
        isGone = true
        closing = true
        if inFlight == 0 { sendClose() }
    }

    private func sendClose() {
        guard !closeSent else { return }
        closeSent = true
        var request = URLRequest(url: grantURL)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        request.setValue("Bearer \(watchKey)", forHTTPHeaderField: "Authorization")
        let session = self.session
        let ownsSession = self.ownsSession
        Task {
            _ = try? await session.data(for: request)
            if ownsSession {
                session.finishTasksAndInvalidate()
            }
        }
    }
}

private final class WatchToolRelayNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
