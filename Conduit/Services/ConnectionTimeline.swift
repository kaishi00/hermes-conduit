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

struct ConnectionTimeline: Equatable {
    struct Event: Equatable {
        /// Seconds since the timeline began.
        let offset: TimeInterval
        let label: String
    }

    /// Steps after this window belong to ordinary use, not to getting ready.
    static let recordingWindow: TimeInterval = 120
    static let maximumEvents = 60

    let trigger: String
    let startedAt: Date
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

    func isRecording(at date: Date = Date()) -> Bool {
        date.timeIntervalSince(startedAt) <= Self.recordingWindow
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
        URLError.Code.secureConnectionFailed.rawValue: "TLS failed"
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
        var lines = [total == 1 ? "Conduit connection drops since launch: 1" : "Conduit connection drops since launch: \(total)"]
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
