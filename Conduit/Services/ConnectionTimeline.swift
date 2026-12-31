//
//  ConnectionTimeline.swift
//  Conduit
//
//  Where the last cold launch, return to the app, or reconnect spent its
//  time (#417). Gateway Diagnostics shows it with a Copy button, so a slow
//  start on someone else's network arrives as numbers instead of a feeling.
//
//  The lines are a diagnostic log, English only like the gateway log lines
//  next to them, and they never carry hosts, session ids, titles or server
//  error text: people paste them into public issues.
//

import Foundation

/// When this process started, from the kernel, so a cold launch's
/// timeline also counts what ran before its sign-in began: loading the
/// app, the app delegate's set-up and AppState's start.
enum ProcessLaunch {
    static let startedAt: Date? = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()

    /// Whether this process's start can time a launch: not under tests,
    /// and not when iOS prewarmed it ("ActivePrewarm"), since a prewarmed
    /// process sits idle before anyone opens it.
    static func countsForTimeline(_ environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] == nil && environment["ActivePrewarm"] != "1"
    }

    /// A first screen that comes up later than this after the process (a
    /// launch in the background opened later, a prewarmed process) leaves
    /// the timeline timed from its sign-in: the wait wasn't the launch's.
    static let longestCounted: TimeInterval = 20

    /// The start a cold launch's timeline counts from, or nil when the
    /// process start is unknown, in the future or too long ago.
    static func timelineStart(processStartedAt: Date?, now: Date = Date()) -> Date? {
        guard let processStartedAt else { return nil }
        let since = now.timeIntervalSince(processStartedAt)
        guard since >= 0, since <= longestCounted else { return nil }
        return processStartedAt
    }
}

struct ConnectionTimeline: Equatable, Codable {
    struct Event: Equatable, Codable {
        /// Seconds since the timeline began.
        let offset: TimeInterval
        let label: String
    }

    /// Steps after this window belong to ordinary use, not to getting ready.
    static let recordingWindow: TimeInterval = 120
    static let maximumEvents = 60

    private(set) var trigger: String
    private(set) var startedAt: Date
    private(set) var events: [Event] = []
    /// Steps that arrived inside the window after the event cap was hit.
    private(set) var droppedEvents = 0
    /// Whether anything arrived after the window closed. Those steps are
    /// ordinary use, so they are not counted: a count would keep growing for
    /// the rest of the session.
    private(set) var stepsAfterWindow = false

    init(trigger: String, startedAt: Date = Date()) {
        self.trigger = trigger
        self.startedAt = startedAt
    }

    /// A cold launch's timeline, counted from the process start instead of
    /// its sign-in: every step moves later by the time before the sign-in
    /// began, which "Sign-in starts" marks.
    mutating func countFromLaunch(_ processStartedAt: Date) {
        let before = startedAt.timeIntervalSince(processStartedAt)
        guard before >= 0 else { return }
        events = [Event(offset: before, label: Self.signInStartsLabel)]
            + events.map { Event(offset: $0.offset + before, label: $0.label) }
        startedAt = processStartedAt
        trigger += ", timed from the app's start"
    }

    static let signInStartsLabel = "Sign-in starts"

    func isRecording(at date: Date = Date()) -> Bool {
        date.timeIntervalSince(startedAt) <= Self.recordingWindow
    }

    /// A request has a step of its own only when it was slow or failed:
    /// each return sends dozens, and the timeline holds 60 steps. The
    /// resume has its step already ("Chat resume"), the keepalive's ping
    /// its own report, and a request cancelled here never ran to an answer.
    /// Any other step keeps its line beside its requests': a step may be
    /// several requests (the bot roster) or carry no time of its own
    /// (running chats, whose request other reads send too), and the
    /// request's line says which was slow.
    static let slowRequest: TimeInterval = 0.3
    static let requestsWithTheirOwnStep: Set<String> = ["session.resume", HermesClient.pingMethod]

    static func listsRequest(_ method: String, took: TimeInterval, error: Error?) -> Bool {
        if requestsWithTheirOwnStep.contains(method) { return false }
        if error is CancellationError { return false }
        return error != nil || took >= slowRequest
    }

    /// Records a step. With `since`, the label gains the step's own duration;
    /// with `error`, it reads as a failure after that long.
    mutating func record(
        _ label: String,
        since stepStartedAt: Date? = nil,
        error: Error? = nil,
        at date: Date = Date()
    ) {
        guard isRecording(at: date) else {
            stepsAfterWindow = true
            return
        }
        guard events.count < Self.maximumEvents else {
            droppedEvents += 1
            return
        }
        var text = label
        if let error {
            let duration = stepStartedAt.map { " after \(Self.seconds(date.timeIntervalSince($0)))" } ?? ""
            text += " failed\(duration): \(Self.summary(of: error))"
        } else if let stepStartedAt {
            text += " (\(Self.seconds(date.timeIntervalSince(stepStartedAt))))"
        }
        events.append(Event(offset: max(0, date.timeIntervalSince(startedAt)), label: text))
    }

    /// The copyable report: one header line, then one line per step with its
    /// offset from the start.
    var report: String {
        var lines = ["Conduit connection timeline: \(trigger)"]
        lines += events.map { event -> String in
            let offset = Self.seconds(event.offset)
            let padding = String(repeating: " ", count: max(0, 9 - offset.count))
            return "+\(offset)\(padding)\(event.label)"
        }
        if droppedEvents > 0 {
            lines.append(droppedEvents == 1 ? "(1 more step not recorded)" : "(\(droppedEvents) more steps not recorded)")
        }
        if stepsAfterWindow {
            lines.append("(recording stopped \(Int(Self.recordingWindow)) s after the start)")
        }
        return lines.joined(separator: "\n")
    }

    /// When the chat was usable again: the first step that says so, or nil
    /// when the timeline never got there (it failed, or Conduit left first).
    var chatReadyOffset: TimeInterval? {
        events.first { event in Self.chatReadyLabels.contains { event.label.hasPrefix($0) } }?.offset
    }

    /// The steps that failed, as recorded.
    var failedSteps: [String] {
        events.map(\.label).filter { $0.contains(" failed") || $0.hasPrefix("Socket refused") }
    }

    /// How many errors the app put on screen while this was recording. A
    /// chat that failed to open is one of them, with its own step before.
    var errorsShown: Int {
        events.filter { $0.label.hasPrefix(Self.errorShownLabel) }.count
    }

    /// Whether a socket was opened: a return over the socket that held
    /// opens none, and one that failed to open is a failed step.
    var openedSocket: Bool {
        events.contains { $0.label.hasPrefix("Socket open (") }
    }

    /// Whether the socket that was open answered the return's check.
    var keptSocket: Bool {
        events.contains { $0.label.hasPrefix("Connection check (") }
    }

    static let chatReadyLabels = ["Chat ready", "New chat ready", chatCurrentLabel]
    /// A return over the socket that held found the chat as it was left,
    /// or brought it up to date without opening it again.
    static let chatCurrentLabel = "Chat current"
    static let errorShownLabel = "Error shown"
    static let chatOpenFailedLabel = "Chat open failed"

    /// One formatter for every line: the sheet reads the list each second.
    /// Only the main thread writes a summary.
    static let summaryClock: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "MM-dd HH:mm:ss"
        return clock
    }()

    /// One line for the list of recent connections: when, what started it,
    /// how long until the chat was usable, and what went wrong on the way.
    func summaryLine(timeZone: TimeZone = .current) -> String {
        let clock = Self.summaryClock
        clock.timeZone = timeZone
        var parts = [chatReadyOffset.map { "chat ready +\(Self.seconds($0))" } ?? "chat not ready"]
        if openedSocket {
            parts.append("new socket")
        } else if keptSocket {
            parts.append("socket kept")
        }
        let failed = failedSteps.count
        if failed > 0 { parts.append(failed == 1 ? "1 step failed" : "\(failed) steps failed") }
        let errors = errorsShown
        if errors > 0 { parts.append(errors == 1 ? "1 error shown" : "\(errors) errors shown") }
        return "\(clock.string(from: startedAt))  \(trigger): " + parts.joined(separator: ", ")
    }

    static func seconds(_ interval: TimeInterval) -> String {
        String(format: "%.2f s", locale: Locale(identifier: "en_US_POSIX"), max(0, interval))
    }

    /// A short, host-free description of a failure for the report.
    static func summary(of error: Error) -> String {
        switch error {
        case let error as HermesError:
            switch error {
            case .invalidUrl: return "invalid address"
            case .invalidResponse: return "unreadable reply"
            case .notConnected: return "not connected"
            case .connectionClosed: return "connection closed"
            case .timeout: return "timed out"
            case .steerRejected: return "steer rejected"
            }
        case let error as DashboardTicketBridgeError:
            switch error {
            case .notReady: return "dashboard page not ready"
            case .answeredAfterSwitch: return "answered after a dashboard switch"
            case .signInRequired: return "sign-in required"
            case .requestFailed: return "request failed"
            case .http(let status, _): return "HTTP \(status)"
            case .oversizedResponse: return "response too large"
            }
        case let error as RpcError:
            return error.code.map { "gateway error \($0)" } ?? "gateway error"
        case is CancellationError:
            return "cancelled"
        case let error as URLError:
            return "network error \(error.code.rawValue)" + named(urlErrorNames[error.code.rawValue])
        default:
            let nsError = error as NSError
            let name = nsError.domain == NSPOSIXErrorDomain ? posixErrorNames[Int32(nsError.code)] : nil
            return "\(nsError.domain) \(nsError.code)" + named(name)
        }
    }

    private static func named(_ name: String?) -> String {
        name.map { " (\($0))" } ?? ""
    }

    /// The network errors a dropped socket reports, named so a pasted
    /// report reads without a lookup table.
    private static let urlErrorNames: [Int: String] = [
        URLError.Code.timedOut.rawValue: "timed out",
        URLError.Code.networkConnectionLost.rawValue: "connection lost",
        URLError.Code.notConnectedToInternet.rawValue: "offline",
        URLError.Code.cannotConnectToHost.rawValue: "can't connect",
        URLError.Code.dnsLookupFailed.rawValue: "name lookup failed",
        URLError.Code.secureConnectionFailed.rawValue: "TLS failed",
        URLError.Code.cannotFindHost.rawValue: "host not found",
        URLError.Code.cannotParseResponse.rawValue: "unreadable answer",
        URLError.Code.badServerResponse.rawValue: "bad answer",
        URLError.Code.dataNotAllowed.rawValue: "data not allowed",
        URLError.Code.unknown.rawValue: "unknown"
    ]

    private static let posixErrorNames: [Int32: String] = [
        ENETDOWN: "network down",
        ENETUNREACH: "network unreachable",
        ECONNABORTED: "connection aborted",
        ECONNRESET: "connection reset",
        ENOTCONN: "socket not connected",
        ETIMEDOUT: "timed out",
        EHOSTUNREACH: "host unreachable"
    ]
}

/// The chat socket's drops since launch, newest last, shown under the
/// connection timeline in Diagnostics & logs. A drop every few minutes on
/// a path that looks fine is a pattern one timeline can't show: each
/// reconnect starts its own.
struct ConnectionDropHistory: Equatable {
    struct Drop: Equatable {
        let at: Date
        /// How long the socket had been open, when known.
        let connectedFor: TimeInterval?
        /// `HermesClient.dropDescription`, or nil when the drop was found
        /// before its socket said why (a send meeting it closed).
        let cause: String?
    }

    static let maximumDrops = 10

    private(set) var drops: [Drop] = []
    /// Every drop since launch, the ones no longer listed included.
    private(set) var total = 0

    mutating func record(connectedFor: TimeInterval?, cause: String?, at date: Date = Date()) {
        total += 1
        drops.append(Drop(at: date, connectedFor: connectedFor, cause: cause))
        if drops.count > Self.maximumDrops { drops.removeFirst(drops.count - Self.maximumDrops) }
    }

    /// The socket said why after the drop was recorded without a reason.
    /// False when the last drop already has one (or there is none).
    @discardableResult
    mutating func addCauseToLastDrop(_ cause: String) -> Bool {
        guard let last = drops.last, last.cause == nil else { return false }
        drops[drops.count - 1] = Drop(at: last.at, connectedFor: last.connectedFor, cause: cause)
        return true
    }

    /// Nil before the first drop. Times are the phone's clock, so the
    /// lines can be matched against the host's logs.
    func report(timeZone: TimeZone = .current) -> String? {
        guard !drops.isEmpty else { return nil }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = timeZone
        clock.dateFormat = "HH:mm:ss"
        var lines = ["Conduit connection drops since launch: \(total)"]
        lines += drops.map { drop -> String in
            let open = drop.connectedFor.map { ", open \(Self.duration($0))" } ?? ""
            return "\(clock.string(from: drop.at))\(open): \(drop.cause ?? "cause not reported")"
        }
        if total > drops.count {
            lines.append("(only the last \(Self.maximumDrops) listed)")
        }
        return lines.joined(separator: "\n")
    }

    /// Minutes and seconds, the scale drops come at.
    static func duration(_ interval: TimeInterval) -> String {
        let whole = Int(max(0, interval).rounded())
        return whole < 60 ? "\(whole)s" : "\(whole / 60)m \(whole % 60)s"
    }
}

/// The last launches, returns and reconnects, kept on the phone across
/// launches and shown under the timeline in Diagnostics & logs. One
/// timeline shows one return; whether returns are slow or fail as a rule
/// takes the ones before it. Like the timeline, it holds no hosts, ids,
/// titles or server text.
struct ConnectionTimelineHistory: Equatable, Codable {
    static let maximumTimelines = 20

    /// Oldest first.
    private(set) var timelines: [ConnectionTimeline] = []

    /// Keeps a timeline, in place of the copy kept earlier of the same one
    /// (it is kept when Conduit leaves the screen and again when the next
    /// one starts, with whatever steps landed between). False when nothing
    /// changed. A timeline with no steps says nothing and isn't kept.
    @discardableResult
    mutating func keep(_ timeline: ConnectionTimeline) -> Bool {
        guard !timeline.events.isEmpty else { return false }
        if let index = timelines.lastIndex(where: { $0.startedAt == timeline.startedAt && $0.trigger == timeline.trigger }) {
            guard timelines[index] != timeline else { return false }
            timelines[index] = timeline
            return true
        }
        timelines.append(timeline)
        if timelines.count > Self.maximumTimelines {
            timelines.removeFirst(timelines.count - Self.maximumTimelines)
        }
        return true
    }

    /// The timelines before `current`, newest first: one line each.
    func earlier(than current: ConnectionTimeline?) -> [ConnectionTimeline] {
        timelines.reversed().filter { $0.startedAt != current?.startedAt || $0.trigger != current?.trigger }
    }

    /// Nil when there is nothing before `current`.
    func report(excluding current: ConnectionTimeline?, timeZone: TimeZone = .current) -> String? {
        let earlier = earlier(than: current)
        guard !earlier.isEmpty else { return nil }
        return (["Conduit earlier connections, newest first:"] + earlier.map { $0.summaryLine(timeZone: timeZone) })
            .joined(separator: "\n")
    }

    /// Every earlier timeline's steps, newest first, for Copy.
    func steps(excluding current: ConnectionTimeline?) -> String? {
        let earlier = earlier(than: current)
        guard !earlier.isEmpty else { return nil }
        return earlier.map(\.report).joined(separator: "\n\n")
    }
}

/// Reads and writes the history's file. Writes go through one serial queue,
/// off the main thread: a return to the app is what it measures.
final class ConnectionTimelineHistoryStore: @unchecked Sendable {
    static let shared = ConnectionTimelineHistoryStore(url: defaultURL)

    private let url: URL?
    private let queue = DispatchQueue(label: "com.milim.relay.connection-history", qos: .utility)

    init(url: URL?) {
        self.url = url
    }

    static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("connection-history.json")
    }

    func load() -> ConnectionTimelineHistory {
        guard let url, let data = try? Data(contentsOf: url),
              let history = try? JSONDecoder().decode(ConnectionTimelineHistory.self, from: data) else {
            return ConnectionTimelineHistory()
        }
        return history
    }

    func save(_ history: ConnectionTimelineHistory) {
        guard let url else { return }
        queue.async {
            guard let data = try? JSONEncoder().encode(history) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var fileURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? fileURL.setResourceValues(values)
        }
    }

    /// Calls back once the writes asked for so far have landed: the hold
    /// taken as Conduit leaves the screen ends on it.
    func notifyWhenPendingWritesLand(_ completion: @escaping @MainActor () -> Void) {
        queue.async {
            DispatchQueue.main.async { completion() }
        }
    }

    /// For tests: returns once the writes asked for so far have landed.
    func waitForWrites() {
        queue.sync {}
    }
}

/// The last Send tap, step by step (issue 4716): a send that went nowhere
/// leaves no request in the connection timeline (fast requests aren't
/// listed, and one refused before it went has none), so Gateway Diagnostics
/// shows where it stopped, under the connection timeline and copied with
/// it. The same rules: English only, and never hosts, session ids, titles,
/// the message's words or server error text.
@MainActor
final class SendTrace {
    static let shared = SendTrace()

    private(set) var timeline: ConnectionTimeline?
    private var tap = 0
    /// The tap a message waiting for its chat came from, by its id, so its
    /// delivery later writes into that tap's trace and no other.
    private var waiting: [UUID: Int] = [:]

    /// The tap a send's steps belong to, for the work it starts
    /// (`$sending.withValue`): an earlier tap's send still on its way, its
    /// chat left meanwhile, doesn't write into a later tap's trace.
    @TaskLocal static var sending: Int?

    /// A Send tap (or Return): a new trace. Returns the tap, for `sending`.
    @discardableResult
    func begin(_ label: String) -> Int {
        tap += 1
        // Its clock time, as the earlier connections' lines have theirs: the
        // trace stays until the next tap, under later connections too.
        let clock = ConnectionTimeline.summaryClock
        clock.timeZone = .current
        timeline = ConnectionTimeline(trigger: "last Send tap, \(clock.string(from: Date()))")
        note(label)
        return tap
    }

    /// The message `id` waits for its chat: from the send it came from
    /// (one kept again for a reconnect keeps its tap), else the latest tap
    /// (a later tap's words join it).
    func noteWaiting(_ id: UUID) {
        // A requeue that joins a message already waiting keeps that
        // message's owner.
        if Self.sending != nil, waiting[id] != nil { return }
        waiting = [id: Self.sending ?? tap]
    }

    /// A waiting message went back to the draft instead of going.
    func forgetWaiting(_ id: UUID) {
        waiting[id] = nil
    }

    /// The tap a waiting message came from, for its delivery's `sending`;
    /// one saved before a relaunch belongs to no tap.
    func tap(waiting id: UUID) -> Int {
        waiting.removeValue(forKey: id) ?? -1
    }

    /// A step of a send the composer made (a tap's, or its waiting
    /// message's): a voice turn, a call or a link's send writes nothing
    /// into the tap's trace.
    func noteSend(_ label: String, since startedAt: Date? = nil, error: Error? = nil) {
        guard Self.sending != nil else { return }
        note(label, since: startedAt, error: error)
    }

    /// A step of the send on its way. Nothing before the first tap, nor
    /// from an earlier tap's send.
    func note(_ label: String, since startedAt: Date? = nil, error: Error? = nil) {
        if let sending = Self.sending, sending != tap { return }
        timeline?.record(label, since: startedAt, error: error)
    }

    /// The tap's first line: what it sent and the composer's state then.
    static func tapLabel(hasText: Bool, attachments: Int, screenshot: Bool, waitsForChat: Bool, stagingDrop: Bool) -> String {
        var parts: [String] = [hasText ? "text" : "no text"]
        if attachments > 0 { parts.append(attachments == 1 ? "1 file" : "\(attachments) files") }
        if screenshot { parts.append("a screenshot") }
        if waitsForChat { parts.append("chat not ready") }
        if stagingDrop { parts.append("a drop still staging") }
        return "Send tapped: " + parts.joined(separator: ", ")
    }
}
