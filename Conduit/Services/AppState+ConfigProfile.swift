//
//  AppState+ConfigProfile.swift
//  Conduit
//
//  Fetches the host's Configuration Profile when a dashboard connects (including
//  conduit:// onboarding) and at regular intervals, reconciles defaults and
//  enforced settings, and reports the applied profile version back to the host.
//

import Foundation
import UIKit

extension AppState {
    var configProfileScope: String? {
        guard let baseUrl = connection?.baseUrl else { return nil }
        return "\(activeDashboardID?.uuidString ?? baseUrl)|\(activeProfile)"
    }

    var supportsConfigProfile: Bool {
        notifierPlugin.reports(ConfigProfileSync.capability)
    }

    /// Periodic background check while Conduit is active (mirrors runNeedsYouPoll).
    /// Wakes every 60 seconds and checks `shouldCheck(scope:)` so a newly fetched
    /// profile with a shorter `refresh_interval_seconds` (e.g. 300s) is respected
    /// without waiting for a stale 1-hour fallback sleep.
    func runConfigProfilePoll() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { break }
            await syncConfigProfile(force: false)
        }
    }

    /// Fetches, reconciles, and reports the host's Configuration Profile.
    func syncConfigProfile(force: Bool = false) async {
        guard supportsConfigProfile,
              let scope = configProfileScope,
              let bridge = dashboardTicketBridge else {
            configProfile.selectScope(configProfileScope)
            return
        }
        configProfile.selectScope(scope)
        if !force && !configProfile.shouldCheck(scope: scope) {
            return
        }
        let profileName = activeProfile
        let generation = configProfile.nextSyncGeneration()
        let isStillCurrent = { [weak self] () -> Bool in
            guard let self else { return false }
            return self.configProfile.syncGeneration == generation
                && bridge === self.dashboardTicketBridge
                && self.activeProfile == profileName
                && self.configProfileScope == scope
        }

        configProfile.isChecking = true
        configProfile.lastError = nil
        defer {
            if configProfile.syncGeneration == generation {
                configProfile.isChecking = false
            }
        }

        let getPath = DashboardPath.withProfile(ConfigProfileSync.getPath, profile: profileName)
        do {
            let response = try await bridge.requestJSON(path: getPath, method: "GET")
            guard isStillCurrent() else { return }

            guard let document = ConfigProfileDocument.parse(from: response) else {
                configProfile.markUnconfigured(scope: scope)
                objectWillChange.send()
                return
            }

            let priorState = configProfile.state(for: scope)
            let isFirstApply = priorState?.appliedProfileID == nil
            var hostResult = HostVoiceProfileResult()
            if Self.hasHostVoiceKeys(in: document) {
                hostResult = await applyHostVoiceProfileKeys(
                    document: document,
                    previousProfile: priorState?.lastProfile,
                    completedDefaultKeys: Set(priorState?.completedDefaultKeys ?? []),
                    keptDefaultKeys: priorState?.keptDefaultKeys ?? [],
                    currentPendingReapplyKeys: { [weak self] in
                        Set(self?.configProfile.state(for: scope)?.pendingHostReapplyKeys ?? [])
                    },
                    isStillCurrent: isStillCurrent,
                    bridge: bridge,
                    profileName: profileName,
                    isFirstApply: isFirstApply
                )
                guard isStillCurrent() else { return }
            }

            let catalog = configProfileCatalog
            let handledHostKeys = Set(
                document.defaults.keys.filter(Self.isHostVoiceKey)
                    + document.enforced.keys.filter(Self.isHostVoiceKey)
            )
            let outcome = configProfile.reconcile(
                profile: document,
                catalog: catalog,
                scope: scope,
                handledExternalKeys: handledHostKeys,
                additionalDiscrepancies: hostResult.discrepancies,
                additionalAppliedKeys: hostResult.appliedKeys,
                hostSyncFailed: hostResult.failed
            )
            objectWillChange.send()

            // Report applied profile version & any discrepancies back for server-side observability.
            let reportPath = DashboardPath.withProfile(ConfigProfileSync.reportPath, profile: profileName)
            let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
            let deviceName = UIDevice.current.name
            let appliedAt = configProfile.state(for: scope)?.appliedAt ?? Date().timeIntervalSince1970
            let payload = configProfile.buildReportPayload(
                profile: document,
                outcome: outcome,
                appVersion: appVersion,
                deviceName: deviceName,
                appliedAt: appliedAt
            )
            _ = try? await bridge.requestJSON(path: reportPath, method: "POST", body: payload)
        } catch {
            if isStillCurrent() {
                configProfile.lastError = UserFacingError.message(for: error)
            }
        }
    }

    func reapplyConfigProfileDefaults(_ keys: [String]) {
        guard let scope = configProfileScope else { return }
        configProfile.cancelInFlightSync()
        _ = configProfile.reapplyDefaults(keys: keys, scope: scope, catalog: configProfileCatalog)
        objectWillChange.send()
        configProfile.startSyncTask { [weak self] in
            await self?.syncConfigProfile(force: true)
        }
    }

    func keepConfigProfileDefaults(_ keys: [String]) {
        guard let scope = configProfileScope else { return }
        configProfile.cancelInFlightSync()
        configProfile.keepCurrentDefaults(keys: keys, scope: scope)
        objectWillChange.send()
        configProfile.startSyncTask { [weak self] in
            await self?.syncConfigProfile(force: true)
        }
    }

    /// Extensible catalog of client settings a provider Configuration Profile
    /// may set as defaults or enforce. Unknown keys are safely ignored and
    /// reported back in `ignored_keys`.
    var configProfileCatalog: [ConfigProfileSettingDescriptor] {
        var descriptors: [ConfigProfileSettingDescriptor] = []

        // 1. Reuse all settings already cataloged for AgentSettings (voice mode,
        //    live style, Gemini/Qwen/GPT/Local personality & memory, classic
        //    conversation & read-aloud toggles).
        for item in agentSettingsCatalog {
            descriptors.append(ConfigProfileSettingDescriptor(
                key: item.key,
                displayTitle: item.displayTitle,
                displayValue: { value in
                    if let agentVal = AgentSettingValue(json: value.json) {
                        return item.displayValue(agentVal)
                    }
                    return value.displayText
                },
                read: { ConfigProfileValue(json: item.read().json) },
                write: { value in
                    guard let agentVal = AgentSettingValue(json: value.json), item.accepts(agentVal) else {
                        return false
                    }
                    item.write(agentVal)
                    return true
                }
            ))
        }

        // 2. Local Live & Speech Server client toggles
        descriptors.append(ConfigProfileSettingDescriptor(
            key: "voice.local.enabled",
            displayTitle: { AppLocalization.string("Local Live") },
            read: { .bool(self.isLocalLiveEnabled) },
            write: { value in
                guard let on = value.boolValue else { return false }
                self.setLocalLiveEnabled(on)
                return true
            }
        ))
        descriptors.append(ConfigProfileSettingDescriptor(
            key: "voice.local.agent",
            displayTitle: { AppLocalization.string("Local Live agent mode", table: .settings) },
            read: { .bool(self.isLocalLiveAgent) },
            write: { value in
                guard let on = value.boolValue else { return false }
                self.setLocalLiveAgent(on)
                return true
            }
        ))
        descriptors.append(ConfigProfileSettingDescriptor(
            key: "voice.speech_output",
            displayTitle: { AppLocalization.string("Speech output", table: .settings) },
            read: { .string(self.voiceSpeechOutput.rawValue) },
            write: { value in
                guard let raw = value.stringValue, let output = VoiceSpeechOutput(rawValue: raw) else { return false }
                return self.setVoiceSpeechOutput(output)
            }
        ))
        descriptors.append(ConfigProfileSettingDescriptor(
            key: "voice.transcription_mode",
            displayTitle: { AppLocalization.string("Voice transcription", table: .settings) },
            read: { .string(self.voiceTranscriptionMode.rawValue) },
            write: { value in
                guard let raw = value.stringValue, let mode = VoiceTranscriptionMode(rawValue: raw) else { return false }
                Task { _ = await self.setVoiceTranscriptionMode(mode) }
                return true
            }
        ))

        // 3. Opinionated app UX defaults (stored in UserDefaults)
        descriptors.append(boolDefaultsDescriptor(
            key: "app.haptics",
            title: { AppLocalization.string("Haptics", table: .settings) },
            defaultsKey: Haptics.preferenceKey,
            fallback: true
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "app.tool_step_haptics",
            title: { AppLocalization.string("Tool step haptics") },
            defaultsKey: Haptics.toolStepsPreferenceKey,
            fallback: true
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "app.return_key_sends",
            title: { AppLocalization.string("Return key sends") },
            defaultsKey: ComposerReturnKey.preferenceKey,
            fallback: false
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "app.stop_at_reply_start",
            title: { AppLocalization.string("Stop at reply start", table: .settings) },
            defaultsKey: ChatReplyStartPreference.key,
            fallback: true
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "app.take_over_chats",
            title: { AppLocalization.string("Take over chats automatically", table: .settings) },
            defaultsKey: ChatTakeoverPreference.automaticKey,
            fallback: true
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "app.live_activities",
            title: { AppLocalization.string("Live Activities", table: .settings) },
            defaultsKey: LiveTurnActivities.enabledDefaultsKey,
            fallback: true
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "voice.keep_screen_awake",
            title: { AppLocalization.string("Keep screen awake during calls", table: .settings) },
            defaultsKey: "conduit.voice.keepScreenAwake",
            fallback: false
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "voice.animate_call_orb",
            title: { AppLocalization.string("Animate call orb", table: .settings) },
            defaultsKey: "conduit.voice.animateCallOrb",
            fallback: true
        ))
        descriptors.append(ConfigProfileSettingDescriptor(
            key: "voice.read_aloud_speed",
            displayTitle: { AppLocalization.string("Read aloud speed", table: .settings) },
            read: {
                let stored = self.defaults.double(forKey: "conduit.voice.readAloudSpeed")
                let supported = [1.0, 1.25, 1.5, 1.75, 2.0]
                return .double(supported.contains(where: { abs($0 - stored) < 0.001 }) ? stored : 1.0)
            },
            write: { value in
                guard let number = value.doubleValue else { return false }
                let supported = [1.0, 1.25, 1.5, 1.75, 2.0]
                guard let matched = supported.first(where: { abs($0 - number) < 0.001 }) else { return false }
                self.defaults.set(matched, forKey: "conduit.voice.readAloudSpeed")
                return true
            }
        ))

        return descriptors
    }

    private func boolDefaultsDescriptor(
        key: String,
        title: @escaping () -> String,
        defaultsKey: String,
        fallback: Bool
    ) -> ConfigProfileSettingDescriptor {
        ConfigProfileSettingDescriptor(
            key: key,
            displayTitle: title,
            read: {
                if self.defaults.object(forKey: defaultsKey) == nil { return .bool(fallback) }
                return .bool(self.defaults.bool(forKey: defaultsKey))
            },
            write: { value in
                guard let on = value.boolValue else { return false }
                self.defaults.set(on, forKey: defaultsKey)
                return true
            }
        )
    }

    private static let speechServerPrefix = "voice.speech_server."
    private static let localLiveFrontPrefix = "voice.local_live.front_model."

    static func isHostVoiceKey(_ key: String) -> Bool {
        if key.hasPrefix(speechServerPrefix) {
            return key.count > speechServerPrefix.count
        }
        if key.hasPrefix(localLiveFrontPrefix) {
            return key.count > localLiveFrontPrefix.count
        }
        return false
    }

    private static func hasHostVoiceKeys(in document: ConfigProfileDocument) -> Bool {
        document.enforced.keys.contains(where: isHostVoiceKey) || document.defaults.keys.contains(where: isHostVoiceKey)
    }

    private struct HostVoiceProfileResult {
        var appliedKeys: [String] = []
        var discrepancies: [ConfigProfileDiscrepancy] = []
        var failed: Bool = false
    }

    private func applyHostVoiceProfileKeys(
        document: ConfigProfileDocument,
        previousProfile: ConfigProfileDocument?,
        completedDefaultKeys: Set<String>,
        keptDefaultKeys: [String],
        currentPendingReapplyKeys: @escaping @MainActor () -> Set<String>,
        isStillCurrent: @escaping @MainActor () -> Bool,
        bridge: DashboardTicketBridge,
        profileName: String,
        isFirstApply: Bool
    ) async -> HostVoiceProfileResult {
        let configPath = DashboardPath.withProfile("/api/config", profile: profileName)
        guard let config = try? await bridge.requestJSON(path: configPath, method: "GET") else {
            return HostVoiceProfileResult(failed: true)
        }
        guard isStillCurrent() else {
            return HostVoiceProfileResult(failed: false)
        }
        let livePendingReapply = currentPendingReapplyKeys()
        let voice = config["voice"] as? [String: Any] ?? [:]
        let currentSpeech = voice["speech_server"] as? [String: Any] ?? [:]
        let currentLocalLive = (voice["local_live"] as? [String: Any])?["front_model"] as? [String: Any] ?? [:]
        let isVersionChange = previousProfile != nil
            && (previousProfile?.id != document.id || previousProfile?.version != document.version)
        let previousDefaults = previousProfile?.defaults ?? [:]

        var speechPatch: [String: Any] = [:]
        var frontPatch: [String: Any] = [:]
        var applied: [String] = []
        var discrepancies: [ConfigProfileDiscrepancy] = []

        func display(_ key: String, _ value: ConfigProfileValue?) -> String {
            guard let value else { return AppLocalization.string("Unset", table: .settings) }
            if ConfigProfileSync.isSensitiveKey(key) {
                if case .string(let text) = value, text.isEmpty {
                    return AppLocalization.string("Unset", table: .settings)
                }
                return ConfigProfileSync.redactedValue
            }
            return value.displayText
        }

        func consider(_ key: String, value: ConfigProfileValue, enforced: Bool) {
            let existing: ConfigProfileValue?
            let isSpeech = key.hasPrefix(Self.speechServerPrefix)
            let field: String
            if isSpeech {
                field = String(key.dropFirst(Self.speechServerPrefix.count))
                existing = ConfigProfileValue(json: currentSpeech[field])
            } else {
                field = String(key.dropFirst(Self.localLiveFrontPrefix.count))
                existing = ConfigProfileValue(json: currentLocalLive[field])
            }
            guard !field.isEmpty else { return }
            let matches = existing.map { $0.roughlyEquals(value) } ?? false
            if matches { return }

            let notYetCompleted = !enforced && !completedDefaultKeys.contains(key)
            let isNewDefault = !enforced && isVersionChange && previousDefaults[key] == nil
            let isRequestedReapply = !enforced && livePendingReapply.contains(key)
            if enforced || notYetCompleted || isNewDefault || isRequestedReapply {
                if isSpeech { speechPatch[field] = value.json } else { frontPatch[field] = value.json }
                applied.append(key)
                if enforced && !isFirstApply {
                    discrepancies.append(ConfigProfileDiscrepancy(
                        key: key,
                        title: key,
                        mode: .enforced,
                        action: .reapplied,
                        expected: value,
                        actual: existing,
                        expectedDisplay: display(key, value),
                        actualDisplay: display(key, existing)
                    ))
                }
            } else {
                let kept = !isVersionChange && keptDefaultKeys.contains(key)
                discrepancies.append(ConfigProfileDiscrepancy(
                    key: key,
                    title: key,
                    mode: .default,
                    action: kept ? .kept : .detected,
                    expected: value,
                    actual: existing,
                    expectedDisplay: display(key, value),
                    actualDisplay: display(key, existing)
                ))
            }
        }

        for key in document.defaults.keys.sorted() where Self.isHostVoiceKey(key) {
            if let v = document.defaults[key] { consider(key, value: v, enforced: false) }
        }
        for key in document.enforced.keys.sorted() where Self.isHostVoiceKey(key) {
            if let v = document.enforced[key] { consider(key, value: v, enforced: true) }
        }

        guard !speechPatch.isEmpty || !frontPatch.isEmpty else {
            return HostVoiceProfileResult(appliedKeys: [], discrepancies: discrepancies, failed: false)
        }
        // Re-validate immediately before PUT so a concurrent "Keep mine" or newer
        // sync generation can never be overwritten by a stale in-flight write.
        guard !Task.isCancelled, isStillCurrent() else {
            return HostVoiceProfileResult(appliedKeys: [], discrepancies: [], failed: false)
        }
        var voicePatch: [String: Any] = [:]
        if !speechPatch.isEmpty { voicePatch["speech_server"] = speechPatch }
        if !frontPatch.isEmpty { voicePatch["local_live"] = ["front_model": frontPatch] }
        do {
            _ = try await bridge.requestJSON(path: configPath, method: "PUT", body: ["config": ["voice": voicePatch]])
            return HostVoiceProfileResult(appliedKeys: applied, discrepancies: discrepancies, failed: false)
        } catch {
            return HostVoiceProfileResult(appliedKeys: [], discrepancies: [], failed: true)
        }
    }

    private func doubleDefaultsDescriptor(
        key: String,
        title: @escaping () -> String,
        defaultsKey: String,
        fallback: Double,
        minValue: Double,
        maxValue: Double
    ) -> ConfigProfileSettingDescriptor {
        ConfigProfileSettingDescriptor(
            key: key,
            displayTitle: title,
            read: {
                if self.defaults.object(forKey: defaultsKey) == nil { return .double(fallback) }
                return .double(self.defaults.double(forKey: defaultsKey))
            },
            write: { value in
                guard let number = value.doubleValue else { return false }
                let clamped = max(minValue, min(maxValue, number))
                self.defaults.set(clamped, forKey: defaultsKey)
                return true
            }
        )
    }
}
