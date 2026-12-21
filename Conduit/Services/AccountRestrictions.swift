//
//  AccountRestrictions.swift
//  Conduit
//
//  Surfaces a Hermes server refuses to the account Conduit signed in with
//  (issue 5183). A self-hosted Hermes can give some people a restricted
//  account, a time-limited guest for one, that may chat and nothing else:
//  Bot Mode, Kanban, scheduled jobs, the profile's settings and Studio are
//  turned away. Conduit learns that from the refusals themselves, keeps it
//  per dashboard, and shows those surfaces greyed out with one explanation
//  instead of an "Update Hermes" or a Try Again that can never succeed.
//

import Foundation

/// A part of Conduit that a restricted account may be refused as a whole.
enum RestrictedSurface: String, CaseIterable, Codable, Sendable {
    /// Bot Mode: `profiles.list`, the Bots tab's read.
    case bots
    /// Tasks › Board: the Kanban plugin's boards.
    case kanban
    /// Tasks › Scheduled: the scheduled jobs list.
    case scheduledJobs
    /// Studio's films.
    case studio
    /// The profile's settings (`/api/config`): Models & providers, Edit
    /// profile, Memory & delegation, Approvals & safety, Advanced.
    case profileSettings
    /// Settings › Skills & tools.
    case skillsAndTools
    /// Settings › Passwords & logins (the vault's calls).
    case passwords
    /// Places › Pulse (its feed).
    case pulse
}

/// Whether a failed read is the server refusing this account, as opposed to
/// a server that predates the call, a dropped connection or an expired
/// sign-in. Only a read that loads a whole surface asks this: a refused save
/// on a surface that opened keeps its own message.
enum AccountRefusal {
    /// The reason a server gives in a JSON-RPC error's `data.reason`, or as a
    /// 403's code, when it turns a call away for this account.
    static let reason = "account_restricted"

    static func matches(_ error: Error) -> Bool {
        if let rpc = error as? RpcError { return matches(rpc) }
        if case DashboardTicketBridgeError.http(let status, let detail) = error {
            return refusesRoute(status: status, detail: detail)
        }
        return false
    }

    /// The server's own refusal. `data.reason` says so; or the -32601 isn't
    /// about a missing method. A Hermes that predates a call says so in its
    /// own words, naming that call ("unknown method: profiles.list"), as
    /// JSON-RPC's "Method not found" does. A -32601 that explains itself
    /// otherwise ("This feature is not available in a guest trial."), or
    /// names a method other than the one asked for (a gateway in front that
    /// passes a call this account may not make on as one nobody has), is
    /// the call turned away, not missing.
    static func matches(_ rpc: RpcError) -> Bool {
        if rpc.reason == reason { return true }
        guard rpc.code == HermesClient.methodNotFoundCode else { return false }
        if !HermesClient.matchesMissingMethodPattern(rpc.message) {
            return !rpc.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let asked = rpc.method, let named = namedMethod(rpc.message) else { return false }
        return named != asked
    }

    /// A 403 that reached Conduit as `.http` already isn't a sign-in to
    /// renew (`DashboardTicketBridgeError.meansSignIn`): it is Hermes, or
    /// what fronts it, saying no to this signed-in account. On the read
    /// that loads a whole surface that means the surface, except for the
    /// refusals that are about one chat or one profile.
    static func refusesRoute(status: Int, detail: String) -> Bool {
        guard status == 403 else { return false }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == DashboardTicketBridgeError.signInRefreshedDetail { return false }
        if trimmed.range(of: "profile_mismatch", options: .caseInsensitive) != nil { return false }
        if SessionMutationIdentity.isRefusalDetail(trimmed) { return false }
        return true
    }

    /// The method an "unknown method: <name>" message names, or nil.
    static func namedMethod(_ message: String) -> String? {
        let prefix = "unknown method:"
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(prefix) else { return nil }
        let name = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(" ") else { return nil }
        return name
    }
}

/// The surfaces each saved dashboard refused, kept across launches so the
/// next launch neither opens on one nor shows its error first. A surface
/// that loads again leaves the list: an account that is given more (a guest
/// made an owner, a gateway that stops filtering) gets it back on its next
/// read.
struct AccountRestrictions: Equatable {
    static let key = "conduit.accountRestrictions"

    private(set) var byDashboard: [String: Set<RestrictedSurface>]

    init(byDashboard: [String: Set<RestrictedSurface>] = [:]) {
        self.byDashboard = byDashboard.filter { !$0.value.isEmpty }
    }

    init(defaults: UserDefaults) {
        let stored = defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
        self.init(byDashboard: stored.mapValues { Set($0.compactMap(RestrictedSurface.init(rawValue:))) })
    }

    var stored: [String: [String]] {
        byDashboard.mapValues { $0.map(\.rawValue).sorted() }
    }

    func surfaces(for dashboardID: UUID?) -> Set<RestrictedSurface> {
        guard let dashboardID else { return [] }
        return byDashboard[dashboardID.uuidString] ?? []
    }

    /// Records whether `surface` is refused on `dashboardID`; true when that
    /// changed anything.
    @discardableResult
    mutating func set(_ surface: RestrictedSurface, restricted: Bool, for dashboardID: UUID?) -> Bool {
        guard let dashboardID else { return false }
        let key = dashboardID.uuidString
        var surfaces = byDashboard[key] ?? []
        guard surfaces.contains(surface) != restricted else { return false }
        if restricted { surfaces.insert(surface) } else { surfaces.remove(surface) }
        byDashboard[key] = surfaces.isEmpty ? nil : surfaces
        return true
    }

    /// A dashboard removed from Saved Dashboards leaves nothing behind.
    mutating func forget(_ dashboardID: UUID) {
        byDashboard[dashboardID.uuidString] = nil
    }
}
