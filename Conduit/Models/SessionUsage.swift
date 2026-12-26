//
//  SessionUsage.swift
//  Conduit
//
//  One chat's tokens and cost (issue 2699), for the Context sheet and the
//  chat list's Usage Details. The notifier plugin reads them from Hermes'
//  sessions table (`GET /sessions/usage`, plugin 0.177.34+): the chat's row,
//  the rows its compressions continued it into, and the subagent runs it
//  started. Hermes keeps the numbers; Conduit only reads them.
//

import Foundation

struct SessionUsage: Equatable {
    /// How Hermes priced the chat, from each row's `cost_status`.
    enum CostStatus: String, Equatable {
        /// What the provider billed.
        case actual
        /// Hermes' estimate from its pricing table.
        case estimated
        /// A plan that doesn't bill per token.
        case included
        /// Some calls were priced and some weren't: the cost is a floor.
        case partial
        /// No call was priced. Never shown as $0.
        case unknown
    }

    static let capability = "session-usage"
    static let path = "/api/plugins/conduit_push/sessions/usage"

    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    var reasoning = 0
    var apiCalls = 0
    var toolCalls = 0
    var compressions = 0
    var subagentRuns = 0
    var model = ""
    var startedAt: Date?
    /// Nil when no call was priced (`unknown`).
    var costUSD: Double?
    var costStatus: CostStatus = .unknown
    /// The newest turn the plugin kept (its `/sessions/usage` `last_turn`):
    /// its speed, first-token wait and prompt/cache split. Nil before the
    /// plugin kept a turn here, so an older plugin shows none of it.
    var lastTurn: LastTurn?

    /// The route for one chat, without its profile, which the request adds
    /// (`DashboardPath.withProfile`).
    static func route(sessionID: String) -> String? {
        guard let id = DashboardPath.encodedQueryComponent(sessionID) else { return nil }
        return "\(path)?session_id=\(id)"
    }

    init(response: [String: Any]) {
        input = UsageReport.int(response["input_tokens"])
        output = UsageReport.int(response["output_tokens"])
        cacheRead = UsageReport.int(response["cache_read_tokens"])
        cacheWrite = UsageReport.int(response["cache_write_tokens"])
        reasoning = UsageReport.int(response["reasoning_tokens"])
        apiCalls = UsageReport.int(response["api_call_count"])
        toolCalls = UsageReport.int(response["tool_call_count"])
        compressions = UsageReport.int(response["compressions"])
        subagentRuns = UsageReport.int(response["subagent_runs"])
        model = (response["model"] as? String) ?? ""
        if let started = (response["started_at"] as? NSNumber)?.doubleValue, started.isFinite, started > 0 {
            startedAt = Date(timeIntervalSince1970: started)
        }
        costStatus = (response["cost_status"] as? String).flatMap(CostStatus.init(rawValue:)) ?? .unknown
        lastTurn = (response["last_turn"] as? [String: Any]).flatMap(LastTurn.init(response:))
        // A number only where Hermes priced something: an unknown cost stays
        // nil even if a host ever sends 0 with it.
        if costStatus != .unknown, let cost = response["cost_usd"] as? NSNumber, cost.doubleValue.isFinite {
            costUSD = cost.doubleValue
        }
    }

    init() {}
}

/// One turn's measured figures, as the plugin keeps them: the provider's own
/// counts, never an estimate. A count the provider didn't report is 0, a
/// wait it didn't time is nil, so each figure shows only when it was measured.
struct LastTurn: Equatable {
    var tokensPerSecond: Double?
    var ttftSeconds: Double?
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0

    var reasoning = 0

    /// The prompt the turn was sent: billed uncached, served from cache and
    /// written to it.
    var prompt: Int { input + cacheRead + cacheWrite }

    /// The plugin sends 0 both for a reported zero and for a count it never
    /// kept, so only cache activity proves a 0 was measured: a reply whose
    /// whole prompt came from cache.
    var inputReported: Bool { prompt > 0 }

    /// Share of the prompt served from cache, as a whole percent; nil while
    /// nothing was cached or reported.
    var cacheHitPercent: Int? {
        guard cacheRead > 0 else { return nil }
        return Self.percent(cacheRead, of: prompt)
    }

    /// A whole percent, half a percent and up rounding up. Multiplied before
    /// it's divided, so 23 of 40 is 57.5 and not a hair under it, and in
    /// Double, so no count overflows. Nil of nothing.
    static func percent(_ part: Int, of whole: Int) -> Int? {
        guard whole > 0 else { return nil }
        return min(100, Int((Double(part) * 100 / Double(whole)).rounded()))
    }

    init?(response: [String: Any]) {
        func rate(_ key: String) -> Double? {
            guard let number = response[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue > 0 else { return nil }
            return number.doubleValue
        }
        tokensPerSecond = rate("tokens_per_s")
        ttftSeconds = rate("ttft_s")
        func count(_ key: String) -> Int {
            guard let number = response[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
            return UsageReport.int(number)
        }
        input = count("input_tokens")
        output = count("output_tokens")
        cacheRead = count("cache_read_tokens")
        cacheWrite = count("cache_write_tokens")
        reasoning = count("reasoning_tokens")
        // Nothing measured at all: no turn to show.
        guard tokensPerSecond != nil || ttftSeconds != nil || prompt > 0 || output > 0 || reasoning > 0 else { return nil }
    }

    init() {}
}

/// What a read of one chat's usage came to.
enum SessionUsageReadout: Equatable {
    case loaded(SessionUsage)
    /// Hermes has no row for the chat yet: nothing has run in it.
    case nothingYet
    /// The host's plugin predates the route.
    case needsPluginUpdate
    /// Why it can't be read, in words the user can act on (the plugin
    /// turned off for the chat's profile).
    case unavailable(String)
    case failed
}

extension SessionUsageReadout {
    /// The notifier's answer for a chat with no row (session_usage.py).
    static let missingSessionDetail = "Session not found"

    /// What a 404 from the usage route means, by its detail.
    static func notFound(detail: String, path: String) -> SessionUsageReadout {
        // Hermes has no row for the chat yet: nothing has run in it.
        if detail.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(missingSessionDetail) == .orderedSame {
            return .nothingYet
        }
        // The plugin turned off for the profile the read named: its remedy.
        if let remedy = DashboardTicketBridgeError.pluginOffDetail(
            of: DashboardTicketBridgeError.http(status: 404, detail: detail), path: path
        ) {
            return .unavailable(remedy)
        }
        // No such route on the host that answered (another profile's plugin
        // host can be older than the dashboard's report).
        return .needsPluginUpdate
    }
}
