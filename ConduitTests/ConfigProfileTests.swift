import XCTest
@testable import Conduit

@MainActor
final class ConfigProfileTests: XCTestCase {
    private var defaults: UserDefaults?
    private var suiteName: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let name = "ConfigProfileTests.\(UUID().uuidString)"
        suiteName = name
        defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    }

    override func tearDownWithError() throws {
        if let name = suiteName {
            defaults?.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    func testInitialApplySetsDefaultsAndEnforcedAndIgnoresUnknownKeys() throws {
        let sync = ConfigProfileSync(defaults: try XCTUnwrap(defaults))
        var values: [String: ConfigProfileValue] = [
            "voice.mode": .string("classic"),
            "voice.speech_output": .string("hermes"),
            "app.haptics": .bool(false),
        ]
        let catalog: [ConfigProfileSettingDescriptor] = [
            ConfigProfileSettingDescriptor(
                key: "voice.mode",
                displayTitle: { "Voice mode" },
                read: { values["voice.mode"] },
                write: { values["voice.mode"] = $0; return true }
            ),
            ConfigProfileSettingDescriptor(
                key: "voice.speech_output",
                displayTitle: { "Speech output" },
                read: { values["voice.speech_output"] },
                write: { values["voice.speech_output"] = $0; return true }
            ),
            ConfigProfileSettingDescriptor(
                key: "app.haptics",
                displayTitle: { "Haptics" },
                read: { values["app.haptics"] },
                write: { values["app.haptics"] = $0; return true }
            ),
        ]

        let profile = ConfigProfileDocument(
            id: "farm-default",
            name: "Hermes Farm",
            version: "1",
            provider: "farm",
            refreshIntervalSeconds: 3600,
            defaults: [
                "voice.mode": .string("local"),
                "app.haptics": .bool(true),
                "desktop.only_key": .bool(true),
            ],
            enforced: [
                "voice.speech_output": .string("speechServer"),
            ],
            metadata: ["description": "Farm defaults"]
        )

        let outcome = sync.reconcile(profile: profile, catalog: catalog, scope: "dash|default")
        XCTAssertEqual(values["voice.mode"], .string("local"))
        XCTAssertEqual(values["voice.speech_output"], .string("speechServer"))
        XCTAssertEqual(values["app.haptics"], .bool(true))
        XCTAssertEqual(outcome.ignoredKeys, ["desktop.only_key"])
        XCTAssertTrue(outcome.discrepancies.isEmpty)
        XCTAssertFalse(outcome.shouldNotifyUser)
        XCTAssertEqual(outcome.reportStatus, "applied")
    }

    func testPeriodicCheckReappliesEnforcedAndNotifiesDefaultDrift() throws {
        let sync = ConfigProfileSync(defaults: try XCTUnwrap(defaults))
        var values: [String: ConfigProfileValue] = [
            "voice.mode": .string("classic"),
            "voice.speech_output": .string("hermes"),
        ]
        let catalog: [ConfigProfileSettingDescriptor] = [
            ConfigProfileSettingDescriptor(
                key: "voice.mode",
                displayTitle: { "Voice mode" },
                read: { values["voice.mode"] },
                write: { values["voice.mode"] = $0; return true }
            ),
            ConfigProfileSettingDescriptor(
                key: "voice.speech_output",
                displayTitle: { "Speech output" },
                read: { values["voice.speech_output"] },
                write: { values["voice.speech_output"] = $0; return true }
            ),
        ]
        let profile = ConfigProfileDocument(
            id: "farm-default",
            name: "Hermes Farm",
            version: "1",
            provider: "farm",
            refreshIntervalSeconds: 3600,
            defaults: ["voice.mode": .string("local")],
            enforced: ["voice.speech_output": .string("speechServer")],
            metadata: [:]
        )

        _ = sync.reconcile(profile: profile, catalog: catalog, scope: "dash|default")

        // User changes both settings locally
        values["voice.mode"] = .string("classic")
        values["voice.speech_output"] = .string("hermes")

        let second = sync.reconcile(profile: profile, catalog: catalog, scope: "dash|default")
        // Enforced setting is re-applied; default setting is preserved as a detected discrepancy
        XCTAssertEqual(values["voice.speech_output"], .string("speechServer"))
        XCTAssertEqual(values["voice.mode"], .string("classic"))
        XCTAssertTrue(second.shouldNotifyUser)
        XCTAssertEqual(second.discrepancies.count, 2)
        XCTAssertEqual(second.reportStatus, "discrepancies")

        let enforced = second.discrepancies.first { $0.key == "voice.speech_output" }
        XCTAssertEqual(enforced?.mode, .enforced)
        XCTAssertEqual(enforced?.action, .reapplied)

        let defaulted = second.discrepancies.first { $0.key == "voice.mode" }
        XCTAssertEqual(defaulted?.mode, .default)
        XCTAssertEqual(defaulted?.action, .detected)

        // User chooses "Keep mine" on the default discrepancy
        sync.keepCurrentDefaults(keys: ["voice.mode"], scope: "dash|default")
        let third = sync.reconcile(profile: profile, catalog: catalog, scope: "dash|default")
        XCTAssertFalse(third.shouldNotifyUser)
    }

    func testSensitiveKeyRedactedInReportPayload() {
        let discrepancy = ConfigProfileDiscrepancy(
            key: "voice.local_live.front_model.api_key",
            title: "Local Live key",
            mode: .default,
            action: .detected,
            expected: .string("sk-live-secret"),
            actual: .string("sk-old-secret"),
            expectedDisplay: ConfigProfileSync.redactedValue,
            actualDisplay: ConfigProfileSync.redactedValue
        )
        let payload = discrepancy.reportPayload()
        XCTAssertEqual(payload["expected"] as? String, ConfigProfileSync.redactedValue)
        XCTAssertEqual(payload["actual"] as? String, ConfigProfileSync.redactedValue)
    }

    func testKeepCurrentDefaultsCancelsPendingHostReapplyAndRedactsPersistedState() throws {
        let testDefaults = try XCTUnwrap(defaults)
        let sync = ConfigProfileSync(defaults: testDefaults)
        let scope = "dash|default"
        let profile = ConfigProfileDocument(
            id: "farm-default",
            name: "Hermes Farm",
            version: "1",
            provider: "farm",
            refreshIntervalSeconds: 3600,
            defaults: [
                "voice.speech_server.model": .string("moshi"),
                "voice.speech_server.api_key": .string("secret-token-xyz"),
            ],
            enforced: [:],
            metadata: [:]
        )

        _ = sync.reconcile(
            profile: profile,
            catalog: [],
            scope: scope,
            handledExternalKeys: ["voice.speech_server.model", "voice.speech_server.api_key"]
        )

        // Persisted state must redact sensitive keys in UserDefaults
        let storedState = sync.state(for: scope)
        XCTAssertEqual(
            storedState?.lastProfile?.defaults["voice.speech_server.api_key"],
            .string(ConfigProfileSync.redactedValue)
        )

        // Queue host re-apply, then cancel it via Keep mine
        _ = sync.reapplyDefaults(keys: ["voice.speech_server.model"], scope: scope, catalog: [])
        XCTAssertEqual(sync.state(for: scope)?.pendingHostReapplyKeys, ["voice.speech_server.model"])

        sync.keepCurrentDefaults(keys: ["voice.speech_server.model"], scope: scope)
        XCTAssertEqual(sync.state(for: scope)?.pendingHostReapplyKeys, [])
        XCTAssertTrue(sync.state(for: scope)?.keptDefaultKeys.contains("voice.speech_server.model") == true)
    }

    func testPartialFirstApplyPreservesCompletedDefaultsOnRetry() throws {
        let sync = ConfigProfileSync(defaults: try XCTUnwrap(defaults))
        var haptics = ConfigProfileValue.bool(false)
        let catalog = [
            ConfigProfileSettingDescriptor(
                key: "app.haptics",
                displayTitle: { "Haptics" },
                read: { haptics },
                write: { haptics = $0; return true }
            )
        ]
        let profile = ConfigProfileDocument(
            id: "farm-default",
            name: "Farm",
            version: "1",
            provider: "farm",
            refreshIntervalSeconds: 3600,
            defaults: [
                "app.haptics": .bool(true),
                "voice.speech_server.model": .string("moshi"),
            ],
            enforced: [:],
            metadata: [:]
        )

        // First apply: local default succeeds, host sync fails
        _ = sync.reconcile(
            profile: profile,
            catalog: catalog,
            scope: "dash|default",
            handledExternalKeys: ["voice.speech_server.model"],
            hostSyncFailed: true
        )
        XCTAssertEqual(haptics, .bool(true))
        XCTAssertTrue(sync.state(for: "dash|default")?.completedDefaultKeys.contains("app.haptics") == true)
        XCTAssertFalse(sync.state(for: "dash|default")?.completedDefaultKeys.contains("voice.speech_server.model") == true)

        // User turns haptics off before retry; retry must NOT overwrite user's choice
        haptics = .bool(false)
        let retry = sync.reconcile(
            profile: profile,
            catalog: catalog,
            scope: "dash|default",
            handledExternalKeys: ["voice.speech_server.model"],
            hostSyncFailed: false
        )
        XCTAssertEqual(haptics, .bool(false))
        XCTAssertEqual(retry.discrepancies.first?.key, "app.haptics")
        XCTAssertTrue(sync.state(for: "dash|default")?.completedDefaultKeys.contains("voice.speech_server.model") == true)

        // Removing a default in v2 prunes its completion marker, and markUnconfigured clears all state
        let v2 = ConfigProfileDocument(
            id: "farm-default",
            name: "Farm",
            version: "2",
            provider: "farm",
            refreshIntervalSeconds: 3600,
            defaults: [:],
            enforced: [:],
            metadata: [:]
        )
        _ = sync.reconcile(profile: v2, catalog: catalog, scope: "dash|default")
        XCTAssertEqual(sync.state(for: "dash|default")?.completedDefaultKeys, [])

        sync.markUnconfigured(scope: "dash|default")
        XCTAssertNil(sync.state(for: "dash|default")?.appliedProfileID)
        XCTAssertNil(sync.state(for: "dash|default")?.lastProfile)
        XCTAssertEqual(sync.state(for: "dash|default")?.completedDefaultKeys, [])
    }
}
