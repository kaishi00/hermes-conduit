//
//  ConfigProfile.swift
//  Conduit
//
//  Provider-supplied Configuration Profile: defaults and enforced settings
//  fetched from the notifier plugin (GET /api/plugins/conduit_push/config-profile)
//  when a dashboard is added and on a regular schedule, with discrepancy
//  notifications and applied profile version reporting back to the host
//  (POST /api/plugins/conduit_push/config-profile/report).
//

import Foundation

/// A typed setting value carried by a Configuration Profile.
enum ConfigProfileValue: Equatable, Codable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case stringArray([String])

    init?(json: Any?) {
        guard let json else { return nil }
        if let number = json as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
                return
            }
            let objCType = String(cString: number.objCType)
            if objCType == "d" || objCType == "f" {
                let d = number.doubleValue
                if d.isFinite {
                    self = .double(d)
                    return
                }
                return nil
            }
            self = .int(number.intValue)
            return
        }
        if let text = json as? String {
            self = .string(text)
            return
        }
        if let list = json as? [String] {
            self = .stringArray(list)
            return
        }
        if let anyList = json as? [Any] {
            let strings = anyList.compactMap { $0 as? String }
            if strings.count == anyList.count {
                self = .stringArray(strings)
                return
            }
        }
        return nil
    }

    var json: Any {
        switch self {
        case .bool(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .string(let v): return v
        case .stringArray(let v): return v
        }
    }

    var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    var displayText: String {
        switch self {
        case .bool(let v): return v ? AppLocalization.string("On") : AppLocalization.string("Off")
        case .int(let v): return "\(v)"
        case .double(let v): return String(format: "%.2g", v)
        case .string(let v): return v.isEmpty ? AppLocalization.string("Unset", table: .settings) : v
        case .stringArray(let v): return v.joined(separator: ", ")
        }
    }

    func roughlyEquals(_ other: ConfigProfileValue) -> Bool {
        switch (self, other) {
        case (.double(let a), .double(let b)): return abs(a - b) < 0.001
        case (.int(let a), .double(let b)): return abs(Double(a) - b) < 0.001
        case (.double(let a), .int(let b)): return abs(a - Double(b)) < 0.001
        default: return self == other
        }
    }
}

/// The normalized provider Configuration Profile returned by the notifier plugin.
struct ConfigProfileDocument: Equatable, Codable {
    let id: String
    let name: String
    let version: String
    let provider: String?
    let refreshIntervalSeconds: Int
    let defaults: [String: ConfigProfileValue]
    let enforced: [String: ConfigProfileValue]
    let metadata: [String: String]

    static func parse(from response: [String: Any]) -> ConfigProfileDocument? {
        guard (response["configured"] as? Bool) == true,
              let raw = response["profile"] as? [String: Any],
              let id = raw["id"] as? String, !id.isEmpty,
              let version = raw["version"] as? String, !version.isEmpty else {
            return nil
        }
        let name = (raw["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        let provider = (raw["provider"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let refresh = max(300, min(86_400, (raw["refresh_interval_seconds"] as? Int) ?? 3600))
        let enforced = parseMap(raw["enforced"])
        var defaults = parseMap(raw["defaults"])
        for key in enforced.keys {
            defaults.removeValue(forKey: key)
        }
        let metadata = (raw["metadata"] as? [String: String]) ?? [:]
        return ConfigProfileDocument(
            id: id,
            name: name,
            version: version,
            provider: provider,
            refreshIntervalSeconds: refresh,
            defaults: defaults,
            enforced: enforced,
            metadata: metadata
        )
    }

    private static func parseMap(_ raw: Any?) -> [String: ConfigProfileValue] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var out: [String: ConfigProfileValue] = [:]
        for (k, v) in dict {
            if let parsed = ConfigProfileValue(json: v) {
                out[k] = parsed
            }
        }
        return out
    }
}

/// One difference between a provider profile's setting and the local value.
struct ConfigProfileDiscrepancy: Equatable, Codable, Identifiable {
    enum Mode: String, Codable {
        case enforced
        case `default`
    }

    enum Action: String, Codable {
        case reapplied
        case detected
        case kept
    }

    let key: String
    let title: String
    let mode: Mode
    let action: Action
    let expected: ConfigProfileValue
    let actual: ConfigProfileValue?
    let expectedDisplay: String
    let actualDisplay: String

    var id: String { "\(mode.rawValue):\(key)" }

    func reportPayload() -> [String: Any] {
        let sensitive = ConfigProfileSync.isSensitiveKey(key)
        return [
            "key": key,
            "mode": mode.rawValue,
            "action": action.rawValue,
            "expected": sensitive ? ConfigProfileSync.redactedValue : expected.json,
            "actual": sensitive ? ConfigProfileSync.redactedValue : (actual?.json ?? NSNull()),
        ]
    }
}

/// Persisted state for one dashboard+profile scope.
struct ConfigProfileScopeState: Equatable, Codable {
    var appliedProfileID: String?
    var appliedProfileVersion: String?
    var appliedAt: TimeInterval?
    var lastCheckedAt: TimeInterval?
    var lastProfile: ConfigProfileDocument?
    var appliedKeys: [String] = []
    var ignoredKeys: [String] = []
    var discrepancies: [ConfigProfileDiscrepancy] = []
    /// Default keys the user explicitly chose to keep at their own value for
    /// the current profile version.
    var keptDefaultKeys: [String] = []
    /// Host-side default keys queued for re-application via `/api/config`
    /// after the user taps "Re-apply default".
    var pendingHostReapplyKeys: [String] = []
    /// Default keys whose initial/version-introduced application has already
    /// completed, so partial-failure retries never overwrite user changes to
    /// already-completed defaults and unfinished defaults stay retryable.
    var completedDefaultKeys: [String] = []
}

/// One extensible setting entry that a Configuration Profile can read and write.
struct ConfigProfileSettingDescriptor {
    let key: String
    let displayTitle: () -> String
    let isSensitive: Bool
    let displayValue: (ConfigProfileValue) -> String
    let read: @MainActor () -> ConfigProfileValue?
    let write: @MainActor (ConfigProfileValue) -> Bool

    init(
        key: String,
        displayTitle: @escaping () -> String,
        isSensitive: Bool? = nil,
        displayValue: ((ConfigProfileValue) -> String)? = nil,
        read: @escaping @MainActor () -> ConfigProfileValue?,
        write: @escaping @MainActor (ConfigProfileValue) -> Bool
    ) {
        self.key = key
        self.displayTitle = displayTitle
        let sensitive = isSensitive ?? ConfigProfileSync.isSensitiveKey(key)
        self.isSensitive = sensitive
        self.displayValue = displayValue ?? { value in
            if sensitive {
                if case .string(let text) = value, text.isEmpty {
                    return AppLocalization.string("Unset", table: .settings)
                }
                return ConfigProfileSync.redactedValue
            }
            return value.displayText
        }
        self.read = read
        self.write = write
    }
}

/// Result of reconciling a fetched Configuration Profile against local settings.
struct ConfigProfileReconcileOutcome {
    let appliedKeys: [String]
    let ignoredKeys: [String]
    let discrepancies: [ConfigProfileDiscrepancy]
    let shouldNotifyUser: Bool

    var reportStatus: String {
        if !discrepancies.isEmpty { return "discrepancies" }
        if !appliedKeys.isEmpty { return "applied" }
        return "up_to_date"
    }
}

/// Manages Configuration Profile persistence, reconciliation, and banner state.
@MainActor
final class ConfigProfileSync: ObservableObject {
    static let capability = "config-profile"
    static let getPath = "/api/plugins/conduit_push/config-profile"
    static let reportPath = "/api/plugins/conduit_push/config-profile/report"
    static let storageKey = "conduit.configProfile.state.v1"
    static let installationIDKey = "conduit.configProfile.installationID.v1"
    nonisolated static let redactedValue = "••••"

    @Published var activeScope: String?
    @Published var bannerDiscrepancies: [ConfigProfileDiscrepancy] = []
    @Published var isChecking = false
    @Published var lastError: String?

    private(set) var syncGeneration: UInt64 = 0
    private var activeSyncTask: Task<Void, Never>?

    func nextSyncGeneration() -> UInt64 {
        syncGeneration &+= 1
        return syncGeneration
    }

    /// Cancels any in-flight profile sync task and advances the generation
    /// synchronously so a stale host PUT cannot race with a user action.
    func cancelInFlightSync() {
        syncGeneration &+= 1
        activeSyncTask?.cancel()
        activeSyncTask = nil
        isChecking = false
    }

    func startSyncTask(_ operation: @escaping @MainActor () async -> Void) {
        cancelInFlightSync()
        activeSyncTask = Task { await operation() }
    }

    private let defaults: UserDefaults
    private var states: [String: ConfigProfileScopeState]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: ConfigProfileScopeState].self, from: data) {
            self.states = decoded
        } else {
            self.states = [:]
        }
    }

    var installationID: String {
        if let existing = defaults.string(forKey: Self.installationIDKey), existing.count >= 8 {
            return existing
        }
        let fresh = "ios_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20)
        let id = String(fresh)
        defaults.set(id, forKey: Self.installationIDKey)
        return id
    }

    func state(for scope: String?) -> ConfigProfileScopeState? {
        guard let scope else { return nil }
        return states[scope]
    }

    func selectScope(_ scope: String?) {
        activeScope = scope
        let items = state(for: scope)?.discrepancies ?? []
        bannerDiscrepancies = items.filter { $0.action != .kept }
    }

    func shouldCheck(scope: String, now: Date = Date()) -> Bool {
        guard let current = states[scope], let last = current.lastCheckedAt else { return true }
        let interval = TimeInterval(current.lastProfile?.refreshIntervalSeconds ?? 3600)
        return now.timeIntervalSince1970 - last >= interval
    }

    nonisolated static func isSensitiveKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        let suffixes = ["_api_key", ".api_key", "_key", ".key", "_token", ".token", "_secret", ".secret", "_password", ".password"]
        return suffixes.contains { lower.hasSuffix($0) }
    }

    /// Applies defaults and enforced settings from `profile` for `scope`.
    func reconcile(
        profile: ConfigProfileDocument,
        catalog: [ConfigProfileSettingDescriptor],
        scope: String,
        handledExternalKeys: Set<String> = [],
        additionalDiscrepancies: [ConfigProfileDiscrepancy] = [],
        additionalAppliedKeys: [String] = [],
        additionalIgnoredKeys: [String] = [],
        hostSyncFailed: Bool = false,
        now: Date = Date()
    ) -> ConfigProfileReconcileOutcome {
        var scopeState = states[scope] ?? ConfigProfileScopeState()
        let byKey = Dictionary(uniqueKeysWithValues: catalog.map { ($0.key, $0) })

        let isFirstApply = scopeState.appliedProfileID == nil
        let isVersionChange = !isFirstApply
            && (scopeState.appliedProfileID != profile.id || scopeState.appliedProfileVersion != profile.version)

        if isVersionChange {
            scopeState.keptDefaultKeys = []
            // Prune completion markers for keys removed from defaults so a later
            // re-introduction is treated as a fresh default and retried on failure.
            let activeDefaults = Set(profile.defaults.keys)
            scopeState.completedDefaultKeys.removeAll { !activeDefaults.contains($0) }
        }

        let previousDefaults = scopeState.lastProfile?.defaults ?? [:]
        var appliedKeys: [String] = additionalAppliedKeys
        var ignoredKeys: [String] = additionalIgnoredKeys
        var discrepancies: [ConfigProfileDiscrepancy] = additionalDiscrepancies
        var anyWriteFailed = hostSyncFailed

        // 1. Enforced settings: always applied; any drift after first apply notifies user.
        for key in profile.enforced.keys.sorted() {
            guard let expected = profile.enforced[key] else { continue }
            guard let descriptor = byKey[key] else {
                if !handledExternalKeys.contains(key) && !additionalAppliedKeys.contains(key) && !additionalDiscrepancies.contains(where: { $0.key == key }) {
                    ignoredKeys.append(key)
                }
                continue
            }
            let current = descriptor.read()
            let matches = current.map { $0.roughlyEquals(expected) } ?? false
            if !matches {
                if descriptor.write(expected) {
                    appliedKeys.append(key)
                    if !isFirstApply {
                        discrepancies.append(ConfigProfileDiscrepancy(
                            key: key,
                            title: descriptor.displayTitle(),
                            mode: .enforced,
                            action: .reapplied,
                            expected: expected,
                            actual: current,
                            expectedDisplay: descriptor.displayValue(expected),
                            actualDisplay: current.map(descriptor.displayValue) ?? AppLocalization.string("Unset", table: .settings)
                        ))
                    }
                } else {
                    ignoredKeys.append(key)
                }
            }
        }

        // 2. Default settings: applied when not yet completed for this scope
        //    (initial onboarding, newly added key on version bump, or retry of
        //    a previously failed default). Already-completed defaults preserve
        //    user overrides and surface discrepancies.
        for key in profile.defaults.keys.sorted() {
            guard profile.enforced[key] == nil else { continue }
            guard let expected = profile.defaults[key] else { continue }
            guard let descriptor = byKey[key] else {
                if !handledExternalKeys.contains(key) && !additionalAppliedKeys.contains(key) && !additionalDiscrepancies.contains(where: { $0.key == key }) {
                    ignoredKeys.append(key)
                }
                continue
            }
            let current = descriptor.read()
            let matches = current.map { $0.roughlyEquals(expected) } ?? false
            if matches {
                scopeState.keptDefaultKeys.removeAll { $0 == key }
                if !scopeState.completedDefaultKeys.contains(key) {
                    scopeState.completedDefaultKeys.append(key)
                }
                continue
            }
            let alreadyCompleted = scopeState.completedDefaultKeys.contains(key)
            let isNewDefaultKey = isVersionChange && previousDefaults[key] == nil
            if !alreadyCompleted || isNewDefaultKey {
                if descriptor.write(expected) {
                    appliedKeys.append(key)
                    if !scopeState.completedDefaultKeys.contains(key) {
                        scopeState.completedDefaultKeys.append(key)
                    }
                } else {
                    ignoredKeys.append(key)
                }
            } else {
                let kept = scopeState.keptDefaultKeys.contains(key)
                discrepancies.append(ConfigProfileDiscrepancy(
                    key: key,
                    title: descriptor.displayTitle(),
                    mode: .default,
                    action: kept ? .kept : .detected,
                    expected: expected,
                    actual: current,
                    expectedDisplay: descriptor.displayValue(expected),
                    actualDisplay: current.map(descriptor.displayValue) ?? AppLocalization.string("Unset", table: .settings)
                ))
            }
        }

        // Mark successfully handled/applied external (host) defaults as completed
        // so failed host defaults stay retryable while succeeded ones are not
        // re-applied over later user changes.
        if !hostSyncFailed {
            for key in profile.defaults.keys where handledExternalKeys.contains(key) {
                if !scopeState.completedDefaultKeys.contains(key) {
                    scopeState.completedDefaultKeys.append(key)
                }
            }
        }

        let timestamp = now.timeIntervalSince1970
        // Do not mark initial/version-changed defaults complete if a write failed,
        // so failed defaults remain eligible for retry on the next check.
        if !anyWriteFailed || !isFirstApply {
            scopeState.appliedProfileID = profile.id
            if !anyWriteFailed {
                scopeState.appliedProfileVersion = profile.version
            }
        }
        if isFirstApply || isVersionChange || !appliedKeys.isEmpty {
            scopeState.appliedAt = timestamp
        }
        scopeState.lastCheckedAt = timestamp
        scopeState.lastProfile = Self.redactedProfile(profile)
        scopeState.appliedKeys = Array(Set(appliedKeys)).sorted()
        scopeState.ignoredKeys = Array(Set(ignoredKeys)).sorted()
        scopeState.discrepancies = discrepancies.map(Self.redactedDiscrepancy)
        if !hostSyncFailed {
            scopeState.pendingHostReapplyKeys = []
        }
        states[scope] = scopeState
        persist()

        let visibleDiscrepancies = discrepancies.filter { $0.action != .kept }
        if activeScope == scope || activeScope == nil {
            activeScope = scope
            bannerDiscrepancies = visibleDiscrepancies
        }

        return ConfigProfileReconcileOutcome(
            appliedKeys: scopeState.appliedKeys,
            ignoredKeys: scopeState.ignoredKeys,
            discrepancies: discrepancies,
            shouldNotifyUser: !visibleDiscrepancies.isEmpty
        )
    }

    func markUnconfigured(scope: String, now: Date = Date()) {
        var scopeState = states[scope] ?? ConfigProfileScopeState()
        scopeState.lastCheckedAt = now.timeIntervalSince1970
        scopeState.appliedProfileID = nil
        scopeState.appliedProfileVersion = nil
        scopeState.lastProfile = nil
        scopeState.discrepancies = []
        scopeState.completedDefaultKeys = []
        scopeState.keptDefaultKeys = []
        scopeState.pendingHostReapplyKeys = []
        states[scope] = scopeState
        persist()
        if activeScope == scope {
            bannerDiscrepancies = []
        }
    }

    func reapplyDefaults(keys: [String], scope: String, catalog: [ConfigProfileSettingDescriptor]) -> [String] {
        guard var scopeState = states[scope], let profile = scopeState.lastProfile else { return [] }
        let byKey = Dictionary(uniqueKeysWithValues: catalog.map { ($0.key, $0) })
        var applied: [String] = []
        for key in keys {
            guard let expected = profile.defaults[key] else { continue }
            if let descriptor = byKey[key], !Self.isSensitiveKey(key) {
                if descriptor.write(expected) {
                    applied.append(key)
                    scopeState.keptDefaultKeys.removeAll { $0 == key }
                }
            } else {
                // Host-side or sensitive key: queue for fresh re-application on the next sync.
                if !scopeState.pendingHostReapplyKeys.contains(key) {
                    scopeState.pendingHostReapplyKeys.append(key)
                }
                scopeState.keptDefaultKeys.removeAll { $0 == key }
            }
        }
        scopeState.discrepancies.removeAll { applied.contains($0.key) }
        states[scope] = scopeState
        persist()
        if activeScope == scope {
            bannerDiscrepancies = scopeState.discrepancies.filter { $0.action != .kept }
        }
        return applied
    }

    func keepCurrentDefaults(keys: [String], scope: String) {
        guard var scopeState = states[scope] else { return }
        for key in keys where !scopeState.keptDefaultKeys.contains(key) {
            scopeState.keptDefaultKeys.append(key)
        }
        scopeState.pendingHostReapplyKeys.removeAll { keys.contains($0) }
        scopeState.discrepancies = scopeState.discrepancies.map { item in
            guard item.mode == .default, keys.contains(item.key) else { return item }
            return ConfigProfileDiscrepancy(
                key: item.key,
                title: item.title,
                mode: item.mode,
                action: .kept,
                expected: item.expected,
                actual: item.actual,
                expectedDisplay: item.expectedDisplay,
                actualDisplay: item.actualDisplay
            )
        }
        states[scope] = scopeState
        persist()
        if activeScope == scope {
            bannerDiscrepancies = scopeState.discrepancies.filter { $0.action != .kept }
        }
    }

    func dismissBanner(scope: String) {
        if activeScope == scope {
            bannerDiscrepancies = []
        }
    }

    func buildReportPayload(
        profile: ConfigProfileDocument,
        outcome: ConfigProfileReconcileOutcome,
        appVersion: String,
        deviceName: String,
        appliedAt: TimeInterval
    ) -> [String: Any] {
        [
            "installation_id": installationID,
            "platform": "ios",
            "app_version": appVersion,
            "device_name": deviceName,
            "profile_id": profile.id,
            "profile_version": profile.version,
            "status": outcome.reportStatus,
            "applied_keys": outcome.appliedKeys,
            "ignored_keys": outcome.ignoredKeys,
            "discrepancies": outcome.discrepancies.map { $0.reportPayload() },
            "applied_at": appliedAt,
        ]
    }

    private static func redactedProfile(_ profile: ConfigProfileDocument) -> ConfigProfileDocument {
        func redactMap(_ map: [String: ConfigProfileValue]) -> [String: ConfigProfileValue] {
            var out: [String: ConfigProfileValue] = [:]
            for (k, v) in map {
                out[k] = isSensitiveKey(k) ? .string(redactedValue) : v
            }
            return out
        }
        return ConfigProfileDocument(
            id: profile.id,
            name: profile.name,
            version: profile.version,
            provider: profile.provider,
            refreshIntervalSeconds: profile.refreshIntervalSeconds,
            defaults: redactMap(profile.defaults),
            enforced: redactMap(profile.enforced),
            metadata: profile.metadata
        )
    }

    private static func redactedDiscrepancy(_ item: ConfigProfileDiscrepancy) -> ConfigProfileDiscrepancy {
        guard isSensitiveKey(item.key) else { return item }
        return ConfigProfileDiscrepancy(
            key: item.key,
            title: item.title,
            mode: item.mode,
            action: item.action,
            expected: .string(redactedValue),
            actual: item.actual == nil ? nil : .string(redactedValue),
            expectedDisplay: item.expectedDisplay,
            actualDisplay: item.actualDisplay
        )
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(states) {
            defaults.set(encoded, forKey: Self.storageKey)
        }
    }
}
