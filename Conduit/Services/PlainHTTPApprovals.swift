import Foundation

/// Addresses the user chose to reach over plain HTTP after Conduit's warning,
/// beyond the local ones `ConnectionURLPolicy` always takes (issue 4269: an
/// IPv6-only network whose Hermes has the ISP's global address, which no rule
/// can tell from a public one). Kept per origin (host and port), so the
/// warning is answered once for a dashboard; once no saved dashboard is at
/// that origin (the last one removed or moved away), it is forgotten.
///
/// Only hosts App Transport Security lets through with
/// `NSAllowsLocalNetworking` can be approved: IP addresses, `.local` names
/// and one-label names. A DNS name like hermes.example.com would still be
/// refused by ATS, and the app doesn't allow arbitrary loads, so it keeps
/// needing HTTPS.
///
/// The policy runs on and off the main actor, so reads are lock-protected
/// and synchronous; the defaults are read once, lazily.
final class PlainHTTPApprovals: @unchecked Sendable {
    static let shared = PlainHTTPApprovals(defaults: .standard)
    static let defaultsKey = "plainHTTPApprovedOrigins"

    private let lock = NSLock()
    /// Serializes `UserDefaults.set` persistence strictly outside `lock`
    /// (lock order: `persistLock` -> `lock`, never the reverse) so concurrent
    /// approve/revoke calls cannot persist stale snapshots out of order while
    /// `didChangeNotification` observers reading `isApproved` never deadlock.
    private let persistLock = NSLock()
    private let defaults: UserDefaults
    private var cache: Set<String>?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Whether plain HTTP to this host and port was approved.
    func isApproved(host: String, port: Int?) -> Bool {
        guard let key = Self.originKey(host: host, port: port) else { return false }
        return withOrigins { $0.contains(key) }
    }

    /// Approves plain HTTP to an `http://` address's origin. Returns false,
    /// approving nothing, for an address that isn't plain HTTP or whose host
    /// can't be approved.
    @discardableResult
    func approve(_ address: String) -> Bool {
        guard let key = Self.originKey(httpAddress: address) else { return false }
        withOrigins { $0.insert(key) }
        return true
    }

    /// Forgets the approval for an address's origin, if it had one.
    func revoke(_ address: String) {
        guard let key = Self.originKey(httpAddress: address) else { return }
        withOrigins { $0.remove(key) }
    }

    /// Forgets the approvals of origins the `before` dashboards were saved
    /// at and none of the `after` ones is (a dashboard removed, or moved to
    /// https or another address), its pending address counting as saved.
    func revokeOrigins(leftBy before: [SavedDashboard], keeping after: [SavedDashboard]) {
        let kept = Set(after.flatMap { [$0.normalizedURL, $0.pendingURL].compactMap { $0 } }
            .compactMap { Self.originKey(httpAddress: $0) })
        let left = Set(before.flatMap { [$0.normalizedURL, $0.pendingURL].compactMap { $0 } }
            .compactMap { Self.originKey(httpAddress: $0) })
            .subtracting(kept)
        guard !left.isEmpty else { return }
        withOrigins { $0.subtract(left) }
    }

    /// Whether the warning may be offered for this host: an IP address, a
    /// `.local` name or a one-label name (see the type's comment).
    static func isApprovable(host value: String) -> Bool {
        let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return false }
        if host.contains(":") {
            let address = host.split(separator: "%", maxSplits: 1).first.map { String($0) } ?? host
            var storage = in6_addr()
            return inet_pton(AF_INET6, address, &storage) == 1
        }
        var storage = in_addr()
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            // Dotted decimal only: Darwin's inet_pton takes a part with a
            // leading zero ("010"), which other readers take as octal, so
            // the address approved could differ from the one reached.
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  parts.allSatisfy({ $0.count == 1 || ($0.count <= 3 && $0.first != "0") }) else { return false }
            return inet_pton(AF_INET, host, &storage) == 1
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        }) else { return false }
        return labels.count == 1 || labels.last == "local"
    }

    /// The origin an `http://` address is kept under, or nil when it isn't
    /// one Conduit would approve.
    static func originKey(httpAddress address: String) -> String? {
        guard let components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "http",
              let host = components.host,
              components.user == nil,
              components.password == nil else { return nil }
        return originKey(host: host, port: components.port)
    }

    private static func originKey(host value: String, port: Int?) -> String? {
        let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard isApprovable(host: host) else { return nil }
        let port = port.flatMap { $0 > 0 ? $0 : nil } ?? 80
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    private func withOrigins<T>(_ body: (inout Set<String>) -> T) -> T {
        let (result, changed): (T, Bool) = {
            lock.lock()
            defer { lock.unlock() }
            var origins = cache ?? Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
            let before = origins
            let result = body(&origins)
            cache = origins
            return (result, origins != before)
        }()
        if changed {
            persistLock.lock()
            defer { persistLock.unlock() }
            let latest: [String]? = {
                lock.lock()
                defer { lock.unlock() }
                return cache?.sorted()
            }()
            if let latest {
                defaults.set(latest, forKey: Self.defaultsKey)
            }
        }
        return result
    }
}
