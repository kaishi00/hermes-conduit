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
    func runConfigProfilePoll() async {
        while !Task.isCancelled {
            let interval = configProfile.state(for: configProfileScope)?.lastProfile?.refreshIntervalSeconds ?? 3600
            let sleepSeconds = max(300, min(86_400, interval))
            try? await Task.sleep(for: .seconds(sleepSeconds))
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
        configProfile.isChecking = true
        configProfile.lastError = nil
        defer { configProfile.isChecking = false }

        let getPath = DashboardPath.withProfile(ConfigProfileSync.getPath, profile: profileName)
        do {
            let response = try await bridge.requestJSON(path: getPath, method: "GET")
            guard bridge === dashboardTicketBridge, activeProfile == profileName else { return }

            guard let document = ConfigProfileDocument.parse(from: response) else {
                configProfile.markUnconfigured(scope: scope)
                objectWillChange.send()
                return
            }

            let hadPriorProfile = configProfile.state(for: scope)?.appliedProfileID != nil
            var hostAppliedKeys: [String] = []
            if Self.hasHostVoiceKeys(in: document) {
                hostAppliedKeys = await applyHostVoiceProfileKeys(
                    document: document,
                    bridge: bridge,
                    profileName: profileName,
                    isFirstApply: !hadPriorProfile
                )
            }

            let catalog = configProfileCatalog
            let outcome = configProfile.reconcile(
                profile: document,
                catalog: catalog,
                scope: scope
            )
            objectWillChange.send()

            // Merge any host-applied keys out of ignoredKeys into appliedKeys for the server report.
            let hostAppliedSet = Set(hostAppliedKeys)
            let mergedOutcome = ConfigProfileReconcileOutcome(
                appliedKeys: Array(Set(outcome.appliedKeys).union(hostAppliedSet)).sorted(),
                ignoredKeys: outcome.ignoredKeys.filter { !hostAppliedSet.contains($0) && !Self.isHostVoiceKey($0) },
                discrepancies: outcome.discrepancies,
                shouldNotifyUser: outcome.shouldNotifyUser
            )

            // Report applied profile version & any discrepancies back for server-side observability.
            let reportPath = DashboardPath.withProfile(ConfigProfileSync.reportPath, profile: profileName)
            let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
            let deviceName = UIDevice.current.name
            let appliedAt = configProfile.state(for: scope)?.appliedAt ?? Date().timeIntervalSince1970
            let payload = configProfile.buildReportPayload(
                profile: document,
                outcome: mergedOutcome,
                appVersion: appVersion,
                deviceName: deviceName,
                appliedAt: appliedAt
            )
            _ = try? await bridge.requestJSON(path: reportPath, method: "POST", body: payload)
        } catch {
            configProfile.lastError = UserFacingError.message(for: error)
        }
    }

    func reapplyConfigProfileDefaults(_ keys: [String]) {
        guard let scope = configProfileScope else { return }
        _ = configProfile.reapplyDefaults(keys: keys, scope: scope, catalog: configProfileCatalog)
        objectWillChange.send()
        Task { await syncConfigProfile(force: true) }
    }

    func keepConfigProfileDefaults(_ keys: [String]) {
        guard let scope = configProfileScope else { return }
        configProfile.keepCurrentDefaults(keys: keys, scope: scope)
        objectWillChange.send()
        Task { await syncConfigProfile(force: true) }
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
            fallback: false
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "app.take_over_chats",
            title: { AppLocalization.string("Take over chats automatically", table: .settings) },
            defaultsKey: ChatTakeoverPreference.automaticKey,
            fallback: false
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
            fallback: true
        ))
        descriptors.append(boolDefaultsDescriptor(
            key: "voice.animate_call_orb",
            title: { AppLocalization.string("Animate call orb", table: .settings) },
            defaultsKey: "conduit.voice.animateCallOrb",
            fallback: true
        ))
        descriptors.append(doubleDefaultsDescriptor(
            key: "voice.read_aloud_speed",
            title: { AppLocalization.string("Read aloud speed", table: .settings) },
            defaultsKey: "conduit.voice.readAloudSpeed",
            fallback: 1.0,
            minValue: 0.5,
            maxValue: 2.0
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
        key.hasPrefix(speechServerPrefix) || key.hasPrefix(localLiveFrontPrefix)
    }

    private static func hasHostVoiceKeys(in document: ConfigProfileDocument) -> Bool {
        document.enforced.keys.contains(where: isHostVoiceKey) || document.defaults.keys.contains(where: isHostVoiceKey)
    }

    private func applyHostVoiceProfileKeys(
        document: ConfigProfileDocument,
        bridge: DashboardTicketBridge,
        profileName: String,
        isFirstApply: Bool
    ) async -> [String] {
        let configPath = DashboardPath.withProfile("/api/config", profile: profileName)
        guard let config = try? await bridge.requestJSON(path: configPath, method: "GET") else { return [] }
        let voice = config["voice"] as? [String: Any] ?? [:]
        let currentSpeech = voice["speech_server"] as? [String: Any] ?? [:]
        let currentLocalLive = (voice["local_live"] as? [String: Any])?["front_model"] as? [String: Any] ?? [:]

        var speechPatch: [String: Any] = [:]
        var frontPatch: [String: Any] = [:]
        var applied: [String] = []

        func consider(_ key: String, value: ConfigProfileValue, enforced: Bool) {
            if key.hasPrefix(Self.speechServerPrefix) {
                let field = String(key.dropFirst(Self.speechServerPrefix.count))
                guard !field.isEmpty else { return }
                let existing = ConfigProfileValue(json: currentSpeech[field])
                if enforced || isFirstApply {
                    if existing.map({ !$0.roughlyEquals(value) }) ?? true {
                        speechPatch[field] = value.json
                        applied.append(key)
                    }
                }
            } else if key.hasPrefix(Self.localLiveFrontPrefix) {
                let field = String(key.dropFirst(Self.localLiveFrontPrefix.count))
                guard !field.isEmpty else { return }
                let existing = ConfigProfileValue(json: currentLocalLive[field])
                if enforced || isFirstApply {
                    if existing.map({ !$0.roughlyEquals(value) }) ?? true {
                        frontPatch[field] = value.json
                        applied.append(key)
                    }
                }
            }
        }

        for (k, v) in document.defaults where Self.isHostVoiceKey(k) {
            consider(k, value: v, enforced: false)
        }
        for (k, v) in document.enforced where Self.isHostVoiceKey(k) {
            consider(k, value: v, enforced: true)
        }

        guard !speechPatch.isEmpty || !frontPatch.isEmpty else { return [] }
        var voicePatch: [String: Any] = [:]
        if !speechPatch.isEmpty { voicePatch["speech_server"] = speechPatch }
        if !frontPatch.isEmpty { voicePatch["local_live"] = ["front_model": frontPatch] }
        do {
            _ = try await bridge.requestJSON(path: configPath, method: "PUT", body: ["config": ["voice": voicePatch]])
            return applied
        } catch {
            return []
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
